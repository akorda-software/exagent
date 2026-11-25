defmodule ExAgent.MCP.StreamableHTTP do
  @moduledoc false
  alias ExAgent.MCP.{Modern, Protocol, Routing}
  alias __MODULE__.{Message, SSE}
  import ExAgent.CallTimeout, only: [is_finite_timeout: 1]

  @limits [
    max_response_bytes: 1_048_576,
    max_request_bytes: 1_048_576,
    max_line_bytes: 65_536,
    max_event_bytes: 262_144,
    max_header_bytes: 16_384,
    max_session_bytes: 256,
    max_tools: 256,
    max_controls: 16,
    max_control_bytes: 65_536,
    max_control_workers: 4,
    control_timeout: 1_000
  ]
  @reserved ~w(accept content-type content-length host connection transfer-encoding mcp-session-id mcp-protocol-version last-event-id)

  @doc false
  def option_keys, do: [:url, :finch, :headers, :protocol_version | Keyword.keys(@limits)]

  # Returns the first invalid key; Client.start_link/1 raises ArgumentError with it.
  @doc false
  def config(opts) do
    url = opts[:url]
    headers = Keyword.get(opts, :headers, [])
    version = Keyword.get(opts, :protocol_version, Protocol.http_protocol_version())
    config = Map.new(@limits, fn {key, default} -> {key, Keyword.get(opts, key, default)} end)

    limit =
      Enum.find_value(@limits, fn {key, _} ->
        if not (is_integer(config[key]) and config[key] > 0), do: key
      end)

    cond do
      not url?(url) ->
        invalid(:url)

      not (is_atom(opts[:finch]) and not is_nil(opts[:finch])) ->
        invalid(:finch)

      version not in Protocol.http_protocol_versions() ->
        invalid(:protocol_version)

      limit ->
        invalid(limit)

      not is_finite_timeout(config.control_timeout) ->
        invalid(:control_timeout)

      not (is_list(headers) and Enum.all?(headers, &header?(&1, version))) ->
        invalid(:headers)

      headers_size(headers) > config.max_header_bytes ->
        invalid(:headers)

      true ->
        {:ok,
         Map.merge(config, %{
           url: url,
           finch: opts[:finch],
           headers: headers,
           protocol_version: version
         })}
    end
  rescue
    _ -> invalid(:headers)
  end

  defp invalid(key), do: {:error, {:invalid_option, key}}

  defp url?(url) when is_binary(url) and byte_size(url) <= 8_192 do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil} ->
        scheme in ["http", "https"] and is_binary(host) and host != ""

      _ ->
        false
    end
  end

  defp url?(_), do: false

  defp header?({name, value}, version) when is_binary(name) and is_binary(value) do
    key = String.downcase(name)

    Regex.match?(~r/\A[!#$%&'*+.^_`|~0-9A-Za-z-]+\z/, name) and
      key not in @reserved and (version != Modern.version() or not Routing.reserved?(key)) and
      visible?(value)
  end

  defp header?(_, _), do: false
  defp visible?(value), do: Enum.all?(:binary.bin_to_list(value), &(&1 in 32..126))

  defp headers_size(headers),
    do: Enum.reduce(headers, 0, fn {k, v}, n -> n + byte_size(k) + byte_size(v) end)

  # A separately monitored guardian survives an untrappable owner :kill. Both
  # owner and worker death release it; the total deadline also kills stalled IO.
  @doc false
  def spawn_request(owner, generation, id, deadline, fun) do
    spawn_monitor(fn ->
      worker = self()
      spawn(fn -> guard(owner, worker, deadline) end)

      receive do
        :http_guard_ready ->
          result =
            try do
              fun.()
            rescue
              _ -> {:error, {:result_unconfirmed, :http_transport_error}}
            catch
              _, _ -> {:error, {:result_unconfirmed, :http_transport_error}}
            end

          send(owner, {:mcp_http, generation, id, self(), result})
      end
    end)
  end

  defp guard(owner, worker, deadline) do
    owner_ref = Process.monitor(owner)
    worker_ref = Process.monitor(worker)
    send(worker, :http_guard_ready)

    receive do
      {:DOWN, ^owner_ref, :process, _, _} -> Process.exit(worker, :kill)
      {:DOWN, ^worker_ref, :process, _, _} -> :ok
    after
      max(deadline - now(), 0) -> Process.exit(worker, :kill)
    end
  end

  @doc false
  def now, do: System.monotonic_time(:millisecond)

  @doc false
  def initialize(config, id, deadline) do
    if modern?(config),
      do: discover(config, id, deadline),
      else: initialize_legacy(config, id, deadline)
  end

  defp discover(config, id, deadline) do
    with {:ok, result, nil} <- request(config, "server/discover", %{}, id, nil, deadline),
         :ok <- Modern.negotiate(result) do
      {:ok, result, nil}
    else
      {:error, {:jsonrpc_error, -32022}} -> {:error, :unsupported_protocol_version}
      error -> error
    end
  end

  defp initialize_legacy(config, id, deadline) do
    params = %{
      "protocolVersion" => "2025-06-18",
      "capabilities" => %{},
      "clientInfo" => %{"name" => "exagent", "version" => ExAgent.MCP.Protocol.client_version()}
    }

    with {:ok, result, session} <- request(config, "initialize", params, id, nil, deadline),
         :ok <- Message.initialize(result),
         {:ok, _, _} <-
           notification(
             config,
             "notifications/initialized",
             %{},
             session,
             min(deadline, now() + config.control_timeout)
           ) do
      {:ok, result, session}
    end
  end

  @doc false
  def request(config, method, params, id, session, deadline, routing \\ %{}) do
    with {:ok, params} <- prepare_params(config, params) do
      body = %{"jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params}
      phase = if method == "initialize", do: :initialize, else: :request
      result = exchange(config, :post, body, id, session, deadline, phase, routing)

      if modern?(config), do: complete_modern(result), else: result
    end
  end

  defp prepare_params(config, params) do
    if modern?(config) do
      case ExAgent.Tool.JSON.normalize(params) do
        {:ok, params} -> {:ok, Modern.request_params(params)}
        {:error, _} -> {:error, :invalid_request}
      end
    else
      {:ok, params}
    end
  end

  defp complete_modern({:ok, result, nil}) do
    case Modern.complete(result) do
      {:ok, result} -> {:ok, result, nil}
      {:error, reason} -> {:error, {:result_unconfirmed, reason}}
    end
  end

  defp complete_modern({:error, {:jsonrpc_error, code}} = reply) do
    if code == Modern.unconfirmed_effect_code(), do: {:error, :result_unconfirmed}, else: reply
  end

  defp complete_modern(reply), do: reply

  @doc false
  def notification(config, method, params, session, deadline),
    do:
      exchange(
        config,
        :post,
        %{"jsonrpc" => "2.0", "method" => method, "params" => params},
        nil,
        session,
        deadline,
        :control
      )

  @doc false
  def delete(config, session, deadline),
    do: exchange(config, :delete, nil, nil, session, deadline, :delete)

  defp exchange(config, method, value, id, session, deadline, phase, routing \\ %{}) do
    with {:ok, body} <- encode(value),
         true <- byte_size(body) <= config.max_request_bytes,
         true <- phase != :control or byte_size(body) <= config.max_control_bytes,
         {:ok, headers} <- request_headers(config, value, phase, session, routing),
         true <- now() < deadline do
      acc = %{
        config: config,
        id: id,
        session: session,
        deadline: deadline,
        phase: phase,
        body_started?: false,
        status: nil,
        type: nil,
        bytes: 0,
        header_bytes: 0,
        body: [],
        result: nil,
        controls: 0,
        control_bytes: 0,
        error: nil,
        sse: SSE.new(config.max_line_bytes, config.max_event_bytes)
      }

      req = build_request(method, config.url, headers, body, phase)
      remaining = max(deadline - now(), 1)

      case Finch.stream_while(req, config.finch, acc, &receive_part/2,
             receive_timeout: remaining,
             pool_timeout: remaining,
             request_timeout: remaining
           ) do
        {:ok, acc} -> response_result(acc, complete(acc))
        {:error, _, acc} -> response_result(acc, {:error, :http_transport_error})
      end
    else
      false -> if(now() >= deadline, do: {:error, :timeout}, else: {:error, :request_byte_limit})
      error -> error
    end
  rescue
    _ -> {:error, {:result_unconfirmed, :http_transport_error}}
  catch
    _, _ -> {:error, {:result_unconfirmed, :http_transport_error}}
  end

  defp request_headers(config, value, phase, session, routing) do
    headers =
      [{"accept", "application/json, text/event-stream"}, {"content-type", "application/json"}] ++
        config.headers

    if modern?(config) do
      with {:ok, mirrored} <-
             Routing.outgoing(value["method"], value["params"], config.protocol_version, routing) do
        headers = mirrored ++ headers

        if headers_size(headers) <= config.max_header_bytes,
          do: {:ok, headers},
          else: {:error, :header_byte_limit}
      end
    else
      headers =
        if phase == :initialize,
          do: headers,
          else: [{"mcp-protocol-version", config.protocol_version} | headers]

      {:ok, if(session, do: [{"mcp-session-id", session} | headers], else: headers)}
    end
  end

  defp modern?(config), do: config.protocol_version == Modern.version()

  defp build_request(method, url, headers, body, :request) do
    headers = [{"content-length", Integer.to_string(byte_size(body))} | headers]

    # A failed body write can still have delivered bytes to the peer.
    stream_body = fn
      %{body_started?: false} = acc -> {:data, body, %{acc | body_started?: true}}
      acc -> {:done, acc}
    end

    Finch.build(method, url, headers, {:stream, stream_body})
  end

  defp build_request(method, url, headers, body, _phase),
    do: Finch.build(method, url, headers, body)

  defp encode(nil), do: {:ok, ""}

  defp encode(value) do
    case Jason.encode(value, maps: :strict) do
      {:ok, bytes} -> {:ok, bytes}
      _ -> {:error, :invalid_request}
    end
  end

  defp receive_part(part, acc) do
    if now() >= acc.deadline,
      do: {:halt, %{acc | error: :timeout}},
      else: receive_current(part, acc)
  end

  defp receive_current({:status, status}, acc) when status in 100..199 and status != 101 do
    # Charge the three-digit status code even for an empty header block.
    acc = %{acc | status: status, header_bytes: acc.header_bytes + 3}

    if acc.header_bytes <= acc.config.max_header_bytes,
      do: {:cont, acc},
      else: {:halt, %{acc | error: :header_byte_limit}}
  end

  defp receive_current({:status, status}, acc) do
    error =
      cond do
        status == 401 -> :unauthorized
        status == 403 -> :forbidden
        status == 404 and not is_nil(acc.session) -> :session_expired
        acc.phase == :delete and status in [200, 202, 204, 405] -> nil
        acc.phase == :control and status == 202 -> nil
        acc.phase in [:initialize, :request] and status == 200 -> nil
        rejection?(acc.config, status) -> nil
        true -> {:http_status, status}
      end

    acc = %{acc | status: status}
    if error, do: {:halt, %{acc | error: error}}, else: {:cont, acc}
  end

  defp receive_current({:headers, headers}, acc) do
    acc = %{acc | header_bytes: acc.header_bytes + headers_size(headers)}

    cond do
      acc.header_bytes > acc.config.max_header_bytes ->
        {:halt, %{acc | error: :header_byte_limit}}

      acc.status in 100..199 ->
        {:cont, acc}

      true ->
        receive_final_headers(headers, acc)
    end
  end

  defp receive_current({:trailers, headers}, acc) do
    # Trailers cannot change the negotiated session or content type.
    bytes = acc.header_bytes + headers_size(headers)

    if bytes <= acc.config.max_header_bytes and
         Enum.all?(headers, fn {k, _} ->
           String.downcase(k) not in ["mcp-session-id", "content-type"]
         end),
       do: {:cont, %{acc | header_bytes: bytes}},
       else: {:halt, %{acc | error: :invalid_trailers}}
  end

  defp receive_current({:data, bytes}, %{type: :sse} = acc),
    do: receive_sse(bytes, acc)

  defp receive_current({:data, bytes}, acc) do
    total = acc.bytes + byte_size(bytes)

    cond do
      total > acc.config.max_response_bytes ->
        {:halt, %{acc | error: :response_byte_limit}}

      acc.phase in [:control, :delete] and bytes != "" ->
        {:halt, %{acc | error: :unexpected_response_body}}

      acc.type == :json ->
        {:cont, %{acc | bytes: total, body: [:binary.copy(bytes) | acc.body]}}

      true ->
        {:halt, %{acc | error: :invalid_content_type}}
    end
  end

  defp receive_final_headers(headers, acc) do
    types = for {k, v} <- headers, String.downcase(k) == "content-type", do: v
    sessions = for {k, v} <- headers, String.downcase(k) == "mcp-session-id", do: v

    session = if modern?(acc.config), do: {:ok, nil}, else: session(acc, sessions)

    with {:ok, session} <- session,
         {:ok, type} <- response_content_type(acc, types) do
      {:cont, %{acc | session: session, type: type}}
    else
      {:error, error} -> {:halt, %{acc | error: error}}
    end
  end

  defp rejection?(config, status), do: status in [400, 404] and modern?(config)

  defp response_content_type(acc, types) do
    type = content_type(acc.phase, types)

    if rejection?(acc.config, acc.status) and type != {:ok, :json},
      do: {:error, {:http_status, acc.status}},
      else: type
  end

  defp receive_sse("", acc), do: {:cont, acc}

  defp receive_sse(bytes, acc) do
    # Only the prefix through the first terminal belongs to this response.
    # Bound scanning by the remaining budget, rather than rejecting an entire
    # Finch chunk which may also contain an irrelevant post-terminal suffix.
    available = min(byte_size(bytes), acc.config.max_response_bytes - acc.bytes)
    prefix = binary_part(bytes, 0, available)

    case SSE.next(acc.sse, prefix) do
      {:event, sse, event, rest} ->
        consumed = available - byte_size(rest)
        acc = %{acc | sse: sse, bytes: acc.bytes + consumed}

        case events([event], acc) do
          {:cont, acc} ->
            receive_sse(binary_part(bytes, consumed, byte_size(bytes) - consumed), acc)

          halt ->
            halt
        end

      {:more, sse} ->
        acc = %{acc | sse: sse, bytes: acc.bytes + available}

        if available < byte_size(bytes),
          do: {:halt, %{acc | error: :response_byte_limit}},
          else: {:cont, acc}

      {:error, error} ->
        {:halt, %{acc | error: error}}
    end
  end

  defp session(%{phase: :initialize} = acc, [value]) do
    if value != "" and byte_size(value) <= acc.config.max_session_bytes and
         Enum.all?(:binary.bin_to_list(value), &(&1 in 33..126)),
       do: {:ok, value},
       else: {:error, :invalid_session_id}
  end

  defp session(acc, []), do: {:ok, acc.session}

  defp session(%{phase: phase, session: session}, [session]) when phase != :initialize,
    do: {:ok, session}

  defp session(_, _), do: {:error, :invalid_session_id}

  defp content_type(phase, _) when phase in [:control, :delete], do: {:ok, nil}

  defp content_type(_, [value]) do
    case value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase() do
      "application/json" -> {:ok, :json}
      "text/event-stream" -> {:ok, :sse}
      _ -> {:error, :invalid_content_type}
    end
  end

  defp content_type(_, _), do: {:error, :invalid_content_type}

  defp events([], acc), do: {:cont, acc}

  defp events([event | rest], acc) do
    case Message.decode(event, acc.id) do
      {:result, result} -> {:halt, %{acc | result: result}}
      {:error, error} -> {:halt, %{acc | error: error}}
      :notification -> control_event(rest, acc, byte_size(event), nil)
      {:control, response} -> control_event(rest, acc, byte_size(event), response)
    end
  end

  defp control_event(rest, acc, bytes, response) do
    acc = %{acc | controls: acc.controls + 1, control_bytes: acc.control_bytes + bytes}

    cond do
      acc.controls > acc.config.max_controls ->
        {:halt, %{acc | error: :control_count_limit}}

      acc.control_bytes > acc.config.max_control_bytes ->
        {:halt, %{acc | error: :control_byte_limit}}

      is_nil(response) ->
        events(rest, acc)

      modern?(acc.config) ->
        {:halt, %{acc | error: :unexpected_server_request}}

      true ->
        deadline = min(acc.deadline, now() + acc.config.control_timeout)

        # An initialize header is provisional until its result is validated.
        session = if acc.phase == :initialize, do: nil, else: acc.session

        case exchange(acc.config, :post, response, nil, session, deadline, :control) do
          {:ok, _, _} -> events(rest, acc)
          {:error, :session_expired} -> {:halt, %{acc | error: :session_invalidated}}
          {:error, error} -> {:halt, %{acc | error: error}}
        end
    end
  end

  defp response_result(_acc, {:error, {:result_unconfirmed, _}} = error), do: error

  defp response_result(
         %{phase: phase, status: status, body_started?: started?} = acc,
         {:error, reason} = error
       )
       when status in 200..299 or (status in 500..599 and status not in [501, 522]) or
              ((started? or phase in [:initialize, :control, :delete]) and
                 (is_nil(status) or (status in 100..199 and status != 101))) do
    cond do
      now() >= acc.deadline ->
        {:error, :timeout}

      reason in [:timeout, :session_invalidated] or match?({:jsonrpc_error, _}, reason) ->
        error

      true ->
        {:error, {:result_unconfirmed, reason}}
    end
  end

  defp response_result(_acc, result), do: result

  defp complete(acc) do
    cond do
      now() >= acc.deadline ->
        {:error, :timeout}

      acc.error != nil ->
        {:error, acc.error}

      acc.phase in [:control, :delete] ->
        {:ok, %{}, acc.session}

      acc.result != nil ->
        {:ok, acc.result, acc.session}

      acc.type == :json ->
        case Message.decode(acc.body |> Enum.reverse() |> IO.iodata_to_binary(), acc.id) do
          {:result, result} ->
            if rejection?(acc.config, acc.status),
              do: {:error, {:http_status, acc.status}},
              else: {:ok, result, acc.session}

          {:error, {:jsonrpc_error, _} = error} ->
            {:error, error}

          outcome ->
            if rejection?(acc.config, acc.status),
              do: {:error, {:http_status, acc.status}},
              else: invalid_response(outcome)
        end

      true ->
        case SSE.finish(acc.sse) do
          :ok -> {:error, :missing_response}
          error -> error
        end
    end
  end

  defp invalid_response({:error, error}), do: {:error, error}
  defp invalid_response(_), do: {:error, :invalid_jsonrpc}
end
