if Code.ensure_loaded?(Plug.Conn) do
  defmodule ExAgent.MCP.Server.Plug do
    @moduledoc stability: :stable
    @options [
      :server,
      :authorize,
      origins: [],
      max_body_bytes: 1_048_576,
      trace: false,
      protected_resource: nil
    ]
    @required_options [:server, :authorize]
    @moduledoc validated_options: {@options ++ [:protocol_version], @required_options},
               candidate_options: [:protected_resource]
    @moduledoc """
    Streamable HTTP endpoint for a supervised `ExAgent.MCP.Server`. Mount at a
    dedicated path before a body parser. The host supplies the HTTP listener.

    **Stability — Stable.**

    Options are `:server` (registered server or pid), `:authorize` (required
    function of the connection returning `{:ok, actor}` or `{:error, reason}`),
    `:origins` (exact allowed Origin strings, default empty) and
    `:max_body_bytes` (default 1 MiB). Requests without Origin still require
    authorization. Return a stable principal identifier as the actor. All
    operations, including cancellation and deletion, authenticate independently.
    The server's optional `:catalog_policy` receives that actor on each
    catalogue request. POST responses use `Cache-Control: no-store`.

    To publish OAuth Protected Resource Metadata, set the candidate `:protected_resource` option
    to a keyword list with the public `:resource` URL, a non-empty
    `:authorization_servers` list of issuer URLs and optional
    `:scopes_supported`. Mount this Plug for both the MCP endpoint and
    its well-known GET path, for example `/mcp` and
    `/.well-known/oauth-protected-resource/mcp`. Host-only resources use
    `/.well-known/oauth-protected-resource`. URLs use HTTPS, with HTTP
    accepted on loopback for local testing. The metadata GET is public.

    For protected requests the host's `:authorize` verifies the Bearer
    token, including its issuer, expiry, intended audience and scopes.
    Return `{:ok, actor}` on success, `{:error, :unauthenticated}` for absent
    credentials, `{:error, :invalid_token}` for an invalid token and
    `{:error, {:insufficient_scope, scopes}}` for a valid token lacking
    the listed scopes. Use `{:error, :insufficient_scope}` if the scope
    names are unavailable. Either 401 reason can also be paired with a list of
    required scopes, as in `{:error, {:unauthenticated, ["notes:read"]}}`.
    The Plug sends the corresponding Bearer challenge before dispatch.

    Set `:trace` to `:local` for OpenTelemetry MCP server spans under the
    local context, `:trusted` to accept authenticated peers' W3C Trace Context,
    or a one-argument function returning true for trusted authenticated actors.
    The default is `false`. Propagation reads `params._meta` after authentication
    and discards baggage. Missing or invalid context uses the local context.

    Tool calls return JSON or stream JSON-RPC over SSE on POST when progress
    or form elicitation is needed. Discovery and initialization return JSON.
    POST clients must list both `application/json` and `text/event-stream`
    in `Accept` with positive weights. A quoted parameter can contain
    commas without offering another media type.
    Notifications and approval replies receive 202. GET returns
    405 for an active session or a request without a session ID. An unknown
    or other-principal session receives 404. Streams are ephemeral.
    DELETE closes the current session and stops its active calls.

    Set `:protocol_version` to `"2026-07-28"` for a stateless POST endpoint.
    It supports discovery and JSON responses for the static catalogue and
    synchronous tools. Configure `:mrtr_approval` on the server for signed
    form approval across requests. The default `"2025-06-18"` profile
    supports session quotas and live elicitation. Mount each protocol at its
    own path to serve both. The host's authorizer validates credentials on
    every MCP request.
    """
    @behaviour Plug
    import Plug.Conn
    alias ExAgent.{Options, Retention, ServerCall, Tool}
    alias ExAgent.MCP.{Authorization, Modern, Protocol, Routing, Server, Trace}
    alias ExAgent.MCP.Server.Exchange

    @approval_capacity_code Modern.approval_capacity_code()

    @impl true
    def init(opts) do
      opts =
        Options.validate!(
          opts,
          "MCP.Server.Plug",
          @options ++ [protocol_version: Protocol.http_protocol_version()],
          @required_options
        )

      config = Map.new(opts)

      Options.check!(
        is_pid(config.server) or
          (is_atom(config.server) and config.server not in [nil, false, true]) or
          match?({:via, _, _}, config.server) or match?({:global, _}, config.server),
        "MCP.Server.Plug",
        :server,
        "a local server reference"
      )

      Options.check!(
        is_function(config.authorize, 1),
        "MCP.Server.Plug",
        :authorize,
        "a function of arity 1"
      )

      Options.check!(
        is_list(config.origins) and Enum.all?(config.origins, &origin?/1),
        "MCP.Server.Plug",
        :origins,
        "a list of exact HTTP(S) origins"
      )

      Options.check!(
        Retention.limit?(config.max_body_bytes),
        "MCP.Server.Plug",
        :max_body_bytes,
        "an integer from 1 to 67108864"
      )

      Options.check!(
        config.protocol_version in [Protocol.http_protocol_version(), Modern.version()],
        "MCP.Server.Plug",
        :protocol_version,
        ~s("2025-06-18" or "2026-07-28")
      )

      Options.check!(
        config.trace in [false, :local, :trusted] or is_function(config.trace, 1),
        "MCP.Server.Plug",
        :trace,
        "false, :local, :trusted or a function of the authenticated actor"
      )

      %{config | protected_resource: protected_resource!(config.protected_resource)}
    end

    defp protected_resource!(nil), do: nil

    defp protected_resource!(opts) do
      label = "MCP.Server.Plug protected_resource"

      opts =
        Options.validate!(
          opts,
          label,
          [:resource, :authorization_servers, scopes_supported: []],
          [:resource, :authorization_servers]
        )

      resource = Authorization.resource_uri(opts[:resource])
      issuers = opts[:authorization_servers]
      scopes = opts[:scopes_supported]

      Options.check!(resource, label, :resource, "an HTTPS or loopback HTTP resource URL")

      Options.check!(
        match?([_ | _], issuers) and not List.improper?(issuers) and
          Enum.all?(issuers, &match?(%URI{query: nil}, Authorization.resource_uri(&1))),
        label,
        :authorization_servers,
        "a non-empty list of HTTPS or loopback HTTP issuer URLs without queries"
      )

      Options.check!(
        Authorization.scopes?(scopes),
        label,
        :scopes_supported,
        "a list of OAuth scopes"
      )

      metadata = Authorization.metadata_uri(resource)

      document = %{
        "resource" => opts[:resource],
        "authorization_servers" => issuers,
        "bearer_methods_supported" => ["header"]
      }

      document =
        if scopes == [], do: document, else: Map.put(document, "scopes_supported", scopes)

      %{
        path: metadata.path,
        query: metadata.query || "",
        url: URI.to_string(metadata),
        document: document
      }
    end

    defp origin?(value) when is_binary(value) do
      case URI.new(value) do
        {:ok,
         %URI{scheme: scheme, host: host, path: nil, query: nil, fragment: nil, userinfo: nil}}
        when scheme in ["http", "https"] and is_binary(host) and host != "" ->
          true

        _ ->
          false
      end
    end

    defp origin?(_), do: false

    @impl true
    def call(conn, config) do
      with :ok <- origin(conn, config.origins) do
        case config[:protected_resource] do
          %{path: path} = resource when path == conn.request_path ->
            resource_metadata(conn, resource)

          resource ->
            serve_authorized(conn, config, resource)
        end
      else
        {:error, status} -> send_resp(conn, status, "")
      end
    end

    defp resource_metadata(%{query_string: query} = conn, %{query: expected})
         when query != expected,
         do: send_resp(conn, 404, "")

    defp resource_metadata(%{method: "GET"} = conn, %{document: document}),
      do: json(conn, 200, document)

    defp resource_metadata(conn, _resource),
      do: conn |> put_resp_header("allow", "GET") |> send_resp(405, "")

    defp serve_authorized(conn, config, resource) do
      case authorize(config.authorize, conn) do
        {:ok, actor} ->
          if config.protocol_version == Modern.version(),
            do: stateless(conn, config, actor),
            else: legacy(conn, config, actor)

        {:error, reason} ->
          denied(conn, resource, reason)
      end
    end

    defp legacy(conn, config, actor) do
      with {:ok, sid} <- header(conn, "mcp-session-id"),
           {:ok, version} <- header(conn, "mcp-protocol-version"),
           true <- is_nil(version) or version == Protocol.http_protocol_version() do
        serve(conn, config, actor, sid)
      else
        {:error, status} -> send_resp(conn, status, "")
        false -> send_resp(conn, 400, "")
      end
    end

    defp stateless(%{method: "POST"} = conn, config, actor) do
      conn = put_resp_header(conn, "cache-control", "no-store")

      decode(conn, config, fn conn, msg ->
        headers = Routing.received(conn.req_headers)

        case Modern.validate(msg, headers) do
          :ok ->
            Trace.server(config.trace, msg, actor, config.protocol_version, fn trace ->
              config.server
              |> Server.handle_stateless(msg, actor, Routing.parameter_headers(headers), trace)
              |> stateless_reply(conn, trace)
            end)

          {:error, response} ->
            json(conn, 400, response)
        end
      end)
    end

    defp stateless(conn, _, _),
      do: conn |> put_resp_header("allow", "POST") |> send_resp(405, "")

    defp stateless_reply({:ok, response}, conn, trace) do
      Trace.server_reply(trace, response)

      status =
        case response do
          %{"error" => %{"code" => -32601}} ->
            404

          %{"error" => %{"code" => code}}
          when code in [-32021, -32020, -32602, @approval_capacity_code] ->
            400

          _ ->
            200
        end

      json(conn, status, response)
    end

    defp stateless_reply({:error, :unavailable} = error, conn, trace) do
      Trace.server_reply(trace, error)
      send_resp(conn, 503, "")
    end

    defp header(conn, name) do
      case get_req_header(conn, name) do
        [] -> {:ok, nil}
        [value] when byte_size(value) in 1..512 -> {:ok, value}
        _ -> {:error, 400}
      end
    end

    defp origin(conn, allowed) do
      case get_req_header(conn, "origin") do
        [] -> :ok
        [value] -> if value in allowed, do: :ok, else: {:error, 403}
        _ -> {:error, 403}
      end
    end

    defp authorize(fun, conn) do
      case fun.(conn) do
        {status, _} = result when status in [:ok, :error] -> result
        _ -> {:error, :unauthenticated}
      end
    rescue
      _ -> {:error, :unauthenticated}
    catch
      _, _ -> {:error, :unauthenticated}
    end

    defp denied(conn, nil, _reason), do: send_resp(conn, 401, "")

    defp denied(conn, resource, reason) do
      {status, error, scopes} = challenge(reason)

      conn
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("www-authenticate", Authorization.challenge(resource.url, error, scopes))
      |> send_resp(status, "")
    end

    defp challenge({reason, scopes}) do
      if Authorization.scopes?(scopes),
        do: challenge(reason, scopes),
        else: challenge(:unauthenticated, [])
    end

    defp challenge(reason), do: challenge(reason, [])

    defp challenge(:unauthenticated, scopes), do: {401, nil, scopes}
    defp challenge(:invalid_token, scopes), do: {401, "invalid_token", scopes}
    defp challenge(:insufficient_scope, scopes), do: {403, "insufficient_scope", scopes}
    defp challenge(_, _), do: {401, nil, []}

    defp serve(%{method: "POST"} = conn, config, actor, sid) do
      conn = put_resp_header(conn, "cache-control", "no-store")

      decode(conn, config, fn conn, msg ->
        Trace.server(config.trace, msg, actor, config.protocol_version, fn trace ->
          dispatch(conn, config.server, sid, msg, actor, trace)
        end)
      end)
    end

    defp serve(%{method: "DELETE"} = conn, config, actor, sid) do
      case Server.close(config.server, sid, actor) do
        :ok -> send_resp(conn, 204, "")
        {:error, reason} -> session_error(conn, reason)
      end
    end

    defp serve(%{method: "GET"} = conn, config, actor, sid) when is_binary(sid) do
      case Server.check_session(config.server, sid, actor) do
        :ok -> method_not_allowed(conn)
        {:error, reason} -> session_error(conn, reason)
      end
    end

    defp serve(conn, _, _, _), do: method_not_allowed(conn)

    defp decode(conn, config, dispatch) do
      with :ok <- media(conn),
           {:ok, body, conn} <-
             read_body(conn, length: config.max_body_bytes, read_length: config.max_body_bytes),
           true <- byte_size(body) <= config.max_body_bytes,
           {:ok, msg} <- decode_request(body, config.protocol_version) do
        dispatch.(conn, msg)
      else
        {:error, status} when is_integer(status) ->
          send_resp(conn, status, "")

        {:more, _, conn} ->
          send_resp(conn, 413, "")

        false ->
          send_resp(conn, 413, "")

        {:error, :duplicate_json_key} ->
          json(conn, 400, Server.error(nil, -32600, "Duplicate JSON key"))

        {:error, :inexact_number} ->
          json(conn, 400, Server.error(nil, -32602, "Inexact JSON number"))

        {:error, _} ->
          json(conn, 400, Server.error(nil, -32700, "Parse error"))
      end
    end

    defp decode_request(body, version) do
      if version == Modern.version() do
        case Tool.JSON.decode_unique(body) do
          {:error, [%{keyword: "uniqueKeys"}]} -> {:error, :duplicate_json_key}
          {:error, [%{keyword: "number"}]} -> {:error, :inexact_number}
          result -> result
        end
      else
        with {:ok, ordered} <- Jason.decode(body, objects: :ordered_objects),
             do: Protocol.unique_objects(ordered)
      end
    end

    defp dispatch(conn, server, sid, %{"method" => "tools/call", "id" => id} = msg, actor, trace) do
      # Monitor the exact server instance. The alias drops late traffic if
      # the socket closes or this Plug invocation returns.
      owner = ServerCall.owner(server)

      if owner do
        stream = :erlang.monitor(:process, owner, [{:alias, :demonitor}])

        try do
          case Server.handle_stream(owner, sid, msg, actor, stream, trace) do
            {:stream, progress} ->
              conn =
                conn
                |> version_header()
                |> put_resp_content_type("text/event-stream")
                |> send_chunked(200)

              case write_progress(conn, progress, -1) do
                {:ok, conn, last} -> stream(conn, stream, id, progress, last, trace)
                {:error, _} -> conn
              end

            other ->
              respond(conn, sid, other, msg, trace)
          end
        after
          Process.demonitor(stream, [:flush])
          flush_stream(stream)
        end
      else
        respond(conn, sid, {:error, :unavailable}, msg, trace)
      end
    end

    defp dispatch(conn, server, sid, msg, actor, trace),
      do:
        respond(conn, sid, Server.handle_stream(server, sid, msg, actor, nil, trace), msg, trace)

    defp respond(conn, sid, {:ok, next_sid, response}, _msg, trace) do
      Trace.server_reply(trace, response)
      conn = version_header(conn)

      conn =
        if is_nil(sid) and next_sid,
          do: put_resp_header(conn, "mcp-session-id", next_sid),
          else: conn

      case response do
        nil -> send_resp(conn, 202, "")
        %{"id" => nil, "error" => _} -> json(conn, 400, response)
        _ -> json(conn, 200, response)
      end
    end

    defp respond(conn, sid, {:error, :result_unconfirmed}, %{"id" => id} = msg, trace)
         when is_integer(id) or is_binary(id),
         do: respond(conn, sid, {:ok, sid, unconfirmed(id)}, msg, trace)

    defp respond(conn, _, {:error, reason} = error, _msg, trace) do
      Trace.server_reply(trace, error)
      session_error(conn, reason)
    end

    defp version_header(conn),
      do: put_resp_header(conn, "mcp-protocol-version", Protocol.http_protocol_version())

    defp stream(conn, ref, id, progress, last, trace) do
      receive do
        {^ref, :message, msg} ->
          case event(conn, msg) do
            {:ok, conn} -> stream(conn, ref, id, progress, last, trace)
            {:error, _} -> conn
          end

        {^ref, :done, nil} ->
          conn

        {^ref, :done, response} ->
          Trace.server_reply(trace, response)

          with {:ok, conn, _} <- write_progress(conn, progress, last),
               {:ok, conn} <- event(conn, response),
               do: conn,
               else: (_ -> conn)

        {:DOWN, ^ref, :process, _, _} ->
          response = unconfirmed(id)
          Trace.server_reply(trace, response)

          case event(conn, response) do
            {:ok, conn} -> conn
            _ -> conn
          end
      after
        if(progress, do: 250, else: :infinity) ->
          case write_progress(conn, progress, last) do
            {:ok, conn, count} -> stream(conn, ref, id, progress, count, trace)
            {:error, _} -> conn
          end
      end
    end

    defp unconfirmed(id),
      do:
        Server.error(
          id,
          Protocol.unconfirmed_effect_code(),
          "Server stopped. Outcome unconfirmed."
        )

    defp flush_stream(ref) do
      receive do
        {^ref, _, _} -> flush_stream(ref)
      after
        0 -> :ok
      end
    end

    defp write_progress(conn, nil, last), do: {:ok, conn, last}

    defp write_progress(conn, progress, last) do
      count = Exchange.count(progress)

      if count > last do
        with {:ok, conn} <- event(conn, Exchange.notification(progress, count)),
             do: {:ok, conn, count}
      else
        {:ok, conn, last}
      end
    end

    defp event(conn, msg),
      do: chunk(conn, ["event: message\ndata: ", Jason.encode!(msg, maps: :strict), "\n\n"])

    defp method_not_allowed(conn),
      do: conn |> put_resp_header("allow", "POST, DELETE") |> send_resp(405, "")

    defp media(conn) do
      accepted =
        conn
        |> get_req_header("accept")
        |> Enum.flat_map(&media_ranges/1)
        |> Enum.flat_map(fn value ->
          with {:ok, type, sub, params} <- Plug.Conn.Utils.media_type(String.trim(value)),
               true <- positive_weight?(Map.get(params, "q", "1")) do
            [type <> "/" <> sub]
          else
            _ -> []
          end
        end)

      case get_req_header(conn, "content-type") do
        [value] ->
          cond do
            media_type(value) != "application/json" ->
              {:error, 415}

            "application/json" not in accepted or "text/event-stream" not in accepted ->
              {:error, 406}

            true ->
              :ok
          end

        _ ->
          {:error, 415}
      end
    end

    # Only commas outside quoted parameters separate Accept ranges. Keep
    # each range intact for Plug to parse. Order doesn't affect membership.
    defp media_ranges(value), do: media_ranges(value, value, false, [])

    defp media_ranges(<<?\\, _, rest::binary>>, range, true, acc),
      do: media_ranges(rest, range, true, acc)

    defp media_ranges(<<?", rest::binary>>, range, quoted?, acc),
      do: media_ranges(rest, range, not quoted?, acc)

    defp media_ranges(<<?,, rest::binary>>, range, false, acc) do
      item = binary_part(range, 0, byte_size(range) - byte_size(rest) - 1)
      media_ranges(rest, rest, false, [item | acc])
    end

    defp media_ranges(<<_, rest::binary>>, range, quoted?, acc),
      do: media_ranges(rest, range, quoted?, acc)

    defp media_ranges(<<>>, range, false, acc), do: [range | acc]
    defp media_ranges(<<>>, _unterminated, true, acc), do: acc

    # RFC 9110 §12.4.2 allows zero fractional digits after the decimal point.
    defp positive_weight?("1."), do: true
    defp positive_weight?(value), do: match?({q, ""} when q > 0 and q <= 1, Float.parse(value))

    defp media_type(value),
      do: value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    defp json(conn, status, value),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(value, maps: :strict))

    defp session_error(conn, :capacity), do: send_resp(conn, 503, "")
    defp session_error(conn, :unavailable), do: send_resp(conn, 503, "")
    defp session_error(conn, :result_unconfirmed), do: send_resp(conn, 500, "")
    defp session_error(conn, :session_required), do: send_resp(conn, 400, "")
    defp session_error(conn, :unknown_session), do: send_resp(conn, 404, "")
  end
end
