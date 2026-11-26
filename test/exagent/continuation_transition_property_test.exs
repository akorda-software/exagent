defmodule ExAgent.ContinuationTransitionPropertyTest do
  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :capture_log

  alias ExAgent.{Continuation, Store, TestRepo, Tool}
  alias ExAgent.Continuation.{Lease, Record, Retry}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  @epoch ~w(owner_id attempt_id fence)
  @lease 60_000

  defmodule ClockedRepo do
    # Use the real SQL clock and transactions. Advance the test's time past
    # the confirmed lease without depending on timeouts or scheduler load.
    def query(sql, params, opts \\ []) do
      clock = :ets.lookup_element(__MODULE__, :clock, 2)
      offset = :atomics.get(clock, 1)
      clock_sql = "(pg_catalog.clock_timestamp() + interval '#{offset} milliseconds')"
      TestRepo.query(String.replace(sql, "clock_timestamp()", clock_sql), params, opts)
    end

    defdelegate transaction(fun, opts), to: TestRepo
    defdelegate rollback(reason), to: TestRepo
  end

  setup %{backend: backend} do
    clock = :atomics.new(1, signed: true)
    adapter = adapter(backend, clock)
    %{store: Store.scoped(adapter, "transition-property"), clock: clock}
  end

  for {backend, reducer_runs, runtime_runs} <- [
        {:ets, 60, 9},
        {:inline, 9, 3},
        {:segmented, 9, 3}
      ] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    property "#{backend}: command schedules preserve the epoch, outcomes and revision", context do
      check all(
              disposition <- member_of([:confirm, :lose_lease, :cancel_in_flight]),
              terminal <- member_of(["finish", "cancel"]),
              renewals <- list_of(integer(1..3), max_length: 4),
              stale_fields <- shuffle(@epoch),
              value <- integer(0..1_000),
              max_runs: unquote(reducer_runs)
            ) do
        verify_schedule(context, disposition, terminal, renewals, stale_fields, value)
      end
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    property "#{backend}: recovered effects and v1 references survive all three frames",
             context do
      check all(
              input_tokens <- one_of([constant(nil), integer(0..12)]),
              clocks <- list_of(integer(0..2), length: 3),
              max_runs: unquote(runtime_runs)
            ) do
        for {runtime, ticks} <- Enum.zip([ExAgent, Composition, Flow], clocks),
            effect <- [:read, :write] do
          verify_runtime(context, runtime, effect, input_tokens, ticks)
        end
      end
    end
  end

  @tag backend: :ets
  test "a pause reference reports the pending decision in each frame", context do
    tool =
      Tool.new(
        name: "effect",
        requires_approval: true,
        call: fn _, _ -> raise "unexpected dispatch" end
      )

    for runtime <- [ExAgent, Composition, Flow] do
      context = Map.put(context, :id, unique_id())
      {definition, opts} = runtime_definition(context, runtime, tool, :unknown)

      assert {:ok, %{status: :paused, continuation: %{version: 1} = reference}} =
               runtime.run(definition, "start", opts)

      assert %{status: :pending, continuation: nil} = pending = details(context)
      assert reference.revision == pending.revision

      assert {:error, %{reason: {:continuation_not_ready, :pending}}} =
               runtime.resume(definition, reference, opts)

      assert details(context) === pending
    end
  end

  defp verify_schedule(context, disposition, terminal, renewals, stale_fields, value) do
    context = Map.put(context, :id, unique_id())
    create = Fixture.create(context.id)
    ready = transition(context, nil, create, "ready")
    old = claim(context, ready)

    claimed =
      renewals
      |> Enum.with_index(1)
      |> Enum.reduce(old, fn {seconds, index}, record ->
        renew(context, record, @lease + index * 10_000 + seconds * 1_000)
      end)

    transition(context, claimed, Fixture.command("recover"), {:error, :invalid_transition})
    advance(context)
    transition(context, claimed, effect_command(claimed), {:error, :lease_expired})

    ready = transition(context, claimed, Fixture.command("recover"), "ready")
    current = claim(context, ready)

    # Use the new revision and corrupt each part of the old ownership epoch
    # independently. Rejection must come from the epoch, not the revision CAS.
    for field <- stale_fields do
      stale = put_in(effect_command(current), ["payload", field], old["execution"][field])
      transition(context, current, stale, {:error, :stale_owner})
    end

    renewal = Lease.command(current, @lease * 2)

    stale_renewal =
      update_in(renewal["payload"], &Map.merge(&1, Map.take(old["execution"], @epoch)))

    transition(context, current, stale_renewal, {:error, :stale_owner})
    running = transition(context, current, effect_command(current), "claimed")
    transition(context, running, effect_command(running), {:error, :invalid_effect})
    transition(context, running, finish(running), {:error, :execution_uncertain})
    reconcile_or_close(context, disposition, terminal, running, value)
  end

  defp reconcile_or_close(context, :confirm, terminal, running, value) do
    outcome = put_in(Fixture.outcome(running), ["payload", "outcome", "data", "receipt"], value)
    confirmed = transition(context, running, outcome, "claimed")
    conflicting = put_in(outcome, ["payload", "outcome", "data", "receipt"], value + 1)

    assert {:error, :operation_conflict} =
             Store.transition(context.store, :agent, context.id, running["revision"], conflicting)

    conflicting = Map.put(conflicting, "operation_id", unique_id())
    transition(context, confirmed, conflicting, {:error, :invalid_effect})
    close(context, terminal, confirmed)
  end

  defp reconcile_or_close(context, :lose_lease, terminal, running, value) do
    advance(context)
    transition(context, running, Fixture.outcome(running), {:error, :lease_expired})

    uncertain =
      transition(context, running, Fixture.command("recover", %{}, "recover-loss"), "uncertain")

    ready = reconcile(context, uncertain, value, "ready")
    claimed = claim(context, ready)
    transition(context, claimed, effect_command(claimed), {:error, :invalid_effect})
    close(context, terminal, claimed)
  end

  defp reconcile_or_close(context, :cancel_in_flight, _terminal, running, value) do
    uncertain = transition(context, running, Fixture.command("cancel"), "uncertain")
    transition(context, uncertain, Fixture.outcome(running), {:error, :stale_owner})
    cancelled = reconcile(context, uncertain, value, "cancelled")
    transition(context, cancelled, claim_command(), {:error, :invalid_transition})
  end

  defp close(context, terminal, record) do
    {command, state} =
      case terminal do
        "finish" -> {finish(record), "completed"}
        "cancel" -> {Fixture.command("cancel"), "cancelled"}
      end

    closed = transition(context, record, command, state)
    transition(context, closed, claim_command(), {:error, :invalid_transition})
    transition(context, closed, finish(record), {:error, :stale_owner})

    transition(
      context,
      closed,
      Fixture.command("cancel", %{}, "cancel-again"),
      {:error, :invalid_transition}
    )
  end

  defp reconcile(context, record, value, state) do
    payload =
      record
      |> Fixture.outcome()
      |> get_in(["payload"])
      |> Map.drop(@epoch)
      |> put_in(["outcome", "data", "receipt"], value)

    transition(context, record, Fixture.command("reconcile", payload), state)
  end

  defp renew(context, record, duration) do
    command = Lease.command(record, duration)

    assert {:ok, %{lease_until: until_ms}} =
             Store.transition(context.store, :agent, context.id, record["revision"], command)

    assert until_ms > record["execution"]["lease_until"]

    renewed = load(context)
    assert renewed === put_in(record, ["execution", "lease_until"], until_ms)
    renewed
  end

  defp claim(context, record), do: transition(context, record, claim_command(), "claimed")

  defp claim_command do
    attempt = unique_id()

    Fixture.command(
      "claim",
      %{"owner_id" => attempt, "attempt_id" => attempt, "lease_ms" => @lease},
      attempt
    )
  end

  defp effect_command(record) do
    command = Fixture.begin_effect(record)
    put_in(command, ["operation_id"], unique_id())
  end

  defp finish(record) do
    payload = %{"snapshot" => record["snapshot"], "progress" => record["execution"]["progress"]}
    Fixture.command("finish", Fixture.worker(record, payload), unique_id())
  end

  defp transition(context, previous, command, expected) do
    revision = if previous, do: previous["revision"], else: :absent
    result = Store.transition(context.store, :agent, context.id, revision, command)

    case expected do
      {:error, _} ->
        assert result == expected
        assert load(context) === previous

      state ->
        assert {:ok, %{record: record, receipt: receipt, replayed: false}} = result
        assert record["revision"] == if(previous, do: revision + 1, else: 1)
        assert receipt["revision"] == record["revision"]
        assert record["execution"]["state"] == state
        assert record["execution"]["fence"] >= (get_in(previous, ["execution", "fence"]) || 0)
        assert load(context) === record

        assert {:ok, %{record: ^record, receipt: ^receipt, replayed: true}} =
                 Store.transition(context.store, :agent, context.id, revision, command)

        for {id, %{"outcome" => %{"status" => status} = outcome}} <-
              previous["execution"]["effects"] || %{},
            status != "unknown" do
          assert record["execution"]["effects"][id]["outcome"] === outcome
        end

        record
    end
  end

  defp verify_runtime(context, runtime, effect, input_tokens, ticks) do
    context = Map.put(context, :id, unique_id())
    calls = :atomics.new(1, signed: false)
    owner = self()

    lookup? = effect == :write and (runtime != ExAgent or rem(ticks, 2) == 0)

    tool =
      Tool.new(
        name: "effect",
        effect: effect,
        reconcile: if(lookup?, do: fn _key -> :not_executed end),
        call: fn ctx, _ ->
          if :atomics.add_get(calls, 1, 1) == 1 do
            send(owner, {:intent, self(), ctx.call_ref})
            Process.sleep(:infinity)
          end

          "confirmed read"
        end
      )

    usage =
      if is_nil(input_tokens),
        do: :unknown,
        else: %Usage{input_tokens: input_tokens, output_tokens: nil}

    {definition, opts} = runtime_definition(context, runtime, tool, usage)
    lose_owner(runtime, definition, opts)
    assert %{status: :executing, continuation: nil} = before_recovery = details(context)

    advance(context, ticks)

    assert {:ok, %{status: :uncertain, continuation: nil, revision: revision}} =
             Continuation.recover(context.store, context.id, admin(before_recovery, "recover"))

    assert %{revision: ^revision, effects: effects} = uncertain = details(context)
    assert revision == before_recovery.revision + 1

    assert [%{effect_id: id, state: :uncertain, effect: ^effect}] =
             Enum.filter(effects, &(&1.tool_name == "effect"))

    original = uncertain.record["execution"]["effects"][id]
    assert original["outcome"] == nil
    assert {:ok, binding} = Retry.binding(uncertain.record, id)
    reference = settle(context, uncertain, binding, runtime, effect, tool)
    assert :atomics.get(calls, 1) == 1

    assert %{status: :ready, continuation: ^reference, revision: revision} = details(context)
    assert revision == uncertain.revision + 1
    assert Record.runtime_reference?(reference)

    assert %{version: 1, id: id, record_id: record_id, revision: ^revision, run_id: run_id} =
             reference

    assert {id, record_id, run_id} == {context.id, uncertain.record_id, uncertain.run_id}

    stale = %{reference | revision: uncertain.revision}
    assert {:error, %{reason: :continuation_conflict}} = runtime.resume(definition, stale, opts)
    assert {:ok, %{status: :succeeded} = result} = runtime.resume(definition, reference, opts)
    assert :atomics.get(calls, 1) == if(effect == :read, do: 2, else: 1)
    assert_usage(result, input_tokens)

    assert {:error, %{reason: :continuation_conflict}} =
             runtime.resume(definition, reference, opts)

    completed = details(context)
    assert completed.status == :completed
    assert completed.revision > revision

    if effect == :read do
      assert completed.record["execution"]["effects"][binding.effect_id] === original

      assert Enum.count(completed.effects, &(&1.tool_name == "effect" and &1.state == :confirmed)) ==
               1
    else
      assert [%{effect_id: effect_id, state: :confirmed}] =
               Enum.filter(completed.effects, &(&1.tool_name == "effect"))

      assert effect_id == binding.effect_id
    end

    assert_terminal_reference(runtime, definition, opts, completed.continuation, result)
  end

  defp settle(context, uncertain, binding, _runtime, :read, _tool) do
    assert uncertain.retryable_effects == [binding]
    opts = admin(uncertain, "read-retry")

    assert {:ok, %{status: :ready, continuation: reference, replayed: false}} =
             Continuation.retry_effect(context.store, context.id, binding, opts)

    assert {:ok, %{status: :ready, continuation: ^reference, replayed: true}} =
             Continuation.retry_effect(context.store, context.id, binding, opts)

    reference
  end

  defp settle(context, uncertain, binding, ExAgent, :write, %Tool{reconcile: nil}) do
    assert uncertain.retryable_effects == [binding]

    assert {:error, :invalid_effect_retry} =
             Continuation.retry_effect(
               context.store,
               context.id,
               binding,
               admin(uncertain, "refused-write")
             )

    assert details(context) === uncertain
    outcome = %{"status" => "not_executed", "data" => "confirmed by the host"}
    opts = admin(uncertain, "manual-reconcile")

    assert {:ok, %{status: :ready, continuation: reference, replayed: false}} =
             Continuation.reconcile(context.store, context.id, binding.effect_id, outcome, opts)

    assert {:ok, %{status: :ready, continuation: ^reference, replayed: true}} =
             Continuation.reconcile(context.store, context.id, binding.effect_id, outcome, opts)

    reference
  end

  defp settle(context, uncertain, binding, runtime, :write, tool) do
    assert uncertain.retryable_effects == []
    code = if runtime == ExAgent, do: :invalid_effect_retry, else: :unsupported_operation

    for opts <- [[], [accept_duplicate_risk: true]] do
      assert {:error, ^code} =
               Continuation.retry_effect(
                 context.store,
                 context.id,
                 binding,
                 admin(uncertain, "refused-write") ++ opts
               )
    end

    assert details(context) === uncertain
    opts = admin(uncertain, "lookup") ++ [tool: tool]

    assert {:ok, %{status: :ready, continuation: reference, replayed: false}} =
             Continuation.reconcile_tool(context.store, context.id, binding.effect_id, opts)

    assert {:ok, %{status: :ready, continuation: ^reference, replayed: true}} =
             Continuation.reconcile_tool(context.store, context.id, binding.effect_id, opts)

    reference
  end

  defp assert_terminal_reference(ExAgent, _definition, _opts, reference, _result),
    do: assert(is_nil(reference))

  defp assert_terminal_reference(runtime, definition, opts, reference, result) do
    assert %{version: 1, run_id: run_id} = reference
    assert {:ok, %{run_id: ^run_id, output: output}} = runtime.resume(definition, reference, opts)
    assert output === result.output
  end

  defp assert_usage(result, nil) do
    assert result.usage_status == :unknown
    assert is_nil(result.usage) or Usage.known_measurements(result.usage) == %{}
    assert is_nil(result.usage) or is_nil(result.usage.input_tokens)
    assert is_nil(result.usage) or is_nil(result.usage.output_tokens)
    assert is_nil(result.cost_cents)
  end

  defp assert_usage(result, input_tokens) do
    assert result.usage_status == :partial
    assert result.usage.input_tokens == 2 * input_tokens
    assert is_nil(result.usage.output_tokens)
    assert is_nil(result.cost_cents)
  end

  defp lose_owner(runtime, definition, opts) do
    owner = self()

    notify_writer = fn pid ->
      send(owner, {:writer, pid})
      :ok
    end

    opts = Keyword.update!(opts, :continuation, &Map.put(&1, :on_writer, notify_writer))

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          if runtime == ExAgent,
            do: ExAgent.run_internal(definition, "start", opts),
            else: runtime.run(definition, "start", opts)

        send(owner, {:unexpected_completion, result})
      end)

    try do
      assert_receive {:writer, writer}, 5_000
      assert_receive {:intent, worker, call_ref}, 5_000
      assert is_binary(call_ref)
      writer_ref = Process.monitor(writer)
      worker_ref = Process.monitor(worker)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000
      assert_receive {:DOWN, ^writer_ref, :process, ^writer, _}, 5_000
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 5_000
      refute_received {:unexpected_completion, _}
    after
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end
  end

  defp runtime_definition(context, runtime, tool, usage) do
    script = [
      {:tool_calls, [%ToolCall{tool_name: "effect", tool_call_id: "call", args: %{}}]},
      "done"
    ]

    agent = ExAgent.new(model: %TestModel{script: script, usage: usage}, tools: [tool])
    policy = %{"id" => "policy", "version" => "1"}

    leaf = %{
      definition: policy,
      policy: policy,
      model_ref: policy,
      model_codec: %{
        dump: fn model -> {:ok, model.index} end,
        load: fn model, index -> {:ok, %{model | index: index}} end
      }
    }

    config = %{
      id: context.id,
      store: context.store,
      durability: Store.capabilities(context.store).durability,
      policy: policy,
      expires_at: nil,
      lease_ms: @lease
    }

    if runtime == ExAgent do
      {agent, [continuation: Map.merge(config, leaf)]}
    else
      step = Map.merge(leaf, %{id: "leaf", agent: agent, output_ref: policy})
      kind = if runtime == Composition, do: :sequence, else: :parallel

      {runtime.new(kind: kind, id: "workflow", version: "1", steps: [step]),
       [continuation: config]}
    end
  end

  defp adapter(:ets, clock) do
    owner = start_supervised!({Store.ETS, name: __MODULE__})

    :sys.replace_state(owner, fn {table, headers, _} ->
      {table, headers, fn -> System.system_time(:millisecond) + :atomics.get(clock, 1) end}
    end)

    {Store.ETS, __MODULE__}
  end

  defp adapter(backend, clock) when backend in [:inline, :segmented] do
    table = unique_id()
    :ets.new(ClockedRepo, [:named_table, :protected])
    :ets.insert(ClockedRepo, {:clock, clock})
    :ok = Store.Postgres.migrate(TestRepo, table)

    if backend == :segmented do
      for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
          do: TestRepo.query!(sql)
    end

    on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)
    {Store.Postgres, {ClockedRepo, table: table, segments: backend == :segmented}}
  end

  defp advance(context, ticks \\ 0), do: :atomics.add(context.clock, 1, 3 * @lease + ticks)

  defp unique_id, do: "property_#{System.unique_integer([:positive, :monotonic])}"

  defp load(context) do
    assert {:ok, record} = Store.load_record(context.store, :agent, context.id)
    record
  end

  defp details(context) do
    assert {:ok, details} = Continuation.get(context.store, context.id, diagnostics: true)
    details
  end

  defp admin(info, operation_id) do
    [
      record_id: info.record_id,
      revision: info.revision,
      operation_id: operation_id,
      actor: "host",
      authorize: fn actor, _, _ -> {:ok, actor} end
    ]
  end
end
