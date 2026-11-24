{:ok, _} = Supervisor.start_link([ExAgent.DashboardTest.Endpoint], strategy: :one_for_one)
ExUnit.start()
