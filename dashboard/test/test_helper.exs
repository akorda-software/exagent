alias ExAgent.DashboardTest.InspectorFixture

unless Code.ensure_loaded?(ExAgent.Test.MCPHTTPServer) do
  Code.require_file("../../test/support/mcp_http_server.ex", __DIR__)
end

repo =
  if port = System.get_env("EXAGENT_DASHBOARD_PG_PORT") do
    [
      {InspectorFixture.Repo,
       hostname: "127.0.0.1",
       port: String.to_integer(port),
       username: System.fetch_env!("USER"),
       database: "exagent_dashboard_test",
       pool_size: 2}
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
