if Code.ensure_loaded?(Plug.Conn) do
  defmodule ExAgent.MCP.Server.Plug do
    @moduledoc """
    Streamable HTTP endpoint for a supervised `ExAgent.MCP.Server`. Mount at a
    dedicated path before a body parser. The host supplies the HTTP listener.

    Options are `:server` (registered server or pid), `:authorize` (required
    function of the connection returning `{:ok, actor}` or `{:error, reason}`),
    `:origins` (exact allowed Origin strings, default empty) and
    `:max_body_bytes` (default 1 MiB). Requests without Origin still require
    authorization. Return a stable principal identifier as the actor. All
    operations, including cancellation and deletion, authenticate independently.

    POST serves JSON responses. Notifications receive an empty 202. GET returns
    405 for an active session or a request without a session ID. An unknown
    or other-principal session receives 404. This profile has no SSE,
    server-initiated requests or resumable stream.
    DELETE closes the current session and stops its active calls.
    """
    @behaviour Plug
    import Plug.Conn
    alias ExAgent.{Options, Retention}
    alias ExAgent.MCP.{Protocol, Server}

    @impl true
    def init(opts) do
      opts =
        Options.validate!(
          opts,
          "MCP.Server.Plug",
          [:server, :authorize, origins: [], max_body_bytes: 1_048_576],
          [:server, :authorize]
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

      config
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
      with :ok <- origin(conn, config.origins),
           {:ok, actor} <- authorize(config.authorize, conn),
           {:ok, sid} <- header(conn, "mcp-session-id"),
           {:ok, version} <- header(conn, "mcp-protocol-version"),
           true <- is_nil(version) or version == Protocol.http_protocol_version() do
        serve(conn, config, actor, sid)
      else
        {:error, status} -> send_resp(conn, status, "")
        false -> send_resp(conn, 400, "")
      end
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
        {:ok, _} = result -> result
        _ -> {:error, 401}
      end
    rescue
      _ -> {:error, 401}
    catch
      _, _ -> {:error, 401}
    end

    defp serve(%{method: "POST"} = conn, config, actor, sid) do
      with :ok <- media(conn),
           {:ok, body, conn} <-
             read_body(conn, length: config.max_body_bytes, read_length: config.max_body_bytes),
           true <- byte_size(body) <= config.max_body_bytes,
           {:ok, ordered} <- Jason.decode(body, objects: :ordered_objects),
           {:ok, msg} <- Protocol.unique_objects(ordered) do
        case Server.handle(config.server, sid, msg, actor) do
          {:ok, next_sid, response} ->
            conn = put_resp_header(conn, "mcp-protocol-version", Protocol.http_protocol_version())

            conn =
              if is_nil(sid) and next_sid,
                do: put_resp_header(conn, "mcp-session-id", next_sid),
                else: conn

            case response do
              nil -> send_resp(conn, 202, "")
              %{"id" => nil, "error" => _} -> json(conn, 400, response)
              _ -> json(conn, 200, response)
            end

          {:error, reason} ->
            session_error(conn, reason)
        end
      else
        {:error, status} when is_integer(status) ->
          send_resp(conn, status, "")

        {:more, _, conn} ->
          send_resp(conn, 413, "")

        false ->
          send_resp(conn, 413, "")

        {:error, :duplicate_json_key} ->
          json(conn, 400, Server.error(nil, -32600, "Duplicate JSON key"))

        {:error, _} ->
          json(conn, 400, Server.error(nil, -32700, "Parse error"))
      end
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

    defp method_not_allowed(conn),
      do: conn |> put_resp_header("allow", "POST, DELETE") |> send_resp(405, "")

    defp media(conn) do
      accepted =
        conn
        |> get_req_header("accept")
        |> Enum.flat_map(&String.split(&1, ","))
        |> Enum.map(&media_type/1)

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

    defp media_type(value),
      do: value |> String.split(";", parts: 2) |> hd() |> String.trim() |> String.downcase()

    defp json(conn, status, value),
      do:
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(status, Jason.encode!(value, maps: :strict))

    defp session_error(conn, :capacity), do: send_resp(conn, 503, "")
    defp session_error(conn, :session_required), do: send_resp(conn, 400, "")
    defp session_error(conn, :unknown_session), do: send_resp(conn, 404, "")
  end
end
