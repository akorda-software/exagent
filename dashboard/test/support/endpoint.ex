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
        exagent_runs: {ExAgent.Dashboard, config: :runs},
        exagent_saved: {ExAgent.Dashboard, config: :saved},
        exagent_scoped: {ExAgent.Dashboard, config: :scoped},
        exagent_raising: {ExAgent.Dashboard, config: :raising_redactor},
        inspector: {ExAgent.Dashboard, config: :inspector},
        inspector_redacted: {ExAgent.Dashboard, config: :inspector_redacted},
        inspector_actions: {ExAgent.Dashboard, config: :inspector_actions},
        inspector_disabled: {ExAgent.Dashboard, config: :inspector_disabled}
      ],
      on_mount: [ExAgent.DashboardTest.InspectorFixture]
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
  def redact(:args, _args, "synthetic-redactor-option"), do: "approved-for-display"
  def raise_on_args(:args, args), do: raise("private formatter diagnostic: #{inspect(args)}")
end

defmodule ExAgent.DashboardTest.Inventory do
  @moduledoc false

  def namespaces, do: Application.fetch_env!(:exagent_dashboard, :test_namespaces)

  def scope(namespace) do
    table = Application.fetch_env!(:exagent_dashboard, :test_store)
    ExAgent.Store.scoped({ExAgent.Store.ETS, table}, namespace)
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
