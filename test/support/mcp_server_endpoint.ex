if Code.ensure_loaded?(Plug.Test) do
  defmodule ExAgent.Test.MCPServerEndpoint do
    @moduledoc false
    alias ExAgent.MCP.Server

    def echo do
      schema = %{type: "object", properties: %{text: %{type: "string"}}, required: ["text"]}

      ExAgent.Tool.new(
        name: "echo",
        parameters_json_schema: schema,
        result_schema: schema,
        call: fn ctx, %{"text" => text} -> %{"text" => text, "actor" => ctx.deps} end
      )
    end

    # Use Plug.Test for input and ordinary responses. Stream chunks to the
    # actual client immediately, including while a tool is waiting on it.
    defmodule SocketAdapter do
      @moduledoc false
      defdelegate read_req_body(state, opts), to: Plug.Adapters.Test.Conn
      defdelegate send_resp(state, status, headers, body), to: Plug.Adapters.Test.Conn

      def send_chunked(state, status, headers) do
        :ok =
          :gen_tcp.send(state.socket, [
            "HTTP/1.1 ",
            to_string(status),
            " OK\r\n",
            Enum.map(headers, fn {k, v} -> [k, ": ", v, "\r\n"] end),
            "transfer-encoding: chunked\r\nconnection: close\r\n\r\n"
          ])

        {:ok, nil, state}
      end

      def chunk(state, bytes),
        do:
          :gen_tcp.send(state.socket, [
            Integer.to_string(IO.iodata_length(bytes), 16),
            "\r\n",
            bytes,
            "\r\n"
          ])
    end

    def handler(server, opts \\ []) do
      config =
        Server.Plug.init(
          Keyword.merge([server: server, authorize: fn _ -> {:ok, "local"} end], opts)
        )

      fn req ->
        {:plug,
         fn socket ->
           conn = Plug.Test.conn(req.method, req.path, req.body)
           {_, state} = conn.adapter

           conn = %{
             conn
             | req_headers: Map.to_list(req.headers),
               adapter: {SocketAdapter, Map.put(state, :socket, socket)}
           }

           case Server.Plug.call(conn, config) do
             %{state: :chunked} -> :chunked
             response -> {response.status, response.resp_headers, response.resp_body}
           end
         end}
      end
    end
  end
end
