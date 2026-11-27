defmodule ExAgent.Mix.CatalogLockTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Tool}
  alias ExAgent.Mix.CatalogLock

  setup do
    setting = Application.fetch_env(:exagent, :exagent_catalog_lock)

    on_exit(fn ->
      case setting do
        {:ok, value} -> Application.put_env(:exagent, :exagent_catalog_lock, value)
        :error -> Application.delete_env(:exagent, :exagent_catalog_lock)
      end
    end)
  end

  @tag :tmp_dir
  test "a missing or relabeled definition cannot pass the gate or replace the lock", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "catalog.lock")
    {old, _, old_binding} = first = entry("first")
    {new, new_agent, _} = second = entry("second")
    select(old, [first])

    assert {:error, :missing_lock} = CatalogLock.check(:exagent, path)
    assert {:ok, ^old} = CatalogLock.write(:exagent, path)
    original = File.read!(path)
    assert {:ok, ^old} = CatalogLock.check(:exagent, path)

    select(new, [second])
    assert {:error, {:missing_version, ^old}} = CatalogLock.check(:exagent, path)
    assert {:error, {:missing_version, ^old}} = CatalogLock.write(:exagent, path)
    assert CatalogLock.action({:missing_version, old}) =~ "Restore review version"

    select(new, [second, {old, new_agent, old_binding}])
    assert {:error, {:changed_version, ^old}} = CatalogLock.check(:exagent, path)
    assert {:error, {:changed_version, ^old}} = CatalogLock.write(:exagent, path)
    assert File.read!(path) == original

    select(new, [second, first])
    assert {:error, :refresh_lock} = CatalogLock.check(:exagent, path)
    assert {:ok, ^new} = CatalogLock.write(:exagent, path)
    assert {:ok, ^new} = CatalogLock.check(:exagent, path)
    refreshed = File.read!(path)
    assert {:ok, ^new} = CatalogLock.write(:exagent, path)
    assert File.read!(path) == refreshed

    select(new, [second])
    assert {:error, {:missing_version, ^old}} = CatalogLock.check(:exagent, path)
  end

  @tag :tmp_dir
  test "malformed or duplicate-key files fail closed", %{tmp_dir: dir} do
    path = Path.join(dir, "catalog.lock")
    {ref, _, _} = first = entry("first")
    select(ref, [first])
    assert {:ok, ^ref} = CatalogLock.write(:exagent, path)
    valid = File.read!(path)

    duplicate =
      String.replace(valid, ~s("schema_version":1), ~s("schema_version":2,"schema_version":1))

    File.write!(path, duplicate)

    assert {:error, :invalid_lock} = CatalogLock.check(:exagent, path)
    assert {:error, :invalid_lock} = CatalogLock.write(:exagent, path)
    assert File.read!(path) == duplicate
  end

  def target(ref, entries), do: {ref, Catalog.new(entries)}

  defp select(ref, entries) do
    Application.put_env(:exagent, :exagent_catalog_lock, {__MODULE__, :target, [ref, entries]})
  end

  defp entry(description) do
    tool = Tool.new(name: "review", description: description, call: fn _, args -> {:ok, args} end)
    agent = ExAgent.new(model: "test", tools: [tool])

    binding = %{
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "model", "version" => "1"},
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn model, _ -> {:ok, model} end}
    }

    {:ok, ref} =
      Catalog.fingerprint([id: "review", agent: agent] ++ Enum.to_list(binding))

    {ref, agent, Map.put(binding, :definition, ref)}
  end
end
