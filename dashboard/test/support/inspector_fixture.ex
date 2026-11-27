defmodule ExAgent.DashboardTest.InspectorFixture do
  @moduledoc false
  alias ExAgent.Store

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent_dashboard, adapter: Ecto.Adapters.Postgres
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(table: ExAgent.DashboardTest.InspectorFixture.table())
  end

  def table, do: "exagent_dashboard_snapshots"

  def scope(namespace) do
    store = Application.fetch_env!(:exagent_dashboard, :inspector_test_store)
    Store.scoped(store, namespace)
  end

  def namespaces, do: Application.fetch_env!(:exagent_dashboard, :inspector_test_namespaces)

  def redact(:history, _), do: "<span>filtered history</span>"
  def redact(:args, _), do: "filtered args"
  def redact(:content, data), do: raise("private redaction exception: #{inspect(data)}")
end
