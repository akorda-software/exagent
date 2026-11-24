defmodule ExAgent.DashboardTest.ErrorHTML do
  @moduledoc false
  def render(template, _assigns), do: Phoenix.Controller.status_message_from_template(template)
end

defmodule ExAgent.DashboardTest.Router do
  @moduledoc false
  use Phoenix.Router
  import Phoenix.LiveDashboard.Router

  pipeline :browser do
    plug :fetch_session
  end

  scope "/" do
    pipe_through :browser

    live_dashboard("/dashboard",
      additional_pages: [
        exagent: ExAgent.Dashboard,
        exagent_runs:
          {ExAgent.Dashboard,
           continuations: [
             scope: {ExAgent.DashboardTest.Continuations, :scope, []},
             namespaces: {ExAgent.DashboardTest.Continuations, :namespaces, []},
             limit: 2
           ]}
      ]
    )
  end
end

defmodule ExAgent.DashboardTest.Endpoint do
  @moduledoc false
  use Phoenix.Endpoint, otp_app: :exagent_dashboard

  @session [store: :cookie, key: "_exagent_dashboard", signing_salt: "exagent-dashboard"]
  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]]

  plug Plug.Session, @session
  plug ExAgent.DashboardTest.Router
end

defmodule ExAgent.DashboardTest.Continuations do
  @moduledoc false
  # The host callbacks of the Continuations tab in the tests.
  @table ExAgent.DashboardTest.Store

  def table, do: @table
  def namespaces, do: ["dash", "other"]
  def scope(namespace), do: ExAgent.Store.scoped({ExAgent.Store.ETS, @table}, namespace)
end
