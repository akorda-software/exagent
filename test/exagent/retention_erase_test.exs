defmodule ExAgent.RetentionEraseTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  alias ExAgent.{
    Continuation,
    Conversations,
    Jobs,
    Memory,
    Retention,
    Server,
    Session,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Models.Test
  alias ExAgent.Retention.Subject
  alias ExAgent.Server.Snapshot
  alias ExAgent.Test.ContinuationFixtures, as: Fixture
  alias ExAgent.Tool.ResultStore

  @namespace "tenant-a"
  @id "conversation"
  @table __MODULE__.Store
  @manager __MODULE__.Conversations
  @reference %{"task_id" => "task-1", "poll_interval_ms" => 1000}
  @receipt_stores ~w(snapshot journal admission_receipts event_buffer jobs follow_ups memory result_store eval provider_copies tombstone)a

  setup context do
    case context[:backend] do
      backend when backend in [:inline, :segmented] ->
        table = "retention_#{System.unique_integer([:positive])}"
        assert :ok = Store.Postgres.migrate(TestRepo, table)

        if backend == :segmented do
          for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
              do: TestRepo.query!(sql)
        end

        on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)

        adapter = {Store.Postgres, {TestRepo, table: table, segments: backend == :segmented}}
        %{store: Store.scoped(adapter, @namespace), adapter: adapter, table: table}

      _ ->
        start_supervised!({Store.ETS, name: @table})
        adapter = {Store.ETS, @table}
        %{store: Store.scoped(adapter, @namespace), adapter: adapter, table: nil}
    end
  end

  test "subject access rejects an unscoped store with a function clause error", c do
    assert %FunctionClauseError{module: Subject, function: :access, arity: 4} =
             assert_raise(FunctionClauseError, fn ->
               Subject.access(c.adapter, :agent, @id, :status)
             end)
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} erases the live Session without touching the agent with the same ID", c do
      opts = [
        store: c.store,
        namespace: @namespace,
        session_id: @id,
        participants: [Session.Participant.new(id: "participant", kind: :human)],
        shared_state: %{"value" => "private"}
      ]

      session = start_supervised!({Session, opts})
      assert {:ok, _} = Session.start(session)
      assert {:ok, saved} = Store.load_session_snapshot(c.store, @id)
      snapshot = Snapshot.new(agent_id: @id, history: [])
      assert :ok = Store.save_agent_snapshot(c.store, snapshot)

      assert {:ok, receipt} = Retention.erase(c.store, @id, kind: :session)
      assert receipt[:tombstone] == :sealed and receipt[:snapshot] == :deleted
      assert receipt[:event_buffer] == :deleted
      refute Process.alive?(session)

      reopening =
        Task.async(fn ->
          Process.flag(:trap_exit, true)
          Session.start_link(opts)
        end)

      assert {:error, {:restore_failed, :subject_erased}} = Task.await(reopening)
      assert {:error, :subject_erased} = Store.save_session_snapshot(c.store, saved)
      assert {:error, :subject_erased} = Store.delete_session_snapshot(c.store, @id)
      assert {:error, :not_found} = Store.load_session_snapshot(c.store, @id)
      assert {:ok, ^snapshot} = Store.load_agent_snapshot(c.store, @id)
    end

    for {module, kind, workflow} <- [
          {Composition, :composition, :sequence},
          {Flow, :flow, :parallel}
        ] do
      @tag backend: backend
      if backend != :ets, do: @tag(:postgres)

      test "#{backend} retains a claimed #{kind} and fences writes after deletion", c do
        caller = self()
        module = unquote(module)
        kind = unquote(kind)

        agent =
          ExAgent.new(
            model: %Test{
              script: [
                fn _, _ ->
                  send(caller, {:workflow_request, self()})

                  receive do
                    :finish -> "done"
                  end
                end
              ]
            }
          )

        bindings = continuation(c.adapter)

        config =
          Map.merge(Map.take(bindings, [:durability, :policy, :expires_at, :lease_ms]), %{
            store: c.store,
            id: @id
          })

        branch =
          bindings
          |> Map.take([:definition, :policy, :model_ref, :model_codec])
          |> Map.merge(%{
            id: "step",
            agent: agent,
            output_ref: %{"id" => "output", "version" => "1"}
          })

        workflow =
          module.new(id: "erasure", version: "1", kind: unquote(workflow), steps: [branch])

        running =
          Task.async(fn -> module.run(workflow, "private input", continuation: config) end)

        assert_receive {:workflow_request, request}, 5_000

        assert {:ok, wrong} = Retention.erase(c.store, @id, [])
        assert wrong[:journal] == {:retained, :subject_kind_mismatch}
        assert {:ok, receipt} = Retention.erase(c.store, @id, kind: kind)
        assert receipt[:journal] == {:retained, :active_claim}
        assert receipt[:tombstone] == :closing

        send(request, :finish)
        assert {:ok, %{status: :succeeded, run_id: run_id}} = Task.await(running)
        assert {:ok, %{items: items}} = Retention.inventory(c.store, id: @id, kind: kind)
        assert {:run, run_id} in items
        assert Enum.count(items, &match?({:run, _}, &1)) >= 2

        assert {:ok, receipt} = Retention.erase(c.store, @id, kind: kind)
        assert receipt[:journal] == :deleted and receipt[:tombstone] == :sealed
        assert {:error, :not_found} = Store.load_record(c.store, :agent, @id)
        assert :ok = check_physical_erasure(c, unquote(backend))

        assert {:error,
                %ExAgent.RunError{reason: {:continuation_checkpoint_failed, :subject_erased}}} =
                 module.run(workflow, "late", continuation: config)

        refute_received {:workflow_request, _}
      end
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} pages retained IDs and returns provider deletion references", c do
      file = Part.User.file_reference(:anthropic, "file_keep", "text/plain", 7)
      result = "0123456789abcdef0123456789abcdef"
      ref = "[exagent-result #{result} 700 bytes]\nPreview"

      first = %Request{
        run_id: "run-a",
        parts: [
          %Part.User{content: [file]},
          %Part.JobNotice{job_id: "job_a", status: :succeeded, tool_name: "build"}
        ]
      }

      answer = %Response{
        parts: [%Part.ToolCall{tool_name: "build", tool_call_id: "call", args: %{}}]
      }

      feedback = %Request{
        run_id: "run-a",
        parts: [%Part.ToolReturn{tool_name: "build", tool_call_id: "call", content: ref}]
      }

      stored = %{
        "version" => 1,
        "provider" => "openai",
        "model" => "fixture",
        "endpoint" => nil,
        "message_metadata" => %{"store" => true, "response_id" => "resp_saved"},
        "reasoning_details" => []
      }

      last = %Response{parts: [%Part.Text{content: "private answer"}], continuation: stored}

      stateless = %{
        last
        | continuation: put_in(stored["message_metadata"], %{"response_id" => "resp_unsaved"})
      }

      snapshot = Snapshot.new(agent_id: @id, history: [first, answer, feedback, last, stateless])
      assert :ok = Store.save_agent_snapshot(c.store, snapshot)

      assert {:ok, %{items: head, cursor: cursor}} =
               Retention.inventory(c.store, id: @id, limit: 2)

      assert is_binary(cursor) and length(head) == 2

      assert {:ok, %{items: tail, cursor: nil}} =
               Retention.inventory(c.store, id: @id, after: cursor)

      assert {:error, :invalid_scan} = Retention.inventory(c.store, id: "other", after: cursor)

      file_copy = %{kind: :file, provider: "anthropic", id: "file_keep"}
      saved_copy = %{kind: :response, provider: "openai", id: "resp_saved"}

      assert MapSet.new(head ++ tail) ==
               MapSet.new([
                 {:run, "run-a"},
                 {:job, "job_a"},
                 {:result, %{run_id: "run-a", id: result}},
                 {:provider_copy, file_copy},
                 {:provider_copy, saved_copy}
               ])

      assert {:ok, receipt} = Retention.erase(c.store, @id, provider_copies: [file_copy])

      assert receipt[:provider_copies] == [
               {{:retained, :provider_copy}, file_copy},
               {{:retained, :provider_copy}, saved_copy}
             ]

      assert {:error, :invalid_scan} = Retention.inventory(c.store, id: @id, after: cursor)
      assert {:ok, %{items: [], cursor: nil}} = Retention.inventory(c.store, id: @id)
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} starts a tombstone TTL after cleanup and does not shorten it", c do
      snapshot = Snapshot.new(agent_id: @id, history: [])
      unavailable = [{{String, nil}, "unsupported"}]
      assert :ok = Store.save_agent_snapshot(c.store, snapshot)
      assert {:ok, %{fence: first_fence}} = Subject.access(c.store, @id, :fence)

      assert {:ok, receipt} =
               Retention.erase(c.store, @id, tombstone_ttl: 1, memory: unavailable)

      assert receipt[:memory] == [:unsupported]
      Process.sleep(10)
      assert {:error, :subject_erased} = Store.save_agent_snapshot(c.store, snapshot)

      assert {:ok, receipt} = Retention.erase(c.store, @id, tombstone_ttl: 500)
      assert receipt[:tombstone] == :sealed
      assert {:ok, _} = Retention.erase(c.store, @id, tombstone_ttl: 1)
      Process.sleep(10)
      assert {:error, :subject_erased} = Store.save_agent_snapshot(c.store, snapshot)
      assert_eventually_open(c.store, snapshot, 100)

      assert {:ok, %{phase: :closing, fence: current_fence}} =
               Subject.access(c.store, @id, :fence)

      refute first_fence == current_fence

      assert {:error, :missing_fence} =
               Subject.access(c.store, @id, {:erase, first_fence, false})

      assert {:ok, ^snapshot} = Store.load_agent_snapshot(c.store, @id)
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} drains the live C7 owner and erases the journal and indexed turn receipts",
         c do
      caller = self()

      model = %Test{
        script: [
          fn _, _ ->
            send(caller, {:live_model, self()})

            receive do
              :finish -> String.duplicate("private answer ", 300)
            end
          end
        ]
      }

      agent = ExAgent.new(model: model)

      start_supervised!(
        {Conversations,
         name: @manager,
         server: fn _ ->
           [agent: agent, store: c.adapter, continuation: continuation(c.adapter)]
         end}
      )

      key = {@namespace, @id}
      assert {:ok, owner} = Conversations.ensure(@manager, key)
      owner_ref = Process.monitor(owner)
      assert {:ok, other} = Conversations.ensure(@manager, {"tenant-b", @id})
      running = Task.async(fn -> Server.chat(owner, "private prompt") end)
      assert_receive {:live_model, model_worker}, 2_000

      assert {:ok, _} =
               Server.send_message(owner, "private queue",
                 idempotency_key: Server.new_admission_key()
               )

      assert {:ok, %{items: [_ | _]}} = Server.events_since(owner, nil)

      assert {:ok, receipt} = Retention.erase(c.store, @id, timeout: 100)
      assert %{tombstone: :closing, journal: {:retained, :drain_unconfirmed}} = Map.new(receipt)

      assert {:ok, %{status: :executing}} = Continuation.get(c.store, @id)
      assert {:error, reason} = Server.send_message(owner, "late")
      assert reason in [:subject_erased, :unavailable]

      send(model_worker, :finish)
      assert {:ok, %{status: :succeeded}} = Task.await(running)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, {:shutdown, :drained}}, 2_000

      assert {:ok, receipt} = Retention.erase(c.store, @id, [])

      assert %{
               snapshot: :deleted,
               journal: :deleted,
               admission_receipts: :deleted,
               event_buffer: :deleted,
               tombstone: :sealed
             } = Map.new(receipt)

      refute Process.alive?(owner)
      assert Process.alive?(other)
      assert {:ok, ^other} = Conversations.ensure(@manager, {"tenant-b", @id})
      assert {:error, {:restore_failed, :subject_erased}} = Conversations.ensure(@manager, key)
      assert {:error, :not_found} = Store.load_record(c.store, :agent, @id)
      assert :ok = check_physical_erasure(c, unquote(backend))
      refute_receive {:live_model, _}
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} preserves uncertain C7 evidence while blocking work and allows reconciliation",
         c do
      assert {:ok, %{record: ready}} =
               Store.transition(c.store, :agent, @id, :absent, Fixture.create())

      assert {:ok, now} = Store.recovery_clock(c.store)

      assert {:ok, %{record: claimed}} =
               Store.transition(
                 c.store,
                 :agent,
                 @id,
                 ready["revision"],
                 Fixture.claim(now + 60_000)
               )

      assert {:ok, receipt} = Retention.erase(c.store, @id, [])
      assert %{journal: {:retained, :active_claim}, tombstone: :closing} = Map.new(receipt)

      assert {:ok, %{record: pending}} =
               Store.transition(
                 c.store,
                 :agent,
                 @id,
                 claimed["revision"],
                 Fixture.begin_effect(claimed)
               )

      assert {:ok, %{record: uncertain}} =
               Store.transition(
                 c.store,
                 :agent,
                 @id,
                 pending["revision"],
                 Fixture.command("cancel")
               )

      unavailable_store = {{String, :unused}, "unavailable"}

      assert {:ok, receipt} = Retention.erase(c.store, @id, memory: [unavailable_store])

      assert %{
               snapshot: {:retained, :uncertain_effects},
               journal: {:retained, :uncertain_effects},
               memory: [:unsupported],
               tombstone: :sealed
             } = Map.new(receipt)

      assert {:ok, ^uncertain} = Store.load_record(c.store, :agent, @id)

      assert {:error, :subject_erased} =
               Store.transition(
                 c.store,
                 :agent,
                 @id,
                 uncertain["revision"],
                 Fixture.claim(now + 60_000)
               )

      reconciliation = %{
        "effect_id" => "effect-1",
        "outcome" => %{"status" => "succeeded", "data" => %{"receipt" => "confirmed"}},
        "snapshot" => uncertain["snapshot"],
        "progress" => uncertain["execution"]["progress"]
      }

      assert {:ok, _} =
               Store.transition(
                 c.store,
                 :agent,
                 @id,
                 uncertain["revision"],
                 Fixture.command("reconcile", reconciliation)
               )

      assert {:ok, receipt} = Retention.erase(c.store, @id, [])
      assert %{journal: :deleted, tombstone: :sealed} = Map.new(receipt)
      assert {:error, :not_found} = Continuation.get(c.store, @id)

      assert {:error, :subject_erased} =
               Store.transition(c.store, :agent, @id, :absent, Fixture.create())

      assert :ok = check_physical_erasure(c, unquote(backend))
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} preserves a pending external task and its artifacts under the sealed fence",
         c do
      owner = self()

      tool =
        Tool.new(
          name: "render",
          call: fn _, _ ->
            send(owner, :started_remote)
            {:defer, @reference}
          end
        )

      agent = agent_for(tool)
      config = Map.merge(continuation(c.adapter), %{store: c.store, id: @id})

      assert {:ok, %{status: :paused, run_id: run_id}} =
               ExAgent.run(agent, "render", continuation: config)

      assert_received :started_remote

      assert {:ok, [%{kind: :external, meta: @reference} = deferred]} =
               Continuation.pending(c.store, @id)

      results = start_supervised!(ResultStore.ETS)
      assert :ok = ResultStore.ETS.put(results, run_id, "ref", "private")
      options = [result_store: [{{ResultStore.ETS, results}, run_id}], tombstone_ttl: 1]

      retained = {:retained, :open_external_deferral}

      assert {:ok, receipt} = Retention.erase(c.store, @id, options)

      assert %{
               journal: ^retained,
               snapshot: ^retained,
               admission_receipts: ^retained,
               result_store: [^retained],
               tombstone: :sealed
             } = Map.new(receipt)

      assert {:ok, [still_pending]} = Continuation.pending(c.store, @id)
      assert %{still_pending | operation_id: deferred.operation_id} == deferred
      assert {:ok, "private"} = ResultStore.ETS.fetch(results, run_id, "ref")
      Process.sleep(10)

      assert {:error, :subject_erased} =
               Store.transition(c.store, :agent, @id, :absent, Fixture.create())

      assert {:error, %{reason: :continuation_pending}} =
               ExAgent.run(agent, "late", continuation: config)

      assert {:ok, %{status: :approved, continuation: ref}} =
               Continuation.supply_result(c.store, deferred, {:succeeded, "remote result"},
                 actor: :host,
                 authorize: fn :host, :supply_result, _ -> {:ok, "host"} end,
                 tool: tool
               )

      assert {:error, %{reason: reason}} = ExAgent.resume(agent, ref, continuation: config)
      assert reason in [:subject_erased, {:continuation_checkpoint_failed, :subject_erased}]

      assert {:ok, receipt} = Retention.erase(c.store, @id, options)
      assert %{journal: :deleted, result_store: [:deleted], tombstone: :sealed} = Map.new(receipt)

      assert {:error, :not_found} = Continuation.get(c.store, @id)
      assert {:error, :expired} = ResultStore.ETS.fetch(results, run_id, "ref")
      assert :ok = check_physical_erasure(c, unquote(backend))
      refute_received :started_remote
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} erases a settled tool failure without waiting for its lease", c do
      tool = Tool.new(name: "render", call: fn _, _ -> {:error, :boom} end)
      config = Map.merge(continuation(c.adapter), %{store: c.store, id: @id})

      assert {:error, %{reason: {:tool_execution_failed, "render", :boom}}} =
               ExAgent.run(agent_for(tool), "render", continuation: config)

      assert {:ok, %{status: :failed, effects: effects}} = Continuation.get(c.store, @id)
      assert Enum.any?(effects, &match?(%{kind: :tool, state: :confirmed, status: :failed}, &1))
      assert {:ok, %{open: 0, closed: 1}} = Continuation.census(c.store, include_closed: true)
      assert {:ok, receipt} = Retention.erase(c.store, @id, [])
      assert %{journal: :deleted, tombstone: :sealed} = Map.new(receipt)
    end
  end

  property "the receipt has one row per store in stable order across option order and retries",
           c do
    check all(
            kinds <- list_of(member_of([:jobs, :memory, :result_store, :eval]), max_length: 10),
            copies <- list_of(integer(1..6), max_length: 8),
            max_runs: 35
          ) do
      id = "receipt-#{System.unique_integer([:positive])}"
      descriptors = Enum.map(Enum.uniq(kinds), &{&1, [{{String, nil}, "unsupported"}]})
      files = Enum.map(copies, &%{kind: :file, provider: "anthropic", id: "file-#{&1}"})
      opts = [provider_copies: files] ++ descriptors

      assert {:ok, receipt} = Retention.erase(c.store, id, opts)
      assert {:ok, ^receipt} = Retention.erase(c.store, id, Enum.reverse(opts))
      assert Keyword.keys(receipt) == @receipt_stores
      assert Enum.uniq(Keyword.keys(receipt)) == Keyword.keys(receipt)
      assert length(receipt[:provider_copies]) == length(Enum.uniq(copies))
    end
  end

  test "erases a deferral that only waits for host input", c do
    tool = Tool.new(name: "render", call: fn _, _ -> {:defer, %{}, kind: :input} end)
    config = Map.merge(continuation(c.adapter), %{store: c.store, id: @id})
    assert {:ok, %{status: :paused}} = ExAgent.run(agent_for(tool), "label", continuation: config)
    assert {:ok, [%{kind: :input}]} = Continuation.pending(c.store, @id)
    assert {:ok, receipt} = Retention.erase(c.store, @id, [])
    assert %{journal: :deleted, tombstone: :sealed} = Map.new(receipt)
    assert {:error, :not_found} = Continuation.get(c.store, @id)
  end

  test "removes a standalone snapshot, volatile job, memory and results within their exact scopes",
       %{store: store, adapter: adapter} do
    other = Store.scoped(adapter, "tenant-b")
    snapshot = Snapshot.new(agent_id: @id, history: [])
    assert :ok = Store.save_agent_snapshot(store, snapshot)
    assert :ok = Store.save_agent_snapshot(other, snapshot)
    results = start_supervised!(ResultStore.ETS)
    jobs = start_supervised!(Jobs)
    assert {:ok, %{id: job}} = Jobs.start(jobs, "label", fn -> "private job result" end)
    assert {:ok, %{status: :succeeded}} = Jobs.wait(jobs, job, 2_000)

    assert {:ok, memory_ver} =
             Memory.ETS.store(Memory.ETS, "private-scope", 0, %{"note" => "private"})

    assert :ok = ResultStore.ETS.put(results, "subject-run", "ref", "private")
    assert :ok = ResultStore.ETS.put(results, "other-run", "ref", "other")

    options = [
      memory: [{:ets, "private-scope"}, {{String, nil}, "unsupported"}],
      result_store: [{{ResultStore.ETS, results}, "subject-run"}],
      jobs: [{{:volatile, jobs}, job}]
    ]

    assert {:ok, receipt} = Retention.erase(store, @id, options)

    assert %{
             snapshot: :deleted,
             memory: [:deleted, :unsupported],
             result_store: [:deleted],
             jobs: [:deleted],
             tombstone: :sealed
           } = Map.new(receipt)

    assert {:error, :not_found} = Store.load_agent_snapshot(store, @id)
    assert {:ok, ^snapshot} = Store.load_agent_snapshot(other, @id)
    assert {:error, :subject_erased} = Store.save_agent_snapshot(store, snapshot)
    assert {:ok, 0, %{}} = Memory.ETS.load(Memory.ETS, "private-scope")

    assert {:error, :conflict} =
             Memory.ETS.store(Memory.ETS, "private-scope", memory_ver, %{"note" => "late"})

    assert {:error, :expired} = ResultStore.ETS.fetch(results, "subject-run", "ref")
    assert {:ok, "other"} = ResultStore.ETS.fetch(results, "other-run", "ref")
    assert {:error, :not_found} = Jobs.status(jobs, job)

    assert {:ok, receipt} = Retention.erase(store, @id, options)
    assert %{journal: :deleted, memory: [:deleted, :unsupported]} = Map.new(receipt)
  end

  @tag :postgres
  @tag backend: :segmented
  test "deletes a fragmented standalone snapshot with PostgreSQL memory and results", c do
    history = [%Request{parts: [%Part.User{content: String.duplicate("private ", 800)}]}]
    snapshot = Snapshot.new(agent_id: @id, history: history)
    assert :ok = Store.save_agent_snapshot(c.store, snapshot)
    assert {:ok, encoded} = ExAgent.RuntimeIdentity.key(@namespace, :agent, @id)

    assert [[n]] =
             TestRepo.query!("SELECT count(*) FROM #{c.table} WHERE segment_parent = $1", [
               "agent:" <> encoded
             ]).rows

    assert n > 0

    assert :ok = Memory.Postgres.migrate(TestRepo)
    for sql <- ResultStore.Postgres.migration_sql(:up, version: 1), do: TestRepo.query!(sql)
    scope = c.table
    results = ResultStore.Postgres.new(TestRepo, scope: scope)
    assert {:ok, _} = Memory.Postgres.store(TestRepo, scope, 0, %{"note" => "private"})
    assert :ok = ResultStore.Postgres.put(results, scope, "ref", "private")

    assert {:ok, receipt} =
             Retention.erase(c.store, @id,
               memory: [{{Memory.Postgres, TestRepo}, scope}],
               result_store: [{{ResultStore.Postgres, results}, scope}]
             )

    assert %{snapshot: :deleted, memory: [:deleted], result_store: [:deleted]} = Map.new(receipt)

    assert {:ok, 0, %{}} = Memory.Postgres.load(TestRepo, scope)
    assert {:error, :expired} = ResultStore.Postgres.fetch(results, scope, "ref")
    assert :ok = check_physical_erasure(c, :segmented)
  end

  @tag :postgres
  @tag backend: :inline
  test "an SQL snapshot taken before erasure cannot recreate an absent conversation", c do
    parent = self()

    writer =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          TestRepo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
          TestRepo.query!("SELECT key FROM #{c.table} LIMIT 1")
          send(parent, {:old_snapshot, self()})

          receive do
            :write ->
              snapshot = Snapshot.new(agent_id: @id, history: [])
              Store.save_agent_snapshot(c.store, snapshot)
          end
        end)
      end)

    assert_receive {:old_snapshot, writer_pid}, 2_000
    assert {:ok, receipt} = Retention.erase(c.store, @id, [])
    assert %{snapshot: :deleted, tombstone: :sealed} = Map.new(receipt)
    send(writer_pid, :write)
    assert {:error, _} = Task.await(writer)
    assert {:error, :not_found} = Store.load_agent_snapshot(c.store, @id)
  end

  defp check_physical_erasure(%{table: nil}, :ets) do
    assert {:ok, key} = ExAgent.RuntimeIdentity.key(@namespace, :agent, @id)
    refute :ets.member(@table, {:admission, key})
    assert [] = :ets.match_object(@table, {{:admission_receipt, key, :_}, :_, :_})
    assert [] = :ets.match_object(@table, {{:admission_expiry, key, :_, :_}})
    :ok
  end

  defp check_physical_erasure(c, backend) do
    assert {:ok, key} = ExAgent.RuntimeIdentity.key(@namespace, :agent, @id)
    root = "agent:" <> key
    receipt = "admission:" <> key
    fragments = if backend == :segmented, do: " OR segment_parent = $1", else: ""

    sql =
      "SELECT key FROM #{c.table} WHERE key IN ($1, $2, $3) OR admission_scope = $2#{fragments}"

    assert [] = TestRepo.query!(sql, [root, receipt, Store.Postgres.Leases.key(root)]).rows
    :ok
  end

  defp assert_eventually_open(store, snapshot, attempts) when attempts > 0 do
    case Store.save_agent_snapshot(store, snapshot) do
      :ok ->
        :ok

      {:error, :subject_erased} ->
        Process.sleep(25)
        assert_eventually_open(store, snapshot, attempts - 1)
    end
  end

  defp assert_eventually_open(_, _, 0), do: flunk("completed tombstone did not expire")

  defp agent_for(tool) do
    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: "call", args: %{}}
    ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])
  end

  defp continuation(adapter) do
    %{
      durability: Store.capabilities(adapter).durability,
      definition: %{"id" => "fixture", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      },
      expires_at: nil,
      lease_ms: 60_000
    }
  end
end
