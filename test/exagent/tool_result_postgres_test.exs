defmodule ExAgent.ToolResultPostgresTest do
  use ExUnit.Case, async: false
  alias ExAgent.Tool.{OutputLimit, ResultStore.Postgres}
  @repo ExAgent.TestRepo
  @moduletag :postgres

  defmodule TrimPlanRepo do
    defdelegate transact(fun, opts), to: ExAgent.TestRepo

    def query("WITH ranked" <> _ = sql, params, opts) do
      result =
        ExAgent.TestRepo.query!(
          "EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) " <> sql,
          params,
          opts
        )

      %{rows: [[[%{"Plan" => plan}]]]} = result
      send(self(), {:trim_plan, plan})
      {:ok, result}
    end

    defdelegate query(sql, params, opts), to: ExAgent.TestRepo
  end

  setup_all do
    for _ <- 1..2, sql <- Postgres.migration_sql(:up, version: 1), do: @repo.query!(sql, [])
    :ok
  end

  setup do
    scope =
      "pg-results-#{System.unique_integer([:positive])}-#{Base.encode16(:crypto.strong_rand_bytes(8))}"

    on_exit(fn ->
      @repo.query!(
        "DELETE FROM exagent_tool_results WHERE scope = $1 OR scope = $2",
        [hash(scope), hash(scope <> "-other")]
      )
    end)

    %{scope: scope}
  end

  test "identical keys across scopes and runs, FIFO quotas and rejected writes", %{scope: scope} do
    a = Postgres.new(@repo, scope: scope, max_entries: 2, max_bytes: 6)
    b = Postgres.new(@repo, scope: scope <> "-other", max_entries: 1)
    assert :ok = Postgres.put(a, "r", "1", "aa")
    assert {:error, :expired} = Postgres.fetch(a, "s", "1")
    assert {:error, :expired} = Postgres.fetch(b, "r", "1")
    assert :ok = Postgres.put(a, "s", "1", "bb")
    assert :ok = Postgres.put(b, "r", "1", <<0, 97>>)
    assert {:error, :too_large} = Postgres.put(a, "r", "2", "1234567")
    assert {:error, :unavailable} = Postgres.put(a, "r", "1", "ccccc")
    assert {:ok, "aa"} = Postgres.fetch(a, "r", "1")
    assert :ok = Postgres.put(a, "r", "2", "cc")
    assert {:error, :expired} = Postgres.fetch(a, "r", "1")
    assert {:ok, "bb"} = Postgres.fetch(a, "s", "1")
    assert :ok = Postgres.put(a, "r", "3", "12345")
    assert {:error, :expired} = Postgres.fetch(a, "r", "2")
    assert {:error, :expired} = Postgres.fetch(a, "s", "1")
    assert {:ok, "12345"} = Postgres.fetch(a, "r", "3")
    assert {:ok, <<0, 97>>} = Postgres.fetch(b, "r", "1")
  end

  test "racing writers from distinct runs share a scope's admission lock", %{scope: scope} do
    s = Postgres.new(@repo, scope: scope, max_entries: 3, max_bytes: 10)

    writes =
      Task.async_stream(1..40, fn n -> Postgres.put(s, Integer.to_string(n), "r", "blob") end,
        max_concurrency: 10
      )

    assert Enum.all?(writes, &(&1 == {:ok, :ok}))

    assert %{rows: [[2, 8]]} =
             @repo.query!(
               "SELECT count(*), sum(octet_length(body)) FROM exagent_tool_results WHERE scope = $1",
               [hash(scope)]
             )
  end

  test "quota eviction avoids a second scan of neighboring scopes", %{scope: scope} do
    max_entries = 64
    store = Postgres.new(@repo, scope: scope, max_entries: max_entries)
    seed_run = hash(scope <> "-seed")
    own = hash(scope)

    assert {:ok, :done} =
             @repo.transact(fn ->
               create_temp_result_table()
               :ok = Postgres.put(store, "run", "oldest", "old")

               # Small rows expose the full target scan of a DELETE ... USING join.
               @repo.query!(
                 """
                 INSERT INTO exagent_tool_results (scope, run, ref, body, expires_at)
                 SELECT sha256($1::bytea || int4send(n)), $1, int4send(n), 'a'::bytea,
                        now() + interval '1 hour'
                 FROM generate_series(1, 2048) AS s(n)
                 UNION ALL
                 SELECT $2, $1, int4send(n), 'a'::bytea, now() + interval '1 hour'
                 FROM generate_series(1, $3::integer) AS s(n)
                 """,
                 [seed_run, own, max_entries - 1]
               )

               @repo.query!("ANALYZE exagent_tool_results")
               measured = Postgres.new(TrimPlanRepo, scope: scope, max_entries: max_entries)
               assert :ok = Postgres.put(measured, "run", "newest", "new")
               assert_received {:trim_plan, plan}

               # The ranking sees the scope's rows, and the delete looks up one victim.
               rows_examined = result_rows_examined(plan)
               assert rows_examined > 0
               assert rows_examined <= max_entries + 2

               assert {:error, :expired} = Postgres.fetch(store, "run", "oldest")
               assert {:ok, "new"} = Postgres.fetch(store, "run", "newest")

               assert %{rows: [[2048]]} =
                        @repo.query!(
                          "SELECT count(*) FROM exagent_tool_results WHERE run = $1 AND scope <> $2",
                          [seed_run, own]
                        )

               {:ok, :done}
             end)
  end

  defp result_rows_examined(plan) do
    rows =
      if plan["Relation Name"] == "exagent_tool_results" and plan["Node Type"] != "ModifyTable" do
        examined =
          plan["Actual Rows"] + Map.get(plan, "Rows Removed by Filter", 0) +
            Map.get(plan, "Rows Removed by Index Recheck", 0)

        examined * plan["Actual Loops"]
      else
        0
      end

    Enum.reduce(Map.get(plan, "Plans", []), rows, &(&2 + result_rows_examined(&1)))
  end

  test "handling a duplicate result lets the enclosing transaction commit", %{scope: scope} do
    store = Postgres.new(@repo, scope: scope)

    assert {:ok, :handled} =
             @repo.transact(fn ->
               :ok = Postgres.put(store, "run", "ref", "original")
               assert {:error, :unavailable} = Postgres.put(store, "run", "ref", "replacement")
               {:ok, :handled}
             end)

    assert {:ok, "original"} = Postgres.fetch(store, "run", "ref")
  end

  test "expiry uses database time, gives a correctable reader error and sweep bounds abandoned scopes",
       %{scope: scope} do
    # The sweep is Repo-wide. Exercise it against isolated rows, even when
    # the suite uses a database that already contains expired results.
    assert {:ok, :done} =
             @repo.transact(fn ->
               create_temp_result_table()
               check_expiry_and_sweep(scope)
               {:ok, :done}
             end)
  end

  defp create_temp_result_table do
    @repo.query!(
      "CREATE TEMP TABLE exagent_tool_results (LIKE exagent_tool_results INCLUDING ALL) ON COMMIT DROP",
      []
    )
  end

  defp check_expiry_and_sweep(scope) do
    a = Postgres.new(@repo, scope: scope, ttl_ms: 400)
    for ref <- ["1", "2"], do: assert(:ok = Postgres.put(a, "r", ref, "old"))
    b = Postgres.new(@repo, scope: scope <> "-other")
    assert :ok = Postgres.put(b, "r", "1", "live")
    assert {:ok, "old"} = Postgres.fetch(a, "r", "1")
    @repo.query!("SELECT pg_sleep(0.42)", [])
    [reader | _] = OutputLimit.tools(OutputLimit.new(offload: {Postgres, a}))

    assert {:tool_error, "Result expired." <> _} =
             reader.call.(%ExAgent.RunContext{run_id: "r"}, %{ref: "1"})

    assert {:ok, 1} = Postgres.cleanup_expired(@repo, 1)
    assert {:ok, 1} = Postgres.cleanup_expired(@repo, 1)
    assert {:ok, "live"} = Postgres.fetch(b, "r", "1")

    assert %{rows: [[0]]} =
             @repo.query!("SELECT count(*) FROM exagent_tool_results WHERE scope = $1", [
               hash(scope)
             ])
  end

  test "connection failure stays unavailable and stricter isolation refuses admission", %{
    scope: scope
  } do
    a = Postgres.new(@repo, scope: scope)

    assert {:ok, :handled} =
             @repo.transact(fn ->
               @repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ", [])
               assert {:error, :unavailable} = Postgres.put(a, "run", "ref", "text")
               {:ok, :handled}
             end)

    assert {:error, :expired} = Postgres.fetch(a, "run", "ref")
    prev = @repo.put_dynamic_repo(__MODULE__.Missing)

    try do
      assert {:error, :unavailable} = Postgres.fetch(a, "run", "ref")
      assert {:error, :unavailable} = Postgres.put(a, "run", "ref", "text")
      assert {:error, :unavailable} = Postgres.cleanup_expired(@repo)
    after
      @repo.put_dynamic_repo(prev)
    end
  end

  test "explicit orphan cleanup deletes only the requested run in bounded batches", %{
    scope: scope
  } do
    a = Postgres.new(@repo, scope: scope)
    b = Postgres.new(@repo, scope: scope <> "-other")
    for ref <- ["1", "2", "3"], do: assert(:ok = Postgres.put(a, "r", ref, "private"))
    assert :ok = Postgres.put(a, "live", "1", "other run")
    assert :ok = Postgres.put(b, "r", "1", "other scope")
    assert {:ok, 2} = Postgres.delete_run(a, "r", 2)
    assert {:ok, 1} = Postgres.delete_run(a, "r", 2)
    assert {:ok, 0} = Postgres.delete_run(a, "r", 2)
    assert {:ok, "other run"} = Postgres.fetch(a, "live", "1")
    assert {:ok, "other scope"} = Postgres.fetch(b, "r", "1")
  end

  defp hash(key), do: :crypto.hash(:sha256, key)

  test "stream offloads a binary slice and SQL observers receive no result content", %{
    scope: scope
  } do
    alias ExAgent.Message.Part
    handle = Postgres.new(@repo, scope: scope)
    owner = self()
    event = @repo.config()[:telemetry_prefix] ++ [:query]
    :ok = :telemetry.attach({__MODULE__, owner}, event, &__MODULE__.observe_query/4, owner)
    on_exit(fn -> :telemetry.detach({__MODULE__, owner}) end)
    @repo.query!("SELECT 1", [])
    assert_received {:query, "SELECT 1"}

    source =
      ExAgent.Tool.new(
        name: "large",
        call: fn _, _ ->
          :binary.part(String.duplicate("abcdef", 200_000), 0, 128_000)
        end
      )

    call = %Part.ToolCall{tool_name: "large", tool_call_id: "1", args: %{}}
    cap = OutputLimit.new(max_bytes: 256, offload: {Postgres, handle})

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "ok"]},
        tools: [source],
        capabilities: [cap]
      )

    assert {:result, result} = agent |> ExAgent.run_stream("go") |> Enum.to_list() |> List.last()

    [preview] =
      for %Part.ToolReturn{content: text} <- ExAgent.Message.parts(result.messages), do: text

    assert byte_size(preview) <= 256
    assert {:ok, full} = Postgres.fetch(handle, result.run_id, OutputLimit.reference(preview))
    assert byte_size(full) == 128_000
    assert :binary.referenced_byte_size(full) == byte_size(full)
    refute_received {:query, "INSERT INTO exagent_tool_results" <> _}
    refute_received {:query, "SELECT body FROM exagent_tool_results" <> _}
  end

  def observe_query(_event, _measurements, metadata, owner),
    do: send(owner, {:query, metadata.query})
end
