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

  def on_mount(:default, _, session, socket) do
    {:cont, Phoenix.Component.assign(socket, :exagent_operator, session["test_operator"])}
  end

  def authorize(operator, action, target) do
    parent = Application.fetch_env!(:exagent_dashboard, :inspector_test_pid)
    send(parent, {:authorize, operator, action, target})

    if operator == "operator-42", do: :ok, else: {:error, "private authorization detail"}
  end

  def capture_target("operator-42", _target),
    do: Application.fetch_env!(:exagent_dashboard, :inspector_test_capture_target)

  def capture_redact(:model_text, value) do
    if Application.get_env(:exagent_dashboard, :inspector_test_redaction_failure) do
      raise "private redaction exception: #{value}"
    end

    {:ok, "safe answer"}
  end

  def capture_redact(:input, _), do: {:ok, "safe prompt"}
  def capture_redact(:output, _), do: {:ok, "safe answer"}
  def capture_redact(:expected, value), do: {:ok, value}
  def capture_redact(:tool_name, "write_effect"), do: {:ok, "write_effect"}
  def capture_redact(:tool_arguments, _), do: {:ok, %{"value" => "safe argument"}}
  def capture_redact(:tool_result, _), do: {:ok, "safe receipt"}

  def redact(:history, _), do: "<span>filtered history</span>"
  def redact(:args, _), do: "filtered args"
  def redact(:content, data), do: raise("private redaction exception: #{inspect(data)}")
end
