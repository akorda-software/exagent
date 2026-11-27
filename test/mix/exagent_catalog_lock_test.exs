defmodule ExAgent.Mix.CatalogLockTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Handoff, Permissions, Tool}
  alias ExAgent.MCP.Client
  alias ExAgent.Mix.CatalogLock
  alias ExAgent.Test.MCPHTTPServer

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
  test "refreshes a prior lock and pins settings under its retained reference", %{tmp_dir: dir} do
    path = Path.join(dir, "catalog.lock")

    delegate =
      Handoff.new(
        id: "delegate",
        description: "Transfer the review",
        agent: ExAgent.new(model: "test", name: "Destination")
      )

    agent = ExAgent.new(model: "test", handoffs: [delegate])

    binding = %{
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "model", "version" => "1"},
      model_codec: %{dump: &__MODULE__.dump/1, load: &__MODULE__.load/2}
    }

    # Hashes from bef9485, including turn permissions on
    # the active reference and the unadorned fingerprint of the entry.
    previous = %{
      "id" => "review",
      "version" => "65751b827b0931b94f7885762cd2401c1462f4830a00c2c7b90b50264ada1477"
    }

    legacy = %{
      "reference" => previous,
      "fingerprint" => "b8b8e83648f42c373eea07366954a1a7718f2737fc6904909de5ef4030e42cde"
    }

    File.write!(
      path,
      Jason.encode!(%{"schema_version" => 1, "active" => previous, "entries" => [legacy]})
    )

    retained = {previous, agent, Map.put(binding, :definition, previous)}

    select(previous, [retained])
    assert {:ok, ^previous} = CatalogLock.check(:exagent, path)

    opts = [id: "review", agent: agent] ++ Enum.to_list(binding)
    perms = Permissions.new!(default: :ask)
    assert {:ok, active} = Catalog.fingerprint(Keyword.put(opts, :permissions, perms))
    assert active != previous
    current = {active, agent, Map.put(binding, :definition, active)}
    select(active, [retained, current])

    assert {:error, :refresh_lock} = CatalogLock.check(:exagent, path)
    assert {:ok, ^active} = CatalogLock.write(:exagent, path)
    assert {:ok, ^active} = CatalogLock.check(:exagent, path)

    assert {:ok, %{"version" => new_digest}} = Catalog.fingerprint(opts)
    assert %{"entries" => entries} = path |> File.read!() |> Jason.decode!()
    assert %{"reference" => previous, "fingerprint" => new_digest} in entries
    refute legacy in entries

    changed = %{agent | tool_timeout: agent.tool_timeout + 1}
    select(active, [{previous, changed, elem(retained, 2)}, current])
    assert {:error, {:changed_version, ^previous}} = CatalogLock.check(:exagent, path)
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

  @tag :tmp_dir
  test "the deployment lock warns about live remote tools and accepts the same reference pinned",
       %{tmp_dir: dir} do
    peer = start_supervised!({MCPHTTPServer, owner: self()})
    principal = %{"id" => "fixture", "version" => "1"}

    opts = [
      transport: :streamable_http,
      url: MCPHTTPServer.url(peer),
      protocol_version: "2025-06-18",
      continuation_binding: %{
        endpoint: %{"id" => "review", "version" => "1"},
        principal: principal
      },
      headers_provider: fn _ -> {:ok, principal, []} end
    ]

    {:ok, live} = Client.start_link(opts)
    assert {:ok, [original]} = Client.tools(live)
    assert {:ok, bytes} = Client.snapshot(live)
    assert :ok = Client.close(live)
    {ref, _, _} = item = agent_entry(original)
    select(ref, [item])

    path = Path.join(dir, "catalog.lock")
    warn = fn names -> send(self(), {:unpinned, names}) end
    assert {:ok, ^ref} = CatalogLock.write(:exagent, path, warn)
    assert_received {:unpinned, ["echo"]}
    assert {:ok, ^ref} = CatalogLock.check(:exagent, path, warn)
    assert_received {:unpinned, ["echo"]}

    requests = MCPHTTPServer.journal(peer)
    {:ok, pinned} = Client.start_link([pinned: bytes] ++ opts)
    assert {:ok, [tool]} = Client.tools(pinned)
    {^ref, _, _} = item = agent_entry(tool)
    select(ref, [item])
    assert {:ok, ^ref} = CatalogLock.check(:exagent, path, warn)
    refute_received {:unpinned, _}
    assert MCPHTTPServer.journal(peer) == requests
  end

  def target(ref, entries), do: {ref, Catalog.new(entries)}
  def dump(_), do: {:ok, %{}}
  def load(model, _), do: {:ok, model}

  defp select(ref, entries) do
    Application.put_env(:exagent, :exagent_catalog_lock, {__MODULE__, :target, [ref, entries]})
  end

  defp entry(description) do
    Tool.new(name: "review", description: description, call: fn _, args -> {:ok, args} end)
    |> agent_entry()
  end

  defp agent_entry(tool) do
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
