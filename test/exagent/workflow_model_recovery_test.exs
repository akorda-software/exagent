defmodule ExAgent.WorkflowModelRecoveryTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Message, RequestError, RunError, Store, TestRepo, Tool}
  alias ExAgent.Continuation.{Record, Retry}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.Message.Part.{Text, ToolCall, ToolReturn, User}
  alias ExAgent.Models.Test, as: TestModel

  defmodule JournalModel do
    @behaviour ExAgent.Model
    defstruct [:owner, :id, :binding, :script, index: 0]

    def model_name(_), do: "workflow-model-recovery"
    def system(_), do: "fixture"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
    def continuation_binding(model), do: {:ok, %{"id" => model.binding}}

    def validate_resume(model, messages, _, %{idempotency_key: "unsupported-key"}) do
      send(model.owner, {:retry_preflight, model.id, Message.to_json(messages)})
      {:error, {:unsupported, :idempotency_transport}}
    end

    def validate_resume(model, messages, _, _) do
      send(model.owner, {:model_preflight, model.id})

      if match?(%Response{}, List.last(messages)) and
           Response.text(List.last(messages)) == "rejected by profile",
         do: {:error, :fixture_profile_rejected},
         else: :ok
    end

    def request(model, messages, _, params) do
      send(model.owner, {:request, model.id, model.index})

      response =
        case Enum.fetch!(model.script, model.index) do
          {:block, response, key} when params.idempotency_key == key ->
            send(model.owner, {:retried_model, model.id, key, messages})
            response

          {:block, response, _key} ->
            block(model, response)

          {:block, response} ->
            block(model, response)

          response ->
            response
        end

      {:ok, response, %{model | index: model.index + 1}}
    end

    defp block(model, response) do
      send(model.owner, {:inside_model, model.id, self(), response})

      receive do
        :release -> response
      end
    end
  end

  setup %{backend: backend} do
    store =
      if backend == :ets do
        start_supervised!({Store.ETS, name: __MODULE__})
        {Store.ETS, __MODULE__}
      else
        postgres(backend)
      end

    %{store: Store.scoped(store, "workflow-recovery")}
  end

  defp postgres(backend) do
    table = "workflow_recovery_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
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

  for backend <- [:ets, :inline, :segmented], module <- [Flow, Composition] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(module)} on #{backend} reconciles a killed request and keeps confirmed work",
         %{store: store} do
      assert_reconciled(unquote(module), store, unquote(backend == :ets))
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(module)} on #{backend} closes and prunes only-model uncertainty", %{
      store: store
    } do
      assert_closed(unquote(module), store, :cancel)
      assert_closed(unquote(module), store, :expire)
    end
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "Flow leaves a rejected model retry reconcilable on #{backend}", %{store: store} do
      cfg = config(store, "retry-rejected", nil)
      {definition, step} = workflow(Flow)
      {stopped, _opening, response} = stop_in_model(Flow, definition, cfg)
      {recovered, effect} = recover(cfg, stopped)
      assert [binding] = recovered.retryable_effects

      retry = [
        operation_id: "retry-model",
        idempotency_key: "unsupported-key",
        accept_duplicate_risk: true,
        actor: "operator",
        authorize: &authorize/3,
        agent: step.agent,
        continuation: Map.take(step, [:definition, :policy, :model_ref, :model_codec])
      ]

      assert {:error,
              {:model_request_failed,
               %RequestError{reason: {:unsupported, :idempotency_transport}}}} =
               Continuation.retry_effect(store, cfg.id, binding, retry)

      messages =
        recovered.record["execution"]["effects"][effect.effect_id]["intent"]["payload"][
          "request_data"
        ]["messages"]

      assert_received {:codec_load, "B", 1}
      assert_received {:retry_preflight, "B", ^messages}
      assert recovered === info(cfg)
      refute_received {:request, _, _}

      assert {:ok, %{status: :ready, continuation: reference}} =
               Continuation.reconcile_model(
                 store,
                 cfg.id,
                 effect.effect_id,
                 %{response: response, model_data: %{"index" => 2}},
                 model_admin(recovered, step, "confirm-original")
               )

      assert {:ok, %{request_count: 3, tool_calls: 1}} =
               Flow.resume(definition, reference, continuation: cfg)

      refute_received {:request, _, _}
      refute_received {:tool, _, _}
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "Flow on #{backend} retries just the lost branch request with explicit acceptance",
         %{store: store} do
      cfg = config(store, "retry", nil)
      key = "retry-lost-model"
      {definition, step} = workflow(Flow, key)
      {stopped, _opening, response} = stop_in_model(Flow, definition, cfg)
      {recovered, effect} = recover(cfg, stopped)

      assert [binding] = recovered.retryable_effects
      assert binding.effect_id == effect.effect_id
      assert binding.node_id == effect.run_id

      leaf = effect.leaf

      retry = [
        operation_id: "retry-model",
        idempotency_key: key,
        actor: "operator",
        authorize: fn actor, :retry_effect, %{leaf: ^leaf} -> {:ok, actor} end,
        agent: step.agent,
        continuation: Map.take(step, [:definition, :policy, :model_ref, :model_codec])
      ]

      assert {:error, :invalid_effect_retry} =
               Continuation.retry_effect(store, cfg.id, binding, retry)

      retry = Keyword.put(retry, :accept_duplicate_risk, true)

      assert {:error, :invalid_effect_retry} =
               Continuation.retry_effect(store, cfg.id, %{binding | node_id: cfg.id}, retry)

      assert recovered === info(cfg)
      refute_received {:request, _, _}
      refute_received {:tool, _, _}

      assert {:ok, %{status: :ready, continuation: resume_ref, replayed: false}} =
               Continuation.retry_effect(store, cfg.id, binding, retry)

      assert_received {:codec_load, "B", 1}
      assert_received {:model_preflight, "B"}

      assert {:ok, %{status: :ready, continuation: ^resume_ref, replayed: true}} =
               Continuation.retry_effect(
                 store,
                 cfg.id,
                 binding,
                 Keyword.drop(retry, [:agent, :continuation])
               )

      refute_received {:codec_load, _, _}
      refute_received {:model_preflight, _}

      ready = info(cfg)
      refute_received {:request, _, _}
      evidence = %{response: response, model_data: %{"index" => 2}}

      assert {:error, :invalid_model_reconciliation} =
               Continuation.reconcile_model(
                 store,
                 cfg.id,
                 effect.effect_id,
                 evidence,
                 model_admin(ready, step, "late-model")
               )

      assert {:ok, result} = Flow.resume(definition, resume_ref, continuation: cfg)
      assert result.request_count == 4
      assert result.tool_calls == 2
      assert result.usage_status == :partial
      assert result.cost_status == :unknown
      assert result.cost_cents == nil
      assert result.usage.accounting["cost"]["subtotal_cents"] == 6
      assert %{count: 1} = result.historical_uncertainty
      assert result.usage.input_tokens == 6 and result.usage.output_tokens == 9
      assert [%{id: "A", output: "A done"}, %{id: "B", output: "B done"}] = result.steps

      assert_received {:request, "B", 1}
      assert_received {:retried_model, "B", ^key, messages}
      old_intent = stopped.record["execution"]["effects"][effect.effect_id]["intent"]
      assert Message.to_json(messages) == old_intent["payload"]["request_data"]["messages"]
      assert List.last(messages).parts |> hd() |> Map.fetch!(:content) =~ "Current run checklist"
      refute_received {:request, _, _}
      refute_received {:tool, _, _}

      assert %{
               status: :completed,
               historical_uncertainty: %{count: 1, evidence_hash: hash}
             } = completed = info(cfg)

      assert step_node(completed, "A") === step_node(stopped, "A")
      assert %{effect | state: :retired} in completed.effects
      assert completed.record["execution"]["effects"][effect.effect_id]["intent"] === old_intent

      plan = ready.record["execution"]["progress"]["effect_retries"][effect.effect_id]

      assert Enum.any?(
               completed.effects,
               &(&1.effect_id == plan["new_effect_id"] and &1.state == :confirmed)
             )

      assert Enum.find(
               root(completed)["scope"]["operations"],
               &(&1["id"] == ["model", effect.call_id])
             ) ==
               Enum.find(
                 root(stopped)["scope"]["operations"],
                 &(&1["id"] == ["model", effect.call_id])
               )

      assert {:ok, %{steps: steps, request_count: 4}} =
               Flow.resume(definition, completed.continuation, continuation: cfg)

      assert steps == result.steps
      refute_received {:request, _, _}

      assert {:ok, %{items: [%{outcome: {:error, :active_or_retained}}]}} =
               Continuation.prune_page(store, completed.updated_at + 1, "operator")

      assert {:ok, %{status: :completed}} =
               Continuation.acknowledge_history(
                 store,
                 cfg.id,
                 admin(completed, "acknowledge-history") ++
                   [evidence_hash: hash, allow_evidence_deletion: true]
               )

      assert {:ok, %{items: [%{outcome: :deleted}]}} =
               Continuation.prune_page(store, info(cfg).updated_at + 1, "operator")
    end
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "map Flow on #{backend} resumes the saved manifest and retries only the lost leaf",
         %{store: store} do
      cfg = config(store, "map-retry", nil)
      key = "retry-map-model"
      flow = mapped_flow(key)
      stopped = stop_mapped_flow(flow, cfg)
      {recovered, effect} = recover(cfg, stopped)

      assert root(recovered)["input"] == nil
      assert root(recovered)["flow"]["manifest"] == mapped_manifest()
      assert %{path: ["b"], definition: %{"id" => "template", "version" => "1"}} = effect.leaf
      assert [binding] = recovered.retryable_effects
      assert binding.effect_id == effect.effect_id

      [step] = flow.steps

      retry = [
        operation_id: "retry-map",
        idempotency_key: key,
        accept_duplicate_risk: true,
        actor: "operator",
        authorize: &authorize/3,
        agent: step.agent,
        continuation: Map.take(step, [:definition, :policy, :model_ref, :model_codec])
      ]

      assert {:ok, %{status: :ready, continuation: reference}} =
               Continuation.retry_effect(store, cfg.id, binding, retry)

      changed = mapped_flow(key, "2")

      assert {:error, %RunError{reason: :composition_definition_changed}} =
               Flow.resume(changed, reference, continuation: cfg)

      refute_received {:map_request, _, _, _}
      assert {:ok, result} = Flow.resume(flow, reference, continuation: cfg)
      assert {result.request_count, result.tool_calls} == {6, 2}

      assert Enum.map(result.steps, &{&1.id, &1.status, &1.output}) == [
               {"z", :succeeded, "first done"},
               {"b", :succeeded, "lost done"},
               {"a", :succeeded, "queued done"}
             ]

      assert Enum.map(result.output, & &1["id"]) == ~w(z b a)
      assert_received {:map_request, "lost", 1, ^key}
      assert_received {:map_request, "queued", 0, nil}
      refute_received {:map_request, _, _, _}
      refute_received {:tool, _, _}

      terminal = info(cfg)
      assert root(terminal)["flow"]["manifest"] === root(stopped)["flow"]["manifest"]
      assert step_node(terminal, "z") === step_node(stopped, "z")
      assert result.historical_uncertainty.count == 1
      assert Flow.resume(flow, terminal.continuation, continuation: cfg) == {:ok, result}
    end
  end

  @tag backend: :ets
  test "cancelling a mapped Flow preserves confirmed items and prevents queued dispatch",
       %{store: store} do
    cfg = config(store, "map-cancel", nil)
    flow = mapped_flow("cancelled-model")
    stopped = stop_mapped_flow(flow, cfg)

    assert {:ok, %{status: :cancelled}} =
             Continuation.decide(store, cfg.id, :cancel, admin(stopped, "cancel-map"))

    terminal = info(cfg)

    assert {:error, %RunError{reason: :cancelled, partial: result}} =
             Flow.resume(flow, terminal.continuation, continuation: cfg)

    assert Enum.map(result.steps, &{&1.id, &1.status}) ==
             [{"z", :succeeded}, {"b", :cancelled}, {"a", :not_started}]

    assert step_node(terminal, "z") === step_node(stopped, "z")
    assert root(terminal)["flow"]["manifest"] === mapped_manifest()
    refute_received {:map_request, _, _, _}
    refute_received {:tool, _, _}
  end

  @tag backend: :ets
  test "cancel also fences the claimed workflow before recover", %{store: store} do
    cfg = config(store, "claim", nil)
    {definition, _step} = workflow(Flow)
    {stopped, effect, _} = stop_in_model(Flow, definition, cfg)

    assert {:ok, %{status: :cancelled, continuation: nil}} =
             Continuation.decide(store, cfg.id, :cancel, admin(stopped, "cancel-executing"))

    assert {:ok, %{status: :cancelled, effects: effects}} = Continuation.get(store, cfg.id)
    assert %{effect | state: :uncertain} in effects
    refute_received {:request, _, _}
  end

  @tag backend: :ets
  test "a tool intent still blocks closure when a sibling model request was lost", %{store: store} do
    owner = self()
    tool = write_tool(owner, :block)
    a = step("A", [tool_response()], [tool])
    b = step("B", [{:block, text("known response")}])
    definition = flow([a, b], 2)
    cfg = config(store, "mixed-effects", now() + 2_000)
    run = start(Flow, definition, cfg)
    assert_receive {:tool, ^owner, tool_worker}, 5_000
    assert_receive {:inside_model, "B", model_worker, response}, 5_000
    kill(run, [tool_worker, model_worker])
    stopped = info(cfg)
    {recovered, model_effect} = recover(cfg, stopped)
    tool_effect = Enum.find(recovered.effects, &(&1.kind == :tool))
    assert {:ok, binding} = Retry.binding(recovered.record, tool_effect.effect_id)

    assert {:error, :unsupported_operation} =
             Continuation.retry_effect(store, cfg.id, binding,
               operation_id: "retry-tool",
               idempotency_key: "key",
               accept_duplicate_risk: true,
               actor: "operator",
               authorize: &authorize/3
             )

    wait_until(cfg.expires_at)

    for decision <- [:cancel, :expire] do
      assert {:error, :invalid_transition} =
               Continuation.decide(
                 store,
                 cfg.id,
                 decision,
                 admin(recovered, Atom.to_string(decision))
               )
    end

    assert {:ok, %{status: :uncertain, continuation: nil}} =
             Continuation.reconcile_model(
               store,
               cfg.id,
               model_effect.effect_id,
               %{response: response, model_data: %{"index" => 1}},
               model_admin(recovered, b, "reconcile-while-tool-uncertain")
             )

    assert %{status: :uncertain, effects: effects, updated_at: updated_at} = info(cfg)
    assert Enum.any?(effects, &match?(%{kind: :tool, state: :uncertain}, &1))

    assert Enum.any?(
             effects,
             &(&1.effect_id == model_effect.effect_id and &1.state == :confirmed)
           )

    assert {:ok, %{items: [%{outcome: {:error, :active_or_retained}}]}} =
             Continuation.prune_page(store, updated_at + 1, "operator")

    assert_received {:request, "A", 0}
    assert_received {:request, "B", 0}
    refute_received {:request, _, _}
    refute_received {:tool, _, _}
  end

  for backend <- [:ets, :inline, :segmented], target <- [:agent, :sequence, :parallel, :map] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "live #{target} on #{backend} returns the confirmed external cancellation", %{
      store: store
    } do
      cfg = %{config(store, "live-cancel", nil) | lease_ms: 60_000}
      held = step("held", [{:block, text("late output")}])
      queued = step("queued", [text("must not run")])
      {module, definition, input, cfg} = live_workflow(unquote(target), held, queued, cfg)
      owner = Task.async(fn -> module.run(definition, input, continuation: cfg) end)

      assert_receive {:inside_model, "held", model_worker, _}, 5_000
      opened = info(cfg)

      assert {:ok, %{status: :cancelled, revision: revision}} =
               Continuation.decide(store, cfg.id, :cancel, admin(opened, "live-cancel"))

      send(model_worker, :release)
      assert {:error, %RunError{reason: :cancelled, partial: partial}} = Task.await(owner)
      assert %{status: :cancelled, request_count: 1, cost_status: :unknown, output: nil} = partial
      assert partial.continuation.revision == revision
      assert partial.continuation_checkpoint == nil
      assert %{status: :cancelled, revision: ^revision} = closed = info(cfg)
      assert closed.record["execution"]["effects"] == opened.record["execution"]["effects"]
      assert_received {:request, "held", 0}
      refute_received {:request, _, _}

      assert_cancelled_partial(module, definition, partial, closed, cfg)
    end
  end

  defp assert_cancelled_partial(ExAgent, _agent, partial, _closed, _cfg) do
    refute Enum.any?(partial.messages, &match?(%Response{}, &1))
    assert partial.usage.input_tokens == nil
    assert partial.usage.output_tokens == nil
  end

  defp assert_cancelled_partial(module, definition, partial, closed, cfg) do
    assert [%{status: :cancelled}, %{status: :not_started}] = partial.steps

    assert {:error, %RunError{reason: :cancelled, partial: ^partial}} =
             module.resume(definition, closed.continuation, continuation: cfg)
  end

  defp live_workflow(:agent, held, _queued, cfg),
    do:
      {ExAgent, held.agent, "prompt",
       Map.merge(cfg, Map.take(held, [:definition, :model_ref, :model_codec]))}

  defp live_workflow(:sequence, held, queued, cfg),
    do:
      {Composition,
       Composition.new(id: "live", version: "1", kind: :sequence, steps: [held, queued]),
       "prompt", cfg}

  defp live_workflow(:parallel, held, queued, cfg),
    do: {Flow, flow([held, queued], 1), "prompt", cfg}

  defp live_workflow(:map, held, _queued, cfg) do
    flow = Flow.new(id: "live", version: "1", kind: :map, template: held, max_concurrency: 1)
    {Flow, flow, [%{id: "first", input: "prompt"}, %{id: "second", input: "queued"}], cfg}
  end

  defp assert_reconciled(module, store, falsify_inputs?) do
    cfg = config(store, "resume", nil)
    {definition, step} = workflow(module)
    {stopped, opening, response} = stop_in_model(module, definition, cfg)
    {recovered, effect} = recover(cfg, stopped)
    assert opening.effect_id == effect.effect_id

    assert effect.leaf ==
             Map.put(Map.take(step, [:definition, :policy, :model_ref, :output_ref]), :path, ["B"])

    assert stopped.record["execution"]["effects"] == recovered.record["execution"]["effects"]

    assert {:error, %RunError{reason: {:continuation_not_ready, :uncertain}}} =
             module.resume(definition, reference(recovered), continuation: cfg)

    assert {:error, %RunError{reason: :continuation_conflict}} =
             module.resume(definition, Map.take(recovered, [:id, :record_id, :revision]),
               continuation: cfg
             )

    evidence = %{response: response, model_data: %{"index" => 2}}
    options = model_admin(recovered, step, "confirm-response")
    if falsify_inputs?, do: assert_rejected(module, cfg, recovered, effect, evidence, options)

    assert {:ok, %{status: :ready, continuation: resume_ref, replayed: false}} =
             Continuation.reconcile_model(store, cfg.id, effect.effect_id, evidence, options)

    ready = info(cfg)
    assert resume_ref == Record.runtime_reference(ready.record, cfg.id)
    assert step_node(ready, "A") === step_node(stopped, "A")
    assert root(ready)["scope"]["nodes"] === root(stopped)["scope"]["nodes"]

    assert Map.delete(ready.record["execution"]["effects"], effect.effect_id) ===
             Map.delete(stopped.record["execution"]["effects"], effect.effect_id)

    assert_received {:codec_load, "B", 2}
    assert_received {:model_preflight, "B"}

    assert {:ok, %{replayed: true, continuation: ^resume_ref}} =
             Continuation.reconcile_model(store, cfg.id, effect.effect_id, evidence, options)

    refute_received {:codec_load, _, _}
    refute_received {:model_preflight, _}

    assert {:error, :operation_conflict} =
             Continuation.reconcile_model(
               store,
               cfg.id,
               effect.effect_id,
               %{evidence | model_data: %{"index" => 3}},
               options
             )

    assert {:ok, result} = module.resume(definition, resume_ref, continuation: cfg)
    assert result.request_count == 3 and result.tool_calls == 1
    assert result.usage.input_tokens == 6 and result.usage.output_tokens == 9

    assert [%{id: "A", status: :succeeded, output: "A done"}, b] = result.steps
    assert %{id: "B", status: :succeeded, output: "B done"} = b

    assert [%ToolReturn{content: "written", status: :succeeded}] =
             Enum.filter(Message.parts(b.messages), &match?(%ToolReturn{}, &1))

    assert {:ok, %{status: :completed, continuation: nil, replayed: true}} =
             Continuation.reconcile_model(store, cfg.id, effect.effect_id, evidence, options)

    assert {:ok, %{status: :completed, continuation: %{} = completed}} =
             Continuation.get(store, cfg.id)

    assert {:ok, %{steps: steps}} = module.resume(definition, completed, continuation: cfg)
    assert steps == result.steps

    refute_received {:request, _, _}
    refute_received {:tool, _, _}
    if module == Composition, do: refute_received(:map_b)
  end

  defp assert_rejected(module, cfg, recovered, effect, evidence, options) do
    id = effect.effect_id

    denied =
      options
      |> Keyword.update!(:continuation, &%{&1 | definition: ref("untrusted")})
      |> Keyword.put(:authorize, fn _, :reconcile_model, target ->
        send(
          self(),
          {:proposal, Map.take(target, [:run_id, :definition, :policy, :leaf, :payload])}
        )

        {:error, :forbidden}
      end)

    assert {:error, :unauthorized} =
             Continuation.reconcile_model(cfg.store, cfg.id, id, evidence, denied)

    run = effect.run_id
    leaf = effect.leaf
    root_definition = recovered.definition
    root_policy = recovered.policy

    assert_received {:proposal,
                     %{
                       run_id: ^run,
                       leaf: ^leaf,
                       definition: ^root_definition,
                       policy: ^root_policy,
                       payload: %{"effect_id" => ^id}
                     }}

    refute_received {:codec_load, _, _}
    refute_received {:model_preflight, _}

    assert {:error, {:incomplete_response, :length}} =
             Continuation.reconcile_model(
               cfg.store,
               cfg.id,
               id,
               put_in(evidence.response.finish_reason, :length),
               options
             )

    duplicate_calls = %{tool_response() | parts: tool_response().parts ++ tool_response().parts}

    assert {:error, :invalid_model_reconciliation} =
             Continuation.reconcile_model(
               cfg.store,
               cfg.id,
               id,
               %{evidence | response: duplicate_calls},
               options
             )

    assert {:error, :conflict} =
             Continuation.reconcile_model(
               cfg.store,
               cfg.id,
               id,
               evidence,
               Keyword.update!(options, :revision, &(&1 - 1))
             )

    invalid_binding = update_in(options[:agent].model.binding, fn _ -> "other model" end)

    assert {:error, :continuation_model_binding_changed} =
             Continuation.reconcile_model(cfg.store, cfg.id, id, evidence, invalid_binding)

    refute_received {:codec_load, _, _}

    rejected = %{evidence | response: text("rejected by profile")}

    assert {:error, :fixture_profile_rejected} =
             Continuation.reconcile_model(cfg.store, cfg.id, id, rejected, options)

    assert_received {:codec_load, "B", 2}
    assert_received {:model_preflight, "B"}

    assert {:ok, binding} = Retry.binding(recovered.record, id)

    retry = [
      operation_id: "retry-model",
      idempotency_key: "example",
      accept_duplicate_risk: true,
      actor: "operator",
      authorize: &authorize/3
    ]

    if module == Composition do
      assert {:error, :unsupported_operation} =
               Continuation.retry_effect(cfg.store, cfg.id, binding, retry)
    end

    assert recovered === info(cfg)
    refute_received {:request, _, _}
    refute_received {:tool, _, _}
  end

  defp assert_closed(module, store, decision) do
    deadline = if decision == :expire, do: now() + 2_000
    cfg = config(store, Atom.to_string(decision), deadline)
    {definition, step} = workflow(module)
    {stopped, _, response} = stop_in_model(module, definition, cfg)
    {recovered, effect} = recover(cfg, stopped)
    if deadline, do: wait_until(deadline)
    outcome = if decision == :cancel, do: :cancelled, else: :expired
    options = admin(recovered, "close-workflow")

    assert {:ok, %{status: ^outcome, replayed: false, continuation: nil}} =
             Continuation.decide(store, cfg.id, decision, options)

    assert {:ok, %{status: ^outcome, replayed: true, continuation: nil}} =
             Continuation.decide(store, cfg.id, decision, options)

    assert %{status: ^outcome, effects: effects, retryable_effects: [], continuation: terminal} =
             closed = info(cfg)

    assert terminal == Record.runtime_reference(closed.record, cfg.id)
    assert effect in effects
    assert closed.record["execution"]["effects"] === stopped.record["execution"]["effects"]
    assert root(closed) === root(stopped)

    assert {:error, %RunError{reason: :continuation_conflict}} =
             module.resume(definition, %{terminal | revision: terminal.revision - 1},
               continuation: cfg
             )

    assert {:error, :invalid_transition} =
             Continuation.reconcile_model(
               store,
               cfg.id,
               effect.effect_id,
               %{response: response, model_data: %{"index" => 2}},
               model_admin(closed, step, "closed-model")
             )

    assert {:error, %RunError{reason: ^outcome, partial: partial}} =
             module.resume(definition, terminal, continuation: cfg)

    assert closed === info(cfg)

    assert partial.request_count == 3 and partial.tool_calls == 1
    assert partial.usage_status == :partial and partial.cost_status == :unknown

    assert [
             %{id: "A", status: :succeeded, output: "A done"},
             %{id: "B", status: :cancelled, output: nil}
           ] = partial.steps

    assert {:ok, %{items: [%{id: id, status: ^outcome}]}} =
             Continuation.list_runs(store, status: outcome)

    assert id == cfg.id

    assert {:ok, %{items: [%{id: ^id, outcome: :deleted}]}} =
             Continuation.prune_page(store, closed.updated_at + 1, "operator")

    assert {:error, :not_found} = Continuation.get(store, cfg.id)

    assert {:error, %RunError{reason: :continuation_conflict}} =
             module.resume(definition, terminal, continuation: cfg)

    refute_received {:codec_load, _, _}
    refute_received {:model_preflight, _}
    refute_received {:request, _, _}
    refute_received {:tool, _, _}
    if module == Composition, do: refute_received(:map_b)
  end

  defp stop_in_model(module, definition, cfg) do
    owner = self()

    cfg =
      Map.put(cfg, :on_writer, fn writer ->
        send(owner, {:workflow_writer, writer})
        :ok
      end)

    run = start(module, definition, cfg)
    assert_receive {:workflow_writer, writer}, 5_000
    assert_receive {:inside_model, "B", worker, response}, 5_000
    assert_received {:request, "A", 0}
    assert_received {:request, "B", 0}
    assert_received {:tool, ^owner, _}
    assert_received {:request, "B", 1}
    if module == Composition, do: assert_received(:map_b)

    assert %{status: :executing, effects: effects} = before = info(cfg)

    assert [%{kind: :model, state: :running} = opening] =
             Enum.filter(effects, &(&1.state == :running))

    assert %{run_id: run_id} = opening
    assert step_node(before, "A")["status"] == "completed"
    assert step_node(before, "B")["frame"]["run_id"] == run_id
    # The writer can finish a renewal it already submitted after the run dies.
    kill(run, [worker, writer])
    stopped = info(cfg)
    assert without_lease(before) === without_lease(stopped)

    flush_model_preflight()
    {stopped, opening, response}
  end

  defp flush_model_preflight do
    receive do
      {:model_preflight, _} -> flush_model_preflight()
    after
      0 -> :ok
    end
  end

  defp start(module, definition, cfg, input \\ "input") do
    owner = self()

    run =
      {pid, _} =
      spawn_monitor(fn ->
        send(owner, {:returned, module.run(definition, input, continuation: cfg)})
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    run
  end

  defp kill({pid, monitor}, workers) do
    worker_monitors = Enum.map(workers, &{&1, Process.monitor(&1)})
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000

    for {worker, ref} <- worker_monitors do
      assert_receive {:DOWN, ^ref, :process, ^worker, _}, 5_000
    end

    refute_received {:returned, _}
  end

  defp recover(cfg, stopped) do
    lease_until = stopped.lease_until
    opts = admin(stopped, "recover")
    wait_until(lease_until)

    result =
      case Continuation.recover(cfg.store, cfg.id, opts) do
        {:error, :invalid_transition} ->
          # A renewal submitted before the writer died may have committed after our read.
          current = info(cfg)
          current_lease = current.lease_until
          assert without_lease(current) === without_lease(stopped)
          assert current_lease > lease_until or current_lease > now()
          wait_until(current_lease)
          Continuation.recover(cfg.store, cfg.id, opts)

        result ->
          result
      end

    assert {:ok, %{status: :uncertain, continuation: nil}} = result

    assert %{status: :uncertain, effects: effects} = recovered = info(cfg)

    assert [%{state: :uncertain} = effect] =
             Enum.filter(effects, &(&1.kind == :model and &1.state == :uncertain))

    {recovered, effect}
  end

  defp workflow(module, retry_key \\ nil) do
    owner = self()
    a = step("A", [text("A done")])
    lost = if retry_key, do: {:block, text("B done"), retry_key}, else: {:block, text("B done")}
    b = step("B", [tool_response(), lost], [write_tool(owner, :return)])

    b =
      if retry_key do
        todo = %ToolCall{
          tool_name: "write_todos",
          tool_call_id: "plan-1",
          args: %{"items" => [%{"id" => "one", "content" => "Review", "status" => "pending"}]}
        }

        update_in(b.agent, fn agent ->
          [first, lost] = agent.model.script
          first = %{first | parts: first.parts ++ [todo]}

          ExAgent.new(
            capabilities: [ExAgent.Plan.capability()],
            tools: agent.tools,
            model: %{agent.model | script: [first, lost]}
          )
        end)
      else
        b
      end

    definition =
      case module do
        Flow ->
          flow([a, b], 1)

        Composition ->
          b =
            Map.merge(b, %{
              input_version: "1",
              input: fn _, %{"A" => out} ->
                send(owner, :map_b)
                {:ok, out}
              end
            })

          Composition.new(id: "recovery", version: "1", steps: [a, b])
      end

    {definition, b}
  end

  defp flow(steps, concurrency) do
    Flow.new(
      id: "recovery",
      version: "1",
      kind: :parallel,
      steps: steps,
      failure_policy: :collect,
      max_concurrency: concurrency
    )
  end

  defp stop_mapped_flow(flow, cfg) do
    owner = self()

    register = fn writer ->
      send(owner, {:map_writer, writer})
      :ok
    end

    run = start(Flow, flow, Map.put(cfg, :on_writer, register), mapped_manifest())
    assert_receive {:map_writer, writer}, 5_000
    assert_receive {:map_model_blocked, worker}, 5_000
    assert_received {:map_request, "first", 0, nil}
    assert_received {:map_request, "first", 1, nil}
    assert_received {:map_request, "lost", 0, nil}
    assert_received {:map_request, "lost", 1, nil}
    assert_received {:tool, ^owner, _}
    assert_received {:tool, ^owner, _}
    refute_received {:map_request, _, _, _}
    refute_received {:tool, _, _}

    before = info(cfg)
    assert step_node(before, "z")["status"] == "completed"
    assert step_node(before, "b")["status"] == "running"
    assert step_node(before, "a") == nil
    kill(run, [worker, writer])
    stopped = info(cfg)
    assert without_lease(before) === without_lease(stopped)
    stopped
  end

  defp mapped_manifest do
    [
      %{"id" => "z", "input" => "first"},
      %{"id" => "b", "input" => "lost"},
      %{"id" => "a", "input" => %{"file" => "queued"}}
    ]
  end

  defp mapped_flow(retry_key, version \\ "1") do
    owner = self()

    first = fn messages, params ->
      case mapped_prompt(messages) do
        ~s({"file":"queued"}) ->
          send(owner, {:map_request, "queued", 0, params.idempotency_key})
          "queued done"

        prompt ->
          send(owner, {:map_request, prompt, 0, params.idempotency_key})
          tool_response()
      end
    end

    second = fn messages, params ->
      prompt = mapped_prompt(messages)
      send(owner, {:map_request, prompt, 1, params.idempotency_key})

      if prompt == "lost" and params.idempotency_key != retry_key do
        send(owner, {:map_model_blocked, self()})

        receive do
          :release -> :ok
        after
          10_000 -> raise "test did not stop the model request"
        end
      end

      prompt <> " done"
    end

    template = step("template", [], [write_tool(owner, :return)])
    template = put_in(template.agent.model, %TestModel{script: [first, second]})
    template = put_in(template.definition["version"], version)

    Flow.new(id: "mapped", version: "1", kind: :map, template: template, max_concurrency: 1)
  end

  defp mapped_prompt(messages) do
    Enum.find_value(hd(messages).parts, fn
      %User{content: content} -> content
      _ -> nil
    end)
  end

  defp step(id, script, tools \\ []) do
    owner = self()
    model = %JournalModel{owner: owner, id: id, binding: id, script: script}

    %{
      id: id,
      agent: ExAgent.new(model: model, tools: tools),
      definition: ref(id),
      policy: ref("leaf-policy"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} ->
          send(owner, {:codec_load, id, index})
          {:ok, %{model | index: index}}
        end
      }
    }
  end

  defp write_tool(owner, mode) do
    Tool.new(
      name: "write",
      parameters_json_schema: %{"type" => "object"},
      takes_ctx: false,
      call: fn _ ->
        send(owner, {:tool, owner, self()})

        if mode == :block do
          receive do
            :release -> "written"
          end
        else
          "written"
        end
      end
    )
  end

  defp text(value), do: response(:stop, [%Text{content: value}])

  defp tool_response,
    do: response(:tool_calls, [%ToolCall{tool_name: "write", tool_call_id: "write-1", args: %{}}])

  defp response(finish_reason, parts) do
    %Response{
      finish_reason: finish_reason,
      parts: parts,
      usage: Usage.with_cost(%Usage{input_tokens: 2, output_tokens: 3}, 2, "estimator")
    }
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}
  defp now, do: System.system_time(:millisecond)
  defp wait_until(time), do: Process.sleep(max(time - now() + 15, 0))

  defp config(store, id, deadline) do
    %{
      store: store,
      id: id,
      durability: Store.capabilities(store).durability,
      policy: ref("root-policy"),
      expires_at: deadline,
      lease_ms: 1_500
    }
  end

  defp info(cfg) do
    {:ok, info} = Continuation.get(cfg.store, cfg.id, diagnostics: true)
    info
  end

  defp without_lease(info) do
    info
    |> Map.delete(:lease_until)
    |> update_in([:record, "execution"], &Map.delete(&1, "lease_until"))
  end

  defp root(info), do: info.record["execution"]["progress"]["runtime"]

  defp step_node(info, id),
    do: Enum.find(Map.values(root(info)["children"]), &(&1["link"]["step_id"] == id))

  defp reference(info),
    do: Map.put(Map.take(info, [:id, :record_id, :revision, :run_id]), :version, 1)

  defp admin(info, operation) do
    [
      record_id: info.record_id,
      revision: info.revision,
      operation_id: operation,
      actor: "operator",
      authorize: &authorize/3
    ]
  end

  defp authorize(actor, _, _), do: {:ok, actor}

  defp model_admin(info, step, operation) do
    admin(info, operation) ++
      [
        agent: step.agent,
        continuation: Map.take(step, [:definition, :policy, :model_ref, :model_codec])
      ]
  end
end
