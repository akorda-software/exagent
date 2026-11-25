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
           ]},
        exagent_saved:
          {ExAgent.Dashboard,
           content: {:redact, {ExAgent.DashboardTest.Redactor, :redact, []}},
           conversations: [
             scope: {ExAgent.DashboardTest.HeaderStore, :scope, []},
             namespaces: {ExAgent.DashboardTest.HeaderStore, :namespaces, []},
             limit: 2
           ]}
      ]
    )
  end
end

defmodule ExAgent.DashboardTest.HeaderStore do
  @moduledoc false
  alias ExAgent.Store
  alias ExAgent.DashboardTest.Continuations

  def namespaces, do: ~w(dash other broken wrong)
  def scope("wrong"), do: scope("other")
  def scope(namespace), do: Store.scoped({__MODULE__, Continuations.table()}, namespace)

  def list_agent_headers(_table, "broken", _after, _count),
    do: {:error, {:exception, %RuntimeError{message: "private-store-diagnostic"}}}

  def list_agent_headers(table, namespace, after_key, count),
    do: Store.ETS.list_agent_headers(table, namespace, after_key, count)
end

defmodule ExAgent.DashboardTest.Redactor do
  @moduledoc false
  def redact(:args, _), do: "approved-for-display"
  def redact(_class, value), do: value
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
