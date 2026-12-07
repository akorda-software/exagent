defmodule ExAgent.Mix.CatalogLockTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Handoff, Tool}
  alias ExAgent.MCP.Client
  alias ExAgent.Mix.CatalogLock
  alias ExAgent.Test.MCPHTTPServer

  setup do
    for key <- [:exagent_catalog_lock, :exagent_background_catalogs] do
      setting = Application.fetch_env(:exagent, key)

      on_exit(fn ->
        case setting do
          {:ok, value} -> Application.put_env(:exagent, key, value)
          :error -> Application.delete_env(:exagent, key)
        end
      end)
    end

    :ok
  end

  @tag :tmp_dir
  test "the deployment lock verifies new and retained background definitions alongside the primary",
       %{tmp_dir: dir} do
    path = Path.join(dir, "catalog.lock")
    {primary, _, _} = original = entry("chat")
    {first, _, _} = background = entry("background")
    {next, _, _} = updated = entry("updated background")
    select(primary, [original])
    assert {:ok, ^primary} = CatalogLock.write(:exagent, path)

    select_background(job: {__MODULE__, :target, [first, [background]]})
    assert {:error, :refresh_lock} = CatalogLock.check(:exagent, path)
    assert {:ok, ^primary} = CatalogLock.write(:exagent, path)
    assert {:ok, ^primary} = CatalogLock.check(:exagent, path)

    select_background(job: {__MODULE__, :target, [next, [updated]]})
    assert {:error, {:missing_version, ^first}} = CatalogLock.write(:exagent, path)

    select_background(job: {__MODULE__, :target, [next, [background, updated]]})
    assert {:error, :refresh_lock} = CatalogLock.check(:exagent, path)
    assert {:ok, ^primary} = CatalogLock.write(:exagent, path)
    assert {:ok, ^primary} = CatalogLock.check(:exagent, path)

    assert %{"active" => ^primary, "entries" => entries} = path |> File.read!() |> Jason.decode!()
    assert MapSet.new(entries, & &1["reference"]) == MapSet.new([primary, first, next])

    select_background(
      job: {__MODULE__, :target, [next, [background, updated]]},
      duplicate: {__MODULE__, :target, [primary, [original]]}
    )

    assert {:error, {:duplicate_version, ^primary}} = CatalogLock.write(:exagent, path)
  end

  @tag :tmp_dir
  test "the catalog task distinguishes a missing target from a raising callback", %{tmp_dir: dir} do
    path = "priv/exagent/catalog.lock"
    private = "private-mfa-argument"
    {ref, _, _} = item = entry("first")
    select(ref, [item])

    File.cd!(dir, fn ->
      assert {:ok, ^ref} = CatalogLock.write(:exagent, path)
      original = File.read!(path)

      Application.delete_env(:exagent, :exagent_catalog_lock)

      assert_raise Mix.Error, ~r/Configure :exagent_catalog_lock/, fn ->
        Mix.Tasks.Exagent.Catalog.Lock.run(["--check"])
      end

      Application.put_env(:exagent, :exagent_catalog_lock, {__MODULE__, :raise_target, [private]})

      error =
        assert_raise Mix.Error,
                     ~r/callback failed \(ArgumentError\): missing catalog fixture/,
                     fn ->
                       Mix.Tasks.Exagent.Catalog.Lock.run(["--check"])
                     end

      refute error.message =~ private

      for callback <- [:guarded_target, :unmatched_target] do
        Application.put_env(:exagent, :exagent_catalog_lock, {__MODULE__, callback, [private]})
        assert {:error, reason} = CatalogLock.write(:exagent, path)
        action = CatalogLock.action(reason)
        assert action =~ "callback failed"
        refute action =~ private
      end

      assert File.read!(path) == original
    end)
  end

  @tag :tmp_dir
  test "the catalog task redacts nested arguments and omits exception terms", %{tmp_dir: dir} do
    secret = "postgres://user:private-fixture@db/prod"
    escaped = "private\nmultiline"
    nested = %{secret => {[%{dsn: escaped}], :fixture}}

    File.cd!(dir, fn ->
      {ref, _, _} = item = entry("nested")
      select(ref, [item])
      assert {:ok, ^ref} = CatalogLock.write(:exagent, "priv/exagent/catalog.lock")

      assert_raise Mix.Error, ~r/active Mix project root/, fn ->
        Mix.Tasks.Exagent.Catalog.Lock.run([])
      end

      Application.put_env(:exagent, :exagent_catalog_lock, {__MODULE__, :raise_nested, [nested]})

      error =
        assert_raise Mix.Error,
                     ~r/callback failed \(ArgumentError\): missing catalog fixture/,
                     fn ->
                       Mix.Tasks.Exagent.Catalog.Lock.run(["--check"])
                     end

      assert error.message =~ "[redacted]"
      refute error.message =~ secret
      refute error.message =~ inspect(escaped)

      Application.put_env(:exagent, :exagent_catalog_lock, {__MODULE__, :raise_erlang, [nested]})

      error =
        assert_raise Mix.Error, ~r/callback failed \(ErlangError\)/, fn ->
          Mix.Tasks.Exagent.Catalog.Lock.run(["--check"])
        end

      refute error.message =~ secret
      refute error.message =~ "private-error-reason"
    end)
  end

  @tag :tmp_dir
  test "before first deployment, deleting the initial lock allows recording a changed draft", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "catalog.lock")
    {first_ref, _, _} = first = entry("first draft")
    {final_ref, _, _} = final = entry("deployment draft")
    select(first_ref, [first])
    assert {:ok, ^first_ref} = CatalogLock.write(:exagent, path)

    select(final_ref, [final])
    assert {:error, {:missing_version, ^first_ref}} = CatalogLock.write(:exagent, path)
    File.rm!(path)

    assert {:ok, ^final_ref} = CatalogLock.write(:exagent, path)
    assert {:ok, ^final_ref} = CatalogLock.check(:exagent, path)

    assert %{"entries" => [%{"reference" => ^final_ref}]} =
             path |> File.read!() |> Jason.decode!()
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
  test "rejects the pre-settings fingerprint without rewriting the lock", %{tmp_dir: dir} do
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

    original =
      Jason.encode!(%{"schema_version" => 1, "active" => previous, "entries" => [legacy]})

    File.write!(path, original)
    select(previous, [{previous, agent, Map.put(binding, :definition, previous)}])
    assert {:error, {:changed_version, ^previous}} = CatalogLock.check(:exagent, path)
    assert {:error, {:changed_version, ^previous}} = CatalogLock.write(:exagent, path)
    assert File.read!(path) == original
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
  def raise_target(private), do: raise(ArgumentError, "missing catalog fixture #{private}")
  def raise_nested(value), do: raise_target(inspect(value))
  def raise_erlang(value), do: :erlang.error({:connect_failed, "private-error-reason", value})
  def guarded_target(:available), do: nil

  def unmatched_target(private) do
    {:ok, target} = private
    target
  end

  def dump(_), do: {:ok, %{}}
  def load(model, _), do: {:ok, model}

  defp select(ref, entries) do
    Application.put_env(:exagent, :exagent_catalog_lock, {__MODULE__, :target, [ref, entries]})
  end

  defp select_background(callbacks),
    do: Application.put_env(:exagent, :exagent_background_catalogs, callbacks)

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
