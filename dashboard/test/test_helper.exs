alias ExAgent.DashboardTest.InspectorFixture

unless Code.ensure_loaded?(ExAgent.Test.MCPHTTPServer) do
  Code.require_file("../../test/support/mcp_http_server.ex", __DIR__)
end

repo =
  if port = System.get_env("EXAGENT_DASHBOARD_PG_PORT") do
    endpoint =
      case System.get_env("PGHOST") do
        "/" <> _ = socket_dir -> [socket_dir: socket_dir]
        _ -> [hostname: "127.0.0.1"]
      end

    [
      {InspectorFixture.Repo,
       [
         port: String.to_integer(port),
         username: System.get_env("PGUSER") || System.fetch_env!("USER"),
         database: "exagent_dashboard_test",
         pool_size: 2
       ] ++ endpoint}
    ]
  else
    []
  end

{:ok, _} = Supervisor.start_link([ExAgent.DashboardTest.Endpoint] ++ repo, strategy: :one_for_one)

if repo != [] do
  result = Ecto.Migrator.up(InspectorFixture.Repo, 1, InspectorFixture.Migration, log: false)
  true = result in [:ok, :already_up]
end

ExUnit.start(exclude: if(repo == [], do: [:postgres], else: []))
