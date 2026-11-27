defmodule ExAgent.ContinuationPostgresContractTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Continuation, Server, Session, Store, RuntimeIdentity}
  alias ExAgent.Continuation.{Lease, Record, RunHeader}
  alias ExAgent.Store.Postgres.Leases
  import ExAgent.Test.ContinuationFixtures

  # Scripted Repo protocol fixture ONLY. No SQL engine, durable storage, concurrent
  # transaction isolation or real rollback is certified by these assertions.
  defmodule Repo do
    def script(steps), do: Process.put({__MODULE__, :steps}, steps)
    def remaining, do: Process.get({__MODULE__, :steps}, [])

    def query(sql, params, log: false, telemetry_event: nil), do: query(sql, params)

    def query(sql, params) do
      send(self(), {:sql, sql, params})
      [{match, result} | rest] = remaining()
      unless match.(sql, params), do: raise("unexpected SQL protocol step: #{sql}")
      Process.put({__MODULE__, :steps}, rest)
      result
    end

    def transaction(fun, opts) do
      send(self(), {:transaction, opts})

      try do
        result = fun.()
        send(self(), :commit)
        {:ok, result}
      catch
        {:rollback, reason} ->
          send(self(), {:rolled_back, reason})
          {:error, reason}
      end
    end

    def rollback(reason), do: throw({:rollback, reason})
  end

  defp store, do: Store.scoped({Store.Postgres, {Repo, table: "r4_fixture"}}, "tenant-a")

  defp physical do
    {:ok, encoded} = RuntimeIdentity.key("tenant-a", :agent, "conversation")
    "agent:" <> encoded
  end

  defp step(fragment, rows),
    do: {fn sql, _ -> String.contains?(sql, fragment) end, {:ok, %{rows: rows}}}

  defp schema_step(rows) do
    {fn sql, [~s("r4_fixture"), index] ->
       sql =~ "pg_catalog.pg_attribute" and sql =~ "pg_catalog.pg_index" and
         String.starts_with?(index, "exagent_run_headers_v4_")
     end, {:ok, %{rows: rows}}}
  end

  defp subject_step(phase \\ "open") do
    {:ok, id} = RuntimeIdentity.key("tenant-a", :agent, "conversation")
    digest = :crypto.hash(:sha256, id) |> Base.encode16(case: :lower)
    marker = "retention_subject:" <> digest

    {fn sql, params -> sql =~ "FOR SHARE" and params == [marker] end, {:ok, %{rows: [[phase]]}}}
  end

  defp locked_root(rows),
    do: [
      step("SET LOCAL statement_timeout", []),
      subject_step(),
      step("FOR UPDATE", rows)
    ]

  defp transaction_prefix(rows, now, level \\ nil),
    do: locked_root(rows) ++ [schema_step([[now, true, level]])]

  test "missing SQL 4 stops both interfaces before an update or a page read" do
    Repo.script(locked_root([]) ++ [schema_step([[1_000, false, nil]])])

    assert {:error, {:store_migration_required, 4}} =
             Store.transition(store(), :agent, "conversation", :absent, create())

    assert_receive {:rolled_back, {:store_migration_required, 4}}
    refute_received :commit
    assert Repo.remaining() == []

    Repo.script([schema_step([[false]])])
    assert {:error, {:store_migration_required, 4}} = Continuation.list_runs(store())
    assert Repo.remaining() == []
    refute_received {:sql, "SELECT key, continuation_header" <> _, _}
  end

  test "a sealed subject rejects a new record before locking the journal" do
    Repo.script([step("SET LOCAL statement_timeout", []), subject_step("sealed")])

    assert {:error, :subject_erased} =
             Store.transition(store(), :agent, "conversation", :absent, create())

    assert_receive {:rolled_back, :subject_erased}
    refute_received {:sql, "INSERT" <> _, _}
    refute_received :commit
    assert Repo.remaining() == []
  end

  test "unscoped listing sends the physical reserved prefix as a query parameter" do
    prefix = "agent:" <> RuntimeIdentity.reserved_prefix()
    Repo.script([step(~s(FROM "legacy_read"), [])])
    assert {:ok, []} = Store.list_agent_snapshots({Store.Postgres, {Repo, table: "legacy_read"}})
    assert_received {:sql, sql, [^prefix]}
    assert sql =~ ~s|left(key, length($1)) COLLATE "C" <> $1|
    refute sql =~ prefix
    assert Repo.remaining() == []
  end

  test "existing row transition locks before clock, updates once and commits receipt" do
    record = ready()
    {:ok, bytes} = Record.encode(record, key())

    Repo.script(
      transaction_prefix([[bytes]], 1_001, "1") ++
        [step("UPDATE", [[physical()]]), step("ON CONFLICT (key) DO UPDATE", [])]
    )

    assert {:ok, %{record: claimed}} =
             Store.transition(store(), :agent, "conversation", 1, claim())

    assert claimed["revision"] == 2
    assert Repo.remaining() == []
    assert_receive {:transaction, [timeout: 5_000]}
    assert_receive :commit
    assert_receive {:sql, update, [key, written, header]}
    assert update =~ "UPDATE"
    assert update =~ "data = $2"
    assert update =~ "continuation_header = $3"
    assert key == physical()
    assert {:ok, ^claimed} = Record.decode(written, key())
    assert {:ok, %{status: :claimed, revision: 2}} = RunHeader.read(header, key())

    lease_key = Leases.key(physical())
    assert_receive {:sql, insert, [^lease_key, projection]}
    assert insert =~ "ON CONFLICT (key) DO UPDATE"
    assert Jason.decode!(projection) == Lease.project(claimed)
  end

  test "a locked replay validates its stored document once inside the CAS" do
    parent = self()
    bytes = cancelled_bytes()
    command = command("cancel")

    worker =
      Task.async(fn ->
        receive do
          :replay -> :ok
        end

        Repo.script(transaction_prefix([[bytes]], 1_002))
        result = Store.Postgres.transition({Repo, table: "r4_fixture"}, key(), 1, command)
        send(parent, {:replayed, result, Repo.remaining()})

        receive do
          :stop -> :ok
        end
      end)

    pid = worker.pid
    session = :trace.session_create(:locked_record_validation, self(), [])
    mfa = {Record, :validate_and_encode, 3}

    try do
      assert 1 = :trace.function(session, mfa, true, [:local])
      assert 1 = :trace.process(session, pid, true, [:call, :arity])
      send(pid, :replay)
      assert_receive {:replayed, {:ok, %{record: %{"revision" => 2}, replayed: true}}, []}, 5_000
      delivered = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^delivered}, 5_000
      assert_received {:trace, ^pid, :call, ^mfa}
      refute_received {:trace, ^pid, :call, ^mfa}
    after
      :trace.session_destroy(session)
      send(pid, :stop)
      Task.await(worker)
    end
  end

  defp cancelled_bytes do
    {:ok, %{record: record}} =
      ExAgent.Continuation.Transition.apply(ready(), key(), 1, command("cancel"), 1_001)

    {:ok, bytes} = Record.encode(record, key())
    bytes
  end

  defp delete_step(rows) do
    {fn sql, params -> sql =~ "DELETE FROM" and params == [physical()] end,
     {:ok, %{command: :delete, num_rows: length(rows), rows: rows}}}
  end

  test "delete denied with zero affected rows conflicts and rolls back instead of acknowledging" do
    Repo.script(transaction_prefix([[cancelled_bytes()]], 1_003) ++ [delete_step([])])

    assert {:error, :conflict} =
             Store.transition(
               store(),
               :agent,
               "conversation",
               2,
               command("delete", %{"before" => 1_002})
             )

    assert_receive {:rolled_back, :conflict}
    refute_receive :commit
    assert Repo.remaining() == []
  end

  test "delete acknowledges the returned physical key and preserves SQL errors" do
    Repo.script(transaction_prefix([[cancelled_bytes()]], 1_003) ++ [delete_step([[physical()]])])
    delete = command("delete", %{"before" => 1_002})

    assert {:ok, %{record: nil, receipt: nil, replayed: false}} =
             Store.transition(store(), :agent, "conversation", 2, delete)

    assert_receive :commit
    assert_receive {:sql, "DELETE FROM" <> sql, [_]}
    assert sql =~ "RETURNING key"
    assert Repo.remaining() == []

    Repo.script(
      transaction_prefix([[cancelled_bytes()]], 1_003) ++
        [{fn sql, _ -> sql =~ "DELETE FROM" end, {:error, :synthetic_delete_denial}}]
    )

    assert {:error, :synthetic_delete_denial} =
             Store.transition(store(), :agent, "conversation", 2, delete)

    assert_receive {:rolled_back, :synthetic_delete_denial}
    refute_receive :commit
    assert Repo.remaining() == []
  end

  test "absent delete stays not_found and retained receipt replay performs no delete" do
    Repo.script(transaction_prefix([], 1_003))

    assert {:error, :not_found} =
             Store.transition(
               store(),
               :agent,
               "conversation",
               2,
               command("delete", %{"before" => 1_002})
             )

    assert_receive {:rolled_back, :not_found}
    refute_receive :commit
    assert Repo.remaining() == []

    Repo.script(transaction_prefix([[cancelled_bytes()]], 1_003))

    assert {:ok, %{replayed: true, record: %{"revision" => 2}}} =
             Store.transition(store(), :agent, "conversation", 1, command("cancel"))

    assert_receive :commit
    refute_receive {:sql, "DELETE FROM" <> _, _}
    assert Repo.remaining() == []
  end

  test "lost create race re-reads locked winner and cannot report two winners" do
    {:ok, bytes} = Record.encode(ready(), key())
    loser = %{create() | "operation_id" => "loser"}

    Repo.script(
      transaction_prefix([], 1_000) ++
        [
          step("DO NOTHING RETURNING", []),
          step("FOR UPDATE", [[bytes]]),
          step("clock_timestamp()) * 1000", [[1_001]])
        ]
    )

    assert {:error, :conflict} = Store.transition(store(), :agent, "conversation", :absent, loser)
    assert_receive {:rolled_back, :conflict}
    refute_receive :commit
    assert Repo.remaining() == []
  end

  test "lost create ACK can recover same operation from winner after conflict" do
    {:ok, bytes} = Record.encode(ready(), key())

    Repo.script(
      transaction_prefix([], 1_000) ++
        [
          step("DO NOTHING RETURNING", []),
          step("FOR UPDATE", [[bytes]]),
          step("clock_timestamp()) * 1000", [[1_001]])
        ]
    )

    assert {:ok, %{replayed: true, receipt: %{"revision" => 1}}} =
             Store.transition(store(), :agent, "conversation", :absent, create())

    assert_receive :commit
    assert Repo.remaining() == []
  end

  test "create persists the validated record from the post-insert clock sample" do
    Repo.script(
      transaction_prefix([], 1_000) ++
        [
          step("DO NOTHING RETURNING", [[physical()]]),
          step("clock_timestamp()) * 1000", [[1_001]]),
          step("UPDATE", [[physical()]])
        ]
    )

    assert {:ok, %{record: %{"created_at" => 1_001} = record}} =
             Store.transition(store(), :agent, "conversation", :absent, create())

    assert_received {:sql, "INSERT INTO " <> _, [_, provisional]}
    assert {:ok, %{"created_at" => 1_000}} = Record.decode(provisional, key())
    assert_received {:sql, "UPDATE " <> _, [_, committed, _header]}
    assert {:ok, ^record} = Record.decode(committed, key())
    assert Repo.remaining() == []
  end

  test "conflict and failed persistence roll back; no compensating success or fallback" do
    {:ok, bytes} = Record.encode(ready(), key())
    Repo.script(transaction_prefix([[bytes]], 1_001))
    assert {:error, :conflict} = Store.transition(store(), :agent, "conversation", 99, claim())
    assert_receive {:rolled_back, :conflict}

    Repo.script(
      transaction_prefix([[bytes]], 1_001) ++
        [{fn sql, _ -> sql =~ "UPDATE" end, {:error, :synthetic_disconnect}}]
    )

    assert {:error, :synthetic_disconnect} =
             Store.transition(store(), :agent, "conversation", 1, claim())

    assert_receive {:rolled_back, :synthetic_disconnect}
    refute_receive :commit
  end

  test "legacy writes and deletes protect an atomic record under the row lock" do
    {:ok, bytes} = Record.encode(ready(), key())

    Repo.script(locked_root([[bytes]]))

    assert {:error, :atomic_record_required} =
             Store.save_agent_snapshot(
               store(),
               ExAgent.Server.Snapshot.new(agent_id: "conversation")
             )

    assert_receive {:rolled_back, :atomic_record_required}
    refute_receive {:sql, "UPDATE" <> _, _}

    Repo.script(locked_root([[bytes]]))

    assert {:error, :atomic_record_required} =
             Store.delete_agent_snapshot(store(), "conversation")

    assert_receive {:rolled_back, :atomic_record_required}
    refute_receive {:sql, "DELETE" <> _, _}
  end

  test "legacy delete of initially absent row cannot erase a concurrently created envelope" do
    {:ok, bytes} = Record.encode(ready(), key())

    Repo.script(
      locked_root([]) ++
        [
          {fn sql, [_, nil] ->
             sql =~ "DELETE" and sql =~ ~s|data COLLATE "C" = $2| and
               sql =~ "RETURNING key"
           end, {:ok, %{rows: []}}},
          step("FOR UPDATE", [[bytes]])
        ]
    )

    assert {:error, :atomic_record_required} =
             Store.delete_agent_snapshot(store(), "conversation")

    assert_receive {:rolled_back, :atomic_record_required}
    refute_receive :commit
    assert Repo.remaining() == []
  end

  test "scan bounds physical rows and never turns DB error into empty success" do
    prefix = "agent:" <> RuntimeIdentity.namespace_prefix("tenant-a")
    range_end = binary_part(prefix, 0, byte_size(prefix) - 1) <> <<:binary.last(prefix) + 1>>
    order = ~s|ORDER BY key COLLATE "C" LIMIT $3|

    Repo.script([
      schema_step([[true]]),
      {fn sql, [^prefix, ^range_end, 3] ->
         sql =~ order and sql =~ ~s|key COLLATE "C" >= $1 AND key COLLATE "C" < $2| and
           String.starts_with?(sql, "SELECT key, continuation_header, snapshot_revision <>")
       end, {:error, :synthetic_db_failure}}
    ])

    assert {:error, :synthetic_db_failure} = Continuation.list_runs(store(), limit: 2)
    header = RunHeader.encode(ready(), false)
    Repo.script([schema_step([[true]]), step(order, [[physical(), header, nil]])])

    assert {:ok, %{items: [%{id: "conversation", status: :ready}], cursor: nil}} =
             Continuation.list_runs(store(), limit: 2)

    Repo.script([schema_step([[true]]), step(order, [[physical(), "{}", nil]])])
    assert {:error, :invalid_record} = Continuation.list_runs(store(), limit: 2)

    Repo.script([schema_step([[true]]), step(order, [[physical(), nil, nil]])])
    assert {:error, :run_header_missing} = Continuation.list_runs(store(), limit: 2)
    assert Repo.remaining() == []
  end

  test "the next SQL page uses the complete key returned by the previous page" do
    {:ok, encoded} = RuntimeIdentity.key("tenant-a", :agent, String.duplicate("a", 4091))
    long_key = "agent:" <> encoded
    order = ~s|ORDER BY key COLLATE "C" LIMIT $3|

    Repo.script([
      schema_step([[true]]),
      step(order, [[long_key, nil, true], [physical(), nil, true]]),
      schema_step([[true]]),
      {fn sql, [^long_key, _, 2] -> sql =~ ~s|key COLLATE "C" > $1| end, {:ok, %{rows: []}}}
    ])

    assert {:ok, %{items: [], cursor: cursor}} = Continuation.list_runs(store(), limit: 1)
    assert byte_size(cursor) > 4096 and cursor != long_key
    assert {:error, :invalid_scan} = Continuation.list_runs(store(), limit: 1, after: long_key)

    assert {:ok, %{items: [], cursor: nil}} =
             Continuation.list_runs(store(), limit: 1, after: cursor)

    assert Repo.remaining() == []
  end

  test "backfill skips a root that disappeared before it could lock it" do
    config = {Repo, table: "r4_fixture"}

    Repo.script([
      schema_step([[true]]),
      step("SELECT key FROM", [[physical()]]),
      step("SET LOCAL", []),
      step("FOR UPDATE", [])
    ])

    assert :ok = Store.Postgres.rebuild_run_headers(config)
    assert Repo.remaining() == []
    refute_received {:sql, "UPDATE" <> _, _}
  end

  test "PostgreSQL descriptor options are validated before runtime startup" do
    agent = ExAgent.new(model: %ExAgent.Models.Test{})

    for {config, message} <- [
          {{Repo, table: "invalid table"}, ~r/table identifier/},
          {{Repo, segments: :wrong}, ~r/:segments/},
          {{Repo, segments: true, segments: false}, ~r/:segments/},
          {{Repo, segements: true}, ~r/:segements/},
          {{nil, segments: true}, ~r/expected Repo/}
        ] do
      store = {Store.Postgres, config}

      assert_raise ArgumentError, message, fn -> Store.scoped(store, "tenant-a") end
      assert_raise ArgumentError, message, fn -> Server.start_link(agent: agent, store: store) end

      # Startup also checks a scoped descriptor passed as a value.
      scoped = %Store.Scope{store: store, namespace: "tenant-a"}

      assert_raise ArgumentError, message, fn ->
        Session.start_link(namespace: "tenant-a", store: scoped)
      end
    end

    refute_received {:sql, _, _}
  end

  test "durable workers reject invalid segment settings when defined" do
    for opts <- ["segments: :wrong", "segments: true, segments: false"] do
      assert_raise ArgumentError, ~r/Jobs.Durable.*:segments/, fn ->
        Code.compile_string("""
        defmodule #{inspect(__MODULE__)}.InvalidWorker do
          use ExAgent.Jobs.Durable, #{opts}
        end
        """)
      end
    end
  end

  test "create revalidates UTC expiry after INSERT may have waited on a unique conflict" do
    create = put_in(create(), ["payload", "execution", "deadline_at"], 1_010)

    Repo.script(
      transaction_prefix([], 1_000) ++
        [
          step("DO NOTHING RETURNING", [[physical()]]),
          step("clock_timestamp()) * 1000", [[1_010]])
        ]
    )

    assert {:error, :expired} = Store.transition(store(), :agent, "conversation", :absent, create)
    assert_receive {:rolled_back, :expired}
    refute_receive :commit
  end
end
