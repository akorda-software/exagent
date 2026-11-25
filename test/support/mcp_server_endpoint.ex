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

    # Feed the actual localhost request bytes and headers to the Plug via its test adapter.
    def handler(server) do
      config = Server.Plug.init(server: server, authorize: fn _ -> {:ok, "local"} end)

      fn req ->
        Task.async(fn ->
          conn = Plug.Test.conn(req.method, req.path, req.body)
          response = Server.Plug.call(%{conn | req_headers: Map.to_list(req.headers)}, config)
          {response.status, response.resp_headers, response.resp_body}
        end)
        |> Task.await()
      end
    end
  end
end
