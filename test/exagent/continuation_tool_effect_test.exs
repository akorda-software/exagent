defmodule ExAgent.ContinuationToolEffectTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Event, Permissions, PubSub, Server, Store, TestRepo, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test, as: TestModel

  setup %{backend: backend} do
    adapter = if backend == :ets, do: ets(), else: postgres(backend)
    store = Store.scoped(adapter, "effect-recovery")
    %{store: store}
  end

  @tag backend: :ets
  test "durable composition authorizes a bridged call under its real argument rule", %{
    store: store
  } do
    verify_argument_approval(store, Composition, :bridge)
  end

  for backend <- [:ets, :inline, :segmented], runtime <- [ExAgent, Composition, Flow] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(runtime)} on #{backend} retries only the uncertain read with the first key",
         %{store: store} do
      verify_read_retry(store, unquote(runtime))
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(runtime)} on #{backend} uses an authorized lookup and never calls the write again",
         %{store: store} do
      verify_write_lookup(store, unquote(runtime))
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(runtime)} on #{backend} restores the argument rule and confirms only its approved call",
         %{store: store} do
      verify_argument_approval(store, unquote(runtime))
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(runtime)} on #{backend} restores v3 comparators and confirms only its approved call",
         %{store: store} do
      verify_comparator_approval(store, unquote(runtime))
    end
  end

  @tag backend: :ets
  test "a default write remains uncertain and a previously recorded key stays unavailable", %{
    store: store
  } do
    {tool, _counter} = stopped_tool(:write)
    config = config(store, ExAgent)
    definition = definition(ExAgent, tool)
    {recovered, effect} = interrupt(ExAgent, definition, config, :write)

    assert effect.effect == :write
    assert [binding] = recovered.retryable_effects

    assert {:error, :invalid_effect_retry} =
             Continuation.retry_effect(store, config.id, binding, admin(recovered, "no-risk"))

    assert {:error, :no_reconciler} =
             Continuation.reconcile_tool(
               store,
               config.id,
               effect.effect_id,
               admin(recovered, "no-lookup") ++ [tool: tool]
             )

    path = ["execution", "effects", effect.effect_id, "intent", "payload"]
    key = {store.namespace, :agent, config.id}

    forged = update_in(recovered.record, path, &Map.put(&1, "effect", "read"))
    assert {:error, :invalid_record} = Record.validate(forged, key)

    historical = update_in(recovered.record, path, &Map.drop(&1, ~w(effect idempotency_key)))
    {:ok, physical} = Record.key(key)
    {:ok, bytes} = Record.encode(historical, key)
    :ets.insert(__MODULE__, {physical, bytes})

    assert %{status: :uncertain, effects: effects, retryable_effects: [binding]} = info(config)

    assert %{effect: :write, call_ref: ref, idempotency_key: nil} =
             Enum.find(effects, &(&1.effect_id == effect.effect_id))

    assert is_binary(ref)

    assert {:error, :invalid_effect_retry} =
             Continuation.retry_effect(
               store,
               config.id,
               binding,
               admin(recovered, "still-no-risk")
             )

    assert {:ok, %{continuation: reference}} =
             Continuation.retry_effect(
               store,
               config.id,
               binding,
               admin(recovered, "legacy-acceptance") ++
                 [idempotency_key: "legacy-host-key", accept_duplicate_risk: true]
             )

    assert {:ok, %{output: "done"}} = ExAgent.resume(definition, reference, continuation: config)
    assert_received {:inside_tool, _, 2, ^ref, "legacy-host-key"}
    refute_received {:inside_tool, _, _, _, _}
  end

  @tag backend: :ets
  test "a context-free read can retry a confirmed unknown return from the agent frame", %{
    store: store
  } do
    owner = self()
    counter = start_supervised!({Agent, fn -> 0 end})

    tool =
      Tool.new(
        name: "effect",
        effect: :read,
        takes_ctx: false,
        call: fn _ ->
          attempt = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
          send(owner, {:attempt, attempt})
          if attempt == 1, do: {:unknown, :lost}, else: "known"
        end
      )

    config = config(store, ExAgent)
    agent = definition(ExAgent, tool)
    assert {:error, _} = ExAgent.run(agent, "start", continuation: config)
    assert_receive {:attempt, 1}

    assert %{status: :uncertain, retryable_effects: [binding], effects: effects} =
             recovered = info(config)

    assert %{status: :unknown} = Enum.find(effects, &(&1.effect_id == binding.effect_id))

    assert {:ok, %{continuation: reference}} =
             Continuation.retry_effect(
               store,
               config.id,
               binding,
               admin(recovered, "retry-unknown")
             )

    assert {:ok, %{output: "done"}} = ExAgent.resume(agent, reference, continuation: config)
    assert_receive {:attempt, 2}
    assert_received {:observed, :succeeded, "known"}
  end

  @tag backend: :ets
  test "Server observes the settlement of a cancelled write", %{store: store} do
    {tool, counter} = stopped_tool(:write, fn _ -> :not_executed end)
    config = config(store, ExAgent)
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(config.id, store.namespace))

    server =
      start_supervised!(
        {Server,
         agent: definition(ExAgent, tool),
         agent_id: config.id,
         namespace: store.namespace,
         store: {Store.ETS, __MODULE__},
         pubsub: :local,
         continuation: Map.drop(config, [:id, :store])}
      )

    caller = Task.async(fn -> Server.chat(server, "start") end)
    assert_receive :kept, 5_000
    assert_receive {:inside_tool, _, 1, _, _}, 5_000
    %{run_id: run_id} = info(config)
    assert :ok = Server.abort_run(server, run_id)
    assert {:error, %{reason: :cancelled}} = Task.await(caller)

    assert_receive {:exagent_event,
                    %Event{type: :server_request_cancelled, payload: %{status: :uncertain}}}

    uncertain = info(config)
    effect = Enum.find(uncertain.effects, &(&1.tool_name == "effect"))

    assert {:ok, %{status: :cancelled, revision: revision, continuation: nil}} =
             Continuation.reconcile_tool(
               store,
               config.id,
               effect.effect_id,
               admin(uncertain, "settle") ++ [tool: tool]
             )

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run_id,
                      payload: %{status: :cancelled, persistence: %{revision: ^revision}}
                    }},
                   5_000

    assert {:ok, %{status: :idle}} = Server.health(server)
    assert Agent.get(counter, & &1) == 1
  end

  defp verify_read_retry(store, runtime) do
    {tool, counter} = stopped_tool(:read)
    config = config(store, runtime)
    definition = definition(runtime, tool)
    {recovered, effect} = interrupt(runtime, definition, config, :read)
    id = effect.effect_id
    key = effect.idempotency_key
    assert [binding] = recovered.retryable_effects

    assert {:error, :unauthorized} =
             Continuation.retry_effect(
               store,
               config.id,
               binding,
               Keyword.put(admin(recovered, "unauthorized"), :authorize, fn _, _, _ -> :deny end)
             )

    opts = admin(recovered, "read-retry")

    assert {:ok, %{status: :ready, continuation: reference}} =
             Continuation.retry_effect(store, config.id, binding, opts)

    assert {:ok, %{replayed: true, continuation: ^reference}} =
             Continuation.retry_effect(store, config.id, binding, opts)

    assert Agent.get(counter, & &1) == 1
    original = recovered.record["execution"]["effects"][id]

    assert {:ok, %{tool_calls: 3, historical_uncertainty: %{count: 1}, usage_status: :partial}} =
             runtime.resume(definition, reference, continuation: config)

    assert_received {:inside_tool, _, 2, ^key, ^key}
    assert_received {:observed, :succeeded, "from the read"}
    refute_received :kept
    assert %{status: :completed, effects: effects, record: record} = info(config)
    assert record["execution"]["effects"][id] === original
    assert Enum.any?(effects, &match?(%{state: :retired, effect: :read, effect_id: ^id}, &1))

    assert Enum.any?(
             effects,
             &match?(%{state: :confirmed, effect: :read, idempotency_key: ^key}, &1)
           )
  end

  defp verify_write_lookup(store, runtime) do
    owner = self()
    oracle = start_supervised!({Agent, fn -> :unknown end}, id: :oracle)

    {tool, counter} =
      stopped_tool(:write, fn key ->
        send(owner, {:lookup, key})
        Agent.get(oracle, & &1)
      end)

    config = config(store, runtime)
    definition = definition(runtime, tool)
    {recovered, effect} = interrupt(runtime, definition, config, :write)
    id = effect.effect_id
    key = effect.idempotency_key
    assert recovered.retryable_effects == []

    opts = admin(recovered, "lookup") ++ [tool: tool]
    denial = Keyword.put(opts, :authorize, fn _, _, _ -> :denied end)
    assert {:error, :unauthorized} = Continuation.reconcile_tool(store, config.id, id, denial)
    stale = Keyword.put(opts, :revision, recovered.revision - 1)
    assert {:error, :conflict} = Continuation.reconcile_tool(store, config.id, id, stale)
    changed = Keyword.put(opts, :tool, %{tool | result_schema: true})
    assert {:error, :tool_mismatch} = Continuation.reconcile_tool(store, config.id, id, changed)
    refute_received {:lookup, _}

    assert {:error, :execution_uncertain} =
             Continuation.reconcile_tool(store, config.id, id, opts)

    assert_received {:lookup, ^key}
    assert info(config) === recovered

    {lookup, status, content} =
      if runtime == Composition do
        {:not_executed, :not_executed, "The service confirmed non-execution."}
      else
        {{:confirmed, %{"status" => "succeeded", "data" => "the receipt"}}, :succeeded,
         "the receipt"}
      end

    Agent.update(oracle, fn _ -> lookup end)

    assert {:ok, %{status: :ready, continuation: reference}} =
             Continuation.reconcile_tool(store, config.id, id, opts)

    assert_received {:lookup, ^key}

    assert {:ok, %{replayed: true, continuation: ^reference}} =
             Continuation.reconcile_tool(store, config.id, id, opts)

    assert {:ok, %{tool_calls: 2}} = runtime.resume(definition, reference, continuation: config)
    assert_received {:observed, ^status, ^content}
    refute_received {:lookup, _}
    refute_received {:inside_tool, _, _, _, _}
    refute_received :kept
    assert Agent.get(counter, & &1) == 1
  end

  defp stopped_tool(effect, reconcile \\ nil) do
    owner = self()
    counter = start_supervised!({Agent, fn -> 0 end})

    tool =
      Tool.new(
        name: "effect",
        effect: effect,
        reconcile: reconcile,
        call: fn ctx, _ ->
          attempt = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
          send(owner, {:inside_tool, self(), attempt, ctx.call_ref, ctx.idempotency_key})

          if attempt == 1 do
            receive do
              :release -> :ok
            end
          end

          {:ok, "from the read", usage()}
        end
      )

    {tool, counter}
  end

  defp definition(runtime, tool) do
    owner = self()

    kept =
      Tool.new(
        name: "keep",
        call: fn _, _ ->
          send(owner, :kept)
          "kept"
        end
      )

    answer = fn messages, _ ->
      part =
        Enum.find(ExAgent.Message.parts(messages), &match?(%ToolReturn{tool_name: "effect"}, &1))

      send(owner, {:observed, part.status, part.content})
      "done"
    end

    script = [{:tool_calls, [call("keep")]}, {:tool_calls, [call("effect")]}, answer]
    agent = ExAgent.new(model: %TestModel{script: script, usage: usage()}, tools: [kept, tool])

    definition_for(runtime, agent)
  end

  defp definition_for(runtime, agent) do
    case runtime do
      ExAgent ->
        agent

      workflow ->
        step = Map.merge(leaf(), %{id: "leaf", agent: agent, output_ref: ref("output")})
        kind = if workflow == Composition, do: :sequence, else: :parallel
        workflow.new(kind: kind, id: "effect-recovery", version: "1", steps: [step])
    end
  end

  defp verify_argument_approval(store, runtime, mode \\ :load) do
    owner = self()
    safe = %{"query" => "SELECT 1"}
    denied = %{"query" => "DELETE FROM sample"}

    tool =
      Tool.new(
        name: "sql",
        call: fn _, args ->
          send(owner, {:sql, args})
          "ok"
        end
      )

    {script, tools} =
      case mode do
        :load ->
          {
            [
              {:tool_calls, [%ToolCall{tool_name: "sql", tool_call_id: "a", args: safe}]},
              {:tool_calls, [%ToolCall{tool_name: "sql", tool_call_id: "b", args: denied}]},
              "done"
            ],
            [tools: [tool]]
          }

        :bridge ->
          call = fn id, name, args ->
            %ToolCall{
              tool_name: "call_tool",
              tool_call_id: id,
              args: %{"name" => name, "arguments" => args}
            }
          end

          deferred = %{tool | name: "deferred_query", requires_deferral: true}

          {
            [
              {:tool_calls,
               [
                 %ToolCall{
                   tool_name: "search_tools",
                   tool_call_id: "find",
                   args: %{"query" => "sql"}
                 }
               ]},
              {:tool_calls, [call.("bad-name", "missing", %{})]},
              {:tool_calls, [call.("denied-deferral", deferred.name, safe)]},
              {:tool_calls, [call.("a", "sql", safe)]},
              {:tool_calls, [call.("b", "sql", denied)]},
              "done"
            ],
            [capabilities: [Tool.Search.new(mode: :bridge, deferred: [tool, deferred])]]
          }
      end

    agent = ExAgent.new([model: %TestModel{script: script, usage: usage()}] ++ tools)
    definition = definition_for(runtime, agent)
    config = %{config(store, runtime) | lease_ms: 60_000}
    opts = [continuation: config]

    policy =
      Permissions.new!(
        rules: [
          {"sql", :deny},
          {"sql", :ask, args: %{"query" => "SELECT *"}},
          {"deferred_query", :deny}
        ]
      )

    run_opts =
      if runtime == ExAgent,
        do: [permissions: policy],
        else: [root_options: [permissions: policy]]

    assert {:ok, %{status: :paused}} = runtime.run(definition, "start", opts ++ run_opts)
    refute_received {:sql, _}

    assert {:ok, [%{args: ^safe, permission_rule: rule} = request]} =
             Continuation.pending(store, config.id)

    assert {:ask, ^rule} = Permissions.match_rule(policy, "sql", safe)
    assert is_binary(rule)

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(store, request, :approve,
               actor: "host",
               authorize: fn actor, :approve, _ -> {:ok, actor} end
             )

    assert {:ok, %{status: :succeeded}} = runtime.resume(definition, reference, opts)
    assert_received {:sql, ^safe}
    refute_received {:sql, _}
  end

  defp verify_comparator_approval(store, runtime) do
    owner = self()
    original = %{"command" => ["git", "status"]}
    compound = %{"command" => "git status; printf sample"}

    tool =
      Tool.new(
        name: "shell",
        call: fn _, args ->
          send(owner, {:synthetic_shell, args})
          "ok"
        end
      )

    calls = fn id, args ->
      {:tool_calls, [%ToolCall{tool_name: "shell", tool_call_id: id, args: args}]}
    end

    script = [calls.("review", original), calls.("blocked", compound), "done"]
    agent = ExAgent.new(model: %TestModel{script: script, usage: usage()}, tools: [tool])
    definition = definition_for(runtime, agent)
    config = %{config(store, runtime) | lease_ms: 60_000}
    opts = [continuation: config]

    policy =
      Permissions.new!(
        rules: [
          {"shell", :deny},
          {"shell", :ask, args: %{"command" => {:command, ["git", "status"]}}},
          {"shell", :ask, args: %{"command" => {:command, ["git", "diff"]}}}
        ]
      )

    run_opts =
      if runtime == ExAgent,
        do: [permissions: policy],
        else: [root_options: [permissions: policy]]

    assert {:ok, %{status: :paused}} = runtime.run(definition, "start", opts ++ run_opts)

    assert {:ok, [%{args: ^original, permission_rule: "rule-2-" <> _} = request]} =
             Continuation.pending(store, config.id)

    assert {:ask, request.permission_rule} == Permissions.match_rule(policy, "shell", original)

    {decision, expected} =
      if runtime == ExAgent do
        assert :edit in request.decisions
        verify_comparator_edits(store, request, policy, tool, compound)
        edited = %{"command" => ["git", "status", "--short"]}
        {{:approve, args: edited}, edited}
      else
        assert request.decisions == [:approve, :deny]
        {:approve, original}
      end

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(store, request, decision,
               tool: tool,
               actor: :host,
               authorize: fn :host, action, _ when action in [:approve, :edit] ->
                 {:ok, "reviewer"}
               end
             )

    assert {:ok, %{status: :succeeded}} = runtime.resume(definition, reference, opts)
    assert_received {:synthetic_shell, ^expected}
    refute_received {:synthetic_shell, _}
  end

  defp verify_comparator_edits(store, request, policy, tool, compound) do
    %{revision: revision, payload_hash: payload_hash, approval_id: approval_id} = request

    for edited <- [%{"command" => "git diff"}, %{"command" => "printf sample"}, compound] do
      {_, reference} = Permissions.match_rule(policy, "shell", edited)

      assert {:error, {:permission_rule_changed, %{permission_rule: ^reference}}} =
               Continuation.decide(store, request, {:approve, args: edited},
                 tool: tool,
                 actor: :host,
                 authorize: fn :host, :edit, _ -> {:ok, "reviewer"} end
               )

      assert {:ok,
              [%{revision: ^revision, payload_hash: ^payload_hash, approval_id: ^approval_id}]} =
               Continuation.pending(store, request.id)

      refute_received {:synthetic_shell, _}
    end
  end

  defp config(store, runtime) do
    config = %{
      store: store,
      id: "run",
      durability: Store.capabilities(store).durability,
      policy: ref("workflow"),
      expires_at: nil,
      lease_ms: 1_100
    }

    if runtime == ExAgent, do: Map.merge(config, leaf()), else: config
  end

  defp leaf do
    %{
      definition: ref("leaf"),
      policy: ref("policy"),
      model_ref: ref("model"),
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, d -> {:ok, %{m | index: d["index"]}} end
      }
    }
  end

  defp interrupt(runtime, definition, config, class) do
    owner = self()

    worker_config =
      Map.put(config, :on_writer, fn writer ->
        send(owner, {:writer, writer})
        :ok
      end)

    {runner, monitor} =
      spawn_monitor(fn ->
        opts = [continuation: worker_config]

        result =
          if runtime == ExAgent,
            do: ExAgent.run_internal(definition, "start", opts),
            else: runtime.run(definition, "start", opts)

        send(owner, {:runner_result, result})
      end)

    on_exit(fn -> if Process.alive?(runner), do: Process.exit(runner, :kill) end)
    assert_receive {:writer, writer}, 5_000
    assert_receive :kept, 5_000
    assert_receive {:inside_tool, worker, 1, ref, key}, 5_000
    assert is_binary(key) and ref === key
    assert %{status: :executing, effects: effects} = info(config)

    assert [%{call_ref: ^key, idempotency_key: ^key, effect: ^class, state: :running}] =
             Enum.filter(effects, &(&1.tool_name == "effect"))

    monitors = Enum.map([worker, writer], &{&1, Process.monitor(&1)})
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}, 5_000

    for {pid, ref} <- monitors do
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    stopped = info(config)

    assert {:ok, %{status: :uncertain, continuation: nil}} =
             recover(config, stopped)

    recovered = info(config)

    assert [%{state: :uncertain, effect: ^class} = effect] =
             Enum.filter(recovered.effects, &(&1.tool_name == "effect"))

    {recovered, effect}
  end

  defp recover(config, stopped) do
    wait_for_lease(stopped)
    opts = admin(stopped, "recover")

    case Continuation.recover(config.store, config.id, opts) do
      {:error, :invalid_transition} ->
        current = info(config)
        old_lease = stopped.record["execution"]["lease_until"]
        current_lease = current.record["execution"]["lease_until"]
        assert current_lease > old_lease
        assert put_in(current.record, ["execution", "lease_until"], old_lease) === stopped.record
        wait_for_lease(current)
        Continuation.recover(config.store, config.id, opts)

      result ->
        result
    end
  end

  defp wait_for_lease(info) do
    until = info.record["execution"]["lease_until"]
    Process.sleep(max(0, until - System.system_time(:millisecond) + 15))
  end

  defp admin(info, id) do
    [
      record_id: info.record_id,
      revision: info.revision,
      operation_id: id,
      actor: "host",
      authorize: fn actor, _, _ -> {:ok, actor} end
    ]
  end

  defp info(config) do
    {:ok, details} = Continuation.get(config.store, config.id, diagnostics: true)
    details
  end

  defp usage, do: %Usage{input_tokens: 1, output_tokens: 1}
  defp call(name), do: %ToolCall{tool_name: name, tool_call_id: name, args: %{}}
  defp ref(name), do: %{"id" => name, "version" => "1"}

  defp ets do
    start_supervised!({Store.ETS, name: __MODULE__})
    {Store.ETS, __MODULE__}
  end

  defp postgres(backend) do
    table = "tool_effect_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    :ok = Store.Postgres.migrate(TestRepo, table)

    if backend == :segmented do
      for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
          do: TestRepo.query!(sql)
    end

    on_exit(fn ->
      for version <- [2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: TestRepo.query!(sql)
    end)

    {Store.Postgres, {TestRepo, table: table, segments: backend == :segmented}}
  end
end
