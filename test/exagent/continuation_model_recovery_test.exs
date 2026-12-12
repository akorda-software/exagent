defmodule ExAgent.ContinuationModelRecoveryTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, RateLimiter, RunError, Store}
  alias ExAgent.Continuation.Record
  alias ExAgent.Message.{Part, Response, Usage}

  defmodule JournalModel do
    @behaviour ExAgent.Model
    defstruct [:owner, :label, :binding, :validation_observer, mode: :block, index: 0]
    def model_name(_), do: "recovery-fixture"
    def system(_), do: "synthetic"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: false}
    def continuation_binding(model), do: {:ok, model.binding}

    def validate_resume(model, messages, _, _) do
      if model.validation_observer,
        do: send(model.validation_observer, {:recovery_validation, :validate_resume})

      if match?(%Response{}, List.last(messages)) and
           Response.text(List.last(messages)) == "invalid-profile",
         do: {:error, :fixture_profile_rejected},
         else: :ok
    end

    def request(model, _, _, _) do
      response = %Response{
        finish_reason: :stop,
        parts: [%Part.Text{content: "raw"}],
        usage: %Usage{input_tokens: 2, output_tokens: 3}
      }

      if model.label,
        do: send(model.owner, {:node_model_effect, model.label, self(), model.index, response}),
        else: send(model.owner, {:model_effect, self(), model.index, response})

      if model.mode == :block,
        do:
          (receive do
             :release_model -> :ok
           end)

      {:ok, response, %{model | index: model.index + 1}}
    end
  end

  defmodule AfterModel do
    use ExAgent.Capability
    defstruct [:owner]

    def after_model_request(hook, response, _req, _ctx) do
      send(hook.owner, :after_model)
      {:ok, %{response | parts: [%Part.Text{content: "effective"}]}}
    end
  end

  defmodule DelayedSettlement do
    @behaviour ExAgent.RateLimiter.Adapter

    @impl true
    def acquire(_, _, _), do: :ok

    @impl true
    def settle({owner, first}, _key, _id, _outcome, _timeout) do
      if :atomics.exchange(first, 1, 1) == 0 do
        send(owner, :settlement_started)

        receive do
          :settlement_ack -> :ok
        end
      else
        :ok
      end
    end

    @impl true
    def reset_cooldown(_, _, _), do: :ok
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "model-recovery")}
  end

  test "an expired quota ACK before the model intent leaves the C7 journal empty", %{store: store} do
    {pid, agent} = limited_agent(mode: :return)
    config = %{config(store) | lease_ms: 900}
    deadline = System.monotonic_time(:millisecond) + 900
    :ok = :sys.suspend(pid)

    task =
      Task.async(fn -> ExAgent.run(agent, "input", continuation: config, deadline: deadline) end)

    try do
      assert {:error, %RunError{reason: :deadline_exceeded, partial: %{request_count: 0}}} =
               Task.await(task, 2_000)

      assert {:ok, %{effects: []}} = Continuation.get(store, config.id)
      refute_received {:model_effect, _, _, _}
    after
      :ok = :sys.resume(pid)
    end

    assert {:ok, %{output: "raw"}} =
             ExAgent.run(agent, "new run", deadline: quota_probe_deadline())

    assert_receive {:model_effect, worker, 0, _}
    assert worker == self()
    refute_received {:model_effect, _, _, _}
  end

  test "a settlement deadline after dispatch requires C7 reconciliation without replay",
       %{store: store} do
    shared = [adapter: {DelayedSettlement, {self(), :atomics.new(1, [])}}, lease_ms: 900]
    {_, agent} = limited_agent([], shared: shared)
    config = %{config(store) | lease_ms: 900}
    task = Task.async(fn -> ExAgent.run(agent, "input", continuation: config) end)

    assert_receive {:model_effect, provider, 0, response}, 2_000

    assert {:ok, %{effects: [%{kind: :model, phase: :intent, state: :running}]}} =
             Continuation.get(store, config.id)

    send(provider, :release_model)
    assert_receive :settlement_started, 2_000

    assert {:error, %RunError{reason: :deadline_exceeded, partial: partial}} =
             Task.await(task, 2_000)

    assert partial.request_count == 1
    assert partial.pending_response.parts == response.parts
    assert %Usage{input_tokens: 2, output_tokens: 3} = partial.usage
    assert {:ok, %{status: :executing}} = Continuation.get(store, config.id)

    record = recover(store)

    assert {:ok, %{status: :uncertain, effects: [%{effect_id: id, state: :uncertain}]}} =
             Continuation.get(store, config.id)

    assert {:error, %RunError{}} =
             ExAgent.resume(agent, reference(record), continuation: config)

    refute_received {:model_effect, _, _, _}

    evidence = %{response: response, model_data: %{"index" => 1}}
    binding = Map.take(config, [:definition, :policy, :model_ref, :model_codec])
    catalog = ExAgent.Catalog.new([{binding.definition, agent, binding}])

    assert {:error, :continuation_adoption_blocked} =
             Continuation.adopt(
               store,
               config.id,
               catalog,
               Keyword.put(admin(record, "adopt-uncertain"), :definition, binding.definition)
             )

    opts = admin(record, "settle-response") ++ [catalog: catalog]

    definition = config.definition

    assert {:error, {:definition_unavailable, ^definition}} =
             Continuation.reconcile_model(
               store,
               config.id,
               id,
               evidence,
               Keyword.put(opts, :catalog, ExAgent.Catalog.new([]))
             )

    assert {:ok, ^record} = Store.load_record(store, :agent, config.id)

    assert {:ok, %{record: ready}} =
             Continuation.reconcile_model(store, config.id, id, evidence, opts)

    assert {:ok, %{output: "raw", request_count: 1}} =
             ExAgent.resume(agent, reference(ready), continuation: config)

    refute_received {:model_effect, _, _, _}
  end

  test "first uncertain request binds current template before codec can conceal a changed configuration",
       %{store: store} do
    original = %JournalModel{owner: self(), binding: %{"target" => "original", "mode" => "none"}}
    agent = ExAgent.new(model: original)
    owner = self()

    config = %{
      config(store)
      | model_codec: %{
          dump: fn _ -> {:ok, %{}} end,
          load: fn _model, %{} ->
            send(owner, :binding_codec_load)
            {:ok, original}
          end
        }
    }

    {:ok, runner} = Task.start(fn -> ExAgent.run(agent, "input", continuation: config) end)
    assert_receive {:model_effect, ^runner, 0, response}, 2_000
    monitor = Process.monitor(runner)
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}
    record = recover(store)
    [{effect_id, _}] = Enum.to_list(record["execution"]["effects"])
    evidence = %{response: response, model_data: %{}}

    for binding <- [
          nil,
          %{"target" => "other", "mode" => "none"},
          %{"target" => "original", "mode" => "changed"}
        ] do
      changed = %{agent | model: %{original | binding: binding}}
      opts = admin(record, "binding-reconcile") ++ [agent: changed, continuation: config]

      assert {:error, _} =
               Continuation.reconcile_model(store, "conversation", effect_id, evidence, opts)

      refute_receive :binding_codec_load, 0
      {:ok, %{record: unchanged}} = Continuation.get(store, "conversation", diagnostics: true)
      assert unchanged == record
      refute_receive {:model_effect, _, _, _}, 0
    end

    opts = admin(record, "binding-reconcile") ++ [agent: agent, continuation: config]

    assert_raise ArgumentError, ~r/duplicate Continuation.reconcile_model options/, fn ->
      Continuation.reconcile_model(
        store,
        "conversation",
        effect_id,
        evidence,
        opts ++ [continuation: :invalid_override]
      )
    end

    refute_received :binding_codec_load
    assert {:ok, ^record} = Store.load_record(store, :agent, "conversation")

    bad_codec =
      put_in(config, [:model_codec, :load], fn _, _ -> {:ok, %{original | binding: nil}} end)

    assert {:error, _} =
             Continuation.reconcile_model(
               store,
               "conversation",
               effect_id,
               evidence,
               Keyword.put(opts, :continuation, bad_codec)
             )

    failed_dump = put_in(config, [:model_codec, :dump], fn _ -> throw(:codec_failed) end)
    failed_load = put_in(config, [:model_codec, :load], fn _, _ -> exit(:codec_failed) end)

    for {failed, reason} <- [
          {failed_dump, :model_state_not_persistable},
          {failed_load, :model_state_not_restorable}
        ] do
      assert {:error, ^reason} =
               Continuation.reconcile_model(
                 store,
                 "conversation",
                 effect_id,
                 evidence,
                 Keyword.put(opts, :continuation, failed)
               )
    end

    assert {:ok, ^record} = Store.load_record(store, :agent, "conversation")

    assert {:ok, %{continuation: reference}} =
             Continuation.reconcile_model(store, "conversation", effect_id, evidence, opts)

    assert {:ok, %{output: "raw", request_count: 1}} =
             ExAgent.resume(agent, reference, continuation: config)

    refute_receive {:model_effect, _, _, _}, 0
  end

  test "binding 4096 JSON bytes is accepted, 4097 rejects before Model IO, and absent callbacks stay nil",
       %{store: store} do
    exact = String.duplicate("x", 4094)
    assert byte_size(Jason.encode!(exact)) == 4096
    original = %JournalModel{owner: self(), mode: :return, binding: exact}
    assert ExAgent.Model.continuation_binding(original) == {:ok, exact}
    assert ExAgent.Model.continuation_binding(%ExAgent.Models.Test{}) == {:ok, nil}

    assert {:error, :model_continuation_binding_too_large} =
             ExAgent.Model.continuation_binding(%{original | binding: exact <> "x"})

    for invalid <- [self(), fn -> :secret end, {:secret, "not portable"}] do
      assert {:error, :invalid_model_continuation_binding} =
               ExAgent.Model.continuation_binding(%{original | binding: invalid})
    end

    assert {:error, _} =
             ExAgent.run(ExAgent.new(model: %{original | binding: exact <> "x"}), "input",
               continuation: config(store)
             )

    refute_receive {:model_effect, _, _, _}, 0

    assert {:ok, %{output: "raw"}} =
             ExAgent.run(ExAgent.new(model: original), "input", continuation: config(store))

    assert_receive {:model_effect, _, 0, _}
    assert {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    assert record["execution"]["progress"]["runtime"]["model_binding"] == exact
    assert record["execution"]["progress"]["runtime"]["frame_version"] == 3
  end

  test "model evidence preserves tool call identity and argument portability", %{store: store} do
    alias ExAgent.{Message, Models.Test, Tool}
    alias ExAgent.Continuation.{Outcome, Record}

    owner = self()
    call = %Part.ToolCall{tool_name: "write", tool_call_id: "注文-7", args: %{value: 1}}

    response =
      Message.new_response([call],
        usage: %Usage{input_tokens: 2, output_tokens: 3},
        finish_reason: :tool_calls
      )

    first = fn ->
      send(owner, :model_request)
      %{response | parts: [%{call | tool_call_id: ""}]}
    end

    model = %Test{script: [first, "done"]}

    tool =
      Tool.new(
        name: "write",
        call: fn _, _ ->
          send(owner, :receipt)
          "saved"
        end
      )

    agent = ExAgent.new(model: model, tools: [tool])
    config = config(store)

    assert {:error, %ExAgent.RunError{reason: :invalid_tool_call_id}} =
             ExAgent.run(agent, "input", continuation: config)

    assert_received :model_request
    record = recover(store)
    [effect_id] = Map.keys(record["execution"]["effects"])
    opts = admin(record, "reconcile-tool-response") ++ [agent: agent, continuation: config]
    evidence = %{response: response, model_data: %{"index" => 1}}

    for finish <- [:length, :content_filter, :cancelled, :error, nil] do
      invalid = %{evidence | response: %{response | finish_reason: finish}}

      assert {:error, {:incomplete_response, ^finish}} =
               Continuation.reconcile_model(store, config.id, effect_id, invalid, opts)

      assert {:ok, %{status: :uncertain, record: ^record}} =
               Continuation.get(store, config.id, diagnostics: true)

      refute_received :receipt
    end

    for rejected <- [
          %{response | payload_omitted: ExAgent.Retention.marker(:response, 5000, 1000)},
          %{response | parts: [%{call | metadata: nil}]},
          %{response | parts: [Map.delete(call, :tool_call_id)]},
          %{response | parts: [call | :improper]},
          Map.delete(response, :finish_reason)
        ] do
      assert {:error, :invalid_model_reconciliation} =
               Continuation.reconcile_model(
                 store,
                 config.id,
                 effect_id,
                 %{evidence | response: rejected},
                 opts
               )

      assert {:ok, %{status: :uncertain, record: ^record}} =
               Continuation.get(store, config.id, diagnostics: true)

      refute_received :receipt
    end

    for ids <- [[nil], ["duplicate", "duplicate"], [String.duplicate("a", 513)], [:atom]] do
      parts = Enum.map(ids, &%{call | tool_call_id: &1})
      invalid = %{evidence | response: %{response | parts: parts}}

      assert {:error, :invalid_model_reconciliation} =
               Continuation.reconcile_model(store, config.id, effect_id, invalid, opts)

      assert {:ok, %{status: :uncertain, record: ^record}} =
               Continuation.get(store, config.id, diagnostics: true)
    end

    for args <- [
          %{"value" => 1, :value => 2},
          %{"value" => :private},
          Jason.Fragment.new(~s({"value":1})),
          :"{\"value\":1}"
        ] do
      invalid = %{evidence | response: %{response | parts: [%{call | args: args}]}}

      assert {:error, :invalid_model_reconciliation} =
               Continuation.reconcile_model(store, config.id, effect_id, invalid, opts)

      assert {:ok, %{status: :uncertain, record: ^record}} =
               Continuation.get(store, config.id, diagnostics: true)

      refute_received :receipt
    end

    assert {:ok, %{record: ready}} =
             Continuation.reconcile_model(store, config.id, effect_id, evidence, opts)

    reference = Record.runtime_reference(ready, config.id)

    # Restore the shape an older reconciliation could commit, with an attested
    # response containing two calls carrying the same ID.
    {:ok, messages} = Message.from_json(ready["snapshot"]["message_history"])
    assert [%Part.ToolCall{args: %{"value" => 1}}] = Response.tool_calls(List.last(messages))
    {:ok, key} = Record.key({store.namespace, :agent, config.id})
    previous = List.last(messages)

    for {historical, reason} <- [
          {%{previous | parts: [call, call]}, :duplicate_tool_call_id},
          {%{previous | finish_reason: :cancelled}, {:incomplete_response, :cancelled}}
        ] do
      history = List.replace_at(messages, -1, historical)
      {:ok, hash} = Outcome.hash(Message.to_json([historical]))

      legacy =
        ready
        |> put_in(["snapshot", "message_history"], Message.to_json(history))
        |> put_in(
          ["execution", "effects", effect_id, "outcome", "data", "response_hash"],
          hash
        )

      :ets.insert(__MODULE__, {key, Jason.encode!(legacy)})

      assert {:error, %ExAgent.RunError{reason: ^reason}} =
               ExAgent.resume(agent, reference, continuation: config)

      if reason == :duplicate_tool_call_id,
        do:
          assert(
            {:ok, %{status: :ready, record: ^legacy}} =
              Continuation.get(store, config.id, diagnostics: true)
          )

      refute_received :receipt
    end

    :ets.insert(__MODULE__, {key, Jason.encode!(ready)})

    assert {:ok, %{output: "done", request_count: 2, tool_calls: 1}} =
             ExAgent.resume(agent, reference, continuation: config)

    assert_received :receipt
    refute_received :model_request
    refute_received :receipt
  end

  test "uncertain Model response/state reconcile validates host binding without repeating Model or hook",
       %{store: store} do
    agent =
      ExAgent.new(model: %JournalModel{owner: self()}, capabilities: [%AfterModel{owner: self()}])

    config = config(store)
    {:ok, runner} = Task.start(fn -> ExAgent.run(agent, "input", continuation: config) end)
    assert_receive {:model_effect, ^runner, 0, response}, 2_000
    monitor = Process.monitor(runner)
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}
    record = recover(store)
    assert record["execution"]["state"] == "uncertain"
    [{effect_id, _}] = Enum.to_list(record["execution"]["effects"])
    effective = %{response | parts: [%Part.Text{content: "effective"}]}
    evidence = %{response: effective, model_data: %{"index" => 1}}
    opts = admin(record, "reconcile-model") ++ [agent: agent, continuation: config]

    invalid_profile = %{
      evidence
      | response: %{effective | parts: [%Part.Text{content: "invalid-profile"}]}
    }

    owner = self()
    codec = config.model_codec

    observed_codec = %{
      load: fn model, data ->
        send(owner, {:recovery_validation, :load_codec})
        codec.load.(model, data)
      end,
      dump: fn model ->
        send(owner, {:recovery_validation, :dump_codec})
        codec.dump.(model)
      end
    }

    observed =
      Keyword.merge(opts,
        continuation: %{config | model_codec: observed_codec},
        agent: put_in(agent.model.validation_observer, owner)
      )

    authorize = fn decision ->
      fn :host, :reconcile_model, %{record: ^record, payload: payload} ->
        send(owner, {:recovery_validation, {:authorize, payload}})
        decision
      end
    end

    denied = Keyword.put(observed, :authorize, authorize.(:deny))

    for proposal <- [evidence, invalid_profile] do
      assert {:error, :unauthorized} =
               Continuation.reconcile_model(store, config.id, effect_id, proposal, denied)

      assert_received {:recovery_validation, {:authorize, %{"effect_id" => ^effect_id}}}
      refute_received {:recovery_validation, _}
      assert {:ok, ^record} = Store.load_record(store, :agent, config.id)
    end

    assert {:error, :fixture_profile_rejected} =
             Continuation.reconcile_model(store, config.id, effect_id, invalid_profile, opts)

    assert {:ok, ^record} = Store.load_record(store, :agent, config.id)

    invalid = [
      {evidence, Keyword.put(opts, :revision, record["revision"] - 1)},
      {evidence,
       Keyword.put(opts, :continuation, put_in(config, [:definition, "version"], "changed"))},
      {%{evidence | model_data: %{"index" => 1, "discarded" => true}}, opts},
      {Map.put(evidence, :accounting, %{
         "unknown-node" => Usage.to_map(%Usage{input_tokens: 2, output_tokens: 3})
       }), opts}
    ]

    for {bad, bad_opts} <- invalid do
      assert {:error, _} =
               Continuation.reconcile_model(store, "conversation", effect_id, bad, bad_opts)

      {:ok, %{record: unchanged}} = Continuation.get(store, "conversation", diagnostics: true)
      assert unchanged["revision"] == record["revision"]
      refute_receive {:model_effect, _, _, _}
      refute_receive :after_model
    end

    allowed = Keyword.put(observed, :authorize, authorize.({:ok, "operator"}))

    assert {:ok, %{record: reconciled, replayed: false}} =
             Continuation.reconcile_model(store, config.id, effect_id, evidence, allowed)

    assert_received {:recovery_validation, phase}
    assert {:authorize, %{"effect_id" => ^effect_id} = payload} = phase
    assert Enum.sort(Map.keys(payload)) == ~w(effect_id outcome progress snapshot)

    for expected <- [:load_codec, :dump_codec, :validate_resume] do
      assert_received {:recovery_validation, phase}
      assert phase == expected
    end

    refute_received {:recovery_validation, _}
    assert reconciled["revision"] == record["revision"] + 1

    assert reconciled["execution"]["state"] == "ready"

    reference = reference(reconciled)

    assert {:ok, result} = ExAgent.resume(agent, reference, continuation: config)
    assert result.output == "effective"
    assert result.model.index == 1
    assert result.request_count == 1
    assert result.usage.input_tokens == 2 and result.usage.output_tokens == 3
    assert result.usage.accounting["cost"]["availability"] == "unavailable"
    refute_receive {:model_effect, _, _, _}
    refute_receive :after_model
  end

  test "known Model effect with unavailable portable state is repaired explicitly without replaying after-model",
       %{store: store} do
    agent =
      ExAgent.new(
        model: %JournalModel{owner: self(), mode: :return},
        capabilities: [%AfterModel{owner: self()}]
      )

    config = config(store)

    broken =
      put_in(config, [:model_codec, :dump], fn
        %{index: 0} -> {:ok, %{"index" => 0}}
        _ -> {:error, :fixture_codec_unavailable}
      end)

    assert {:error, _} = ExAgent.run(agent, "input", continuation: broken)
    assert_receive {:model_effect, _, 0, response}
    assert_receive :after_model
    record = recover(store)
    [{effect_id, effect}] = Enum.to_list(record["execution"]["effects"])
    assert effect["state"] == "confirmed"
    assert effect["outcome"]["data"]["state_available"] == false

    evidence = %{
      response: %{response | parts: [%Part.Text{content: "effective"}]},
      model_data: %{"index" => 1}
    }

    assert {:ok, %{continuation: reference}} =
             Continuation.reconcile_model(
               store,
               "conversation",
               effect_id,
               evidence,
               admin(record, "restore-model-data") ++ [agent: agent, continuation: config]
             )

    assert {:ok, %{output: "effective", request_count: 1}} =
             ExAgent.resume(agent, reference, continuation: config)

    refute_receive {:model_effect, _, _, _}
    refute_receive :after_model
  end

  test "two uncertain child Models reconcile independently and neither child Model is replayed",
       %{store: store} do
    owner = self()

    definitions =
      Map.new(["left", "right"], fn label ->
        child = ExAgent.new(model: %JournalModel{owner: owner, label: label})

        refs =
          config(store)
          |> Map.take([:definition, :policy, :model_ref, :model_codec])
          |> put_in([:definition, "id"], label)

        {label, {child, refs}}
      end)

    tools =
      Enum.map(definitions, fn {label, {child, refs}} ->
        ExAgent.Coordination.delegation_tool(child, name: label, continuation: refs)
      end)

    calls =
      for label <- ["left", "right"],
          do: %Part.ToolCall{tool_name: label, tool_call_id: label, args: %{"prompt" => label}}

    root =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [%Response{finish_reason: :tool_calls, parts: calls}, "done"]
        },
        tools: tools
      )

    config = %{config(store) | lease_ms: 500}
    {:ok, runner} = Task.start(fn -> ExAgent.run(root, "input", continuation: config) end)

    received =
      for label <- ["left", "right"] do
        assert_receive {:node_model_effect, ^label, pid, 0, response}, 2_000
        {label, pid, response}
      end

    monitors = Enum.map([runner | Enum.map(received, &elem(&1, 1))], &{&1, Process.monitor(&1)})
    Process.exit(runner, :kill)

    for {pid, monitor} <- monitors,
        do: assert_receive({:DOWN, ^monitor, :process, ^pid, _}, 2_000)

    record = recover(store)
    assert record["execution"]["state"] == "uncertain"

    record =
      Enum.reduce(received, record, fn {label, _, response}, current ->
        runtime = current["execution"]["progress"]["runtime"]

        {node_id, _} =
          Enum.find(runtime["children"], fn {_, node} -> node["definition"]["id"] == label end)

        {effect_id, _} =
          Enum.find(current["execution"]["effects"], fn {_, effect} ->
            effect["intent"]["payload"]["run_id"] == node_id
          end)

        {child, refs} = definitions[label]

        evidence = %{
          response: %{response | parts: [%Part.Text{content: label <> " done"}]},
          model_data: %{"index" => 1}
        }

        assert {:ok, %{record: reconciled}} =
                 Continuation.reconcile_model(
                   store,
                   "conversation",
                   effect_id,
                   evidence,
                   admin(current, "reconcile-#{label}") ++ [agent: child, continuation: refs]
                 )

        assert reconciled["execution"]["state"] ==
                 if(label == "left", do: "uncertain", else: "ready")

        reconciled
      end)

    reference = reference(record)

    assert {:ok, %{output: "done", request_count: 4, tool_calls: 2}} =
             ExAgent.resume(root, reference, continuation: config)

    refute_receive {:node_model_effect, _, _, _, _}
  end

  defp recover(store) do
    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)

    Process.sleep(
      max(record["execution"]["lease_until"] - System.system_time(:millisecond) + 1, 0)
    )

    {:ok, %{record: recovered}} =
      Continuation.recover(store, "conversation", admin(record, "recover"))

    recovered
  end

  defp admin(record, op),
    do: [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: op,
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "operator"} end,
      diagnostics: true
    ]

  defp limited_agent(opts, limiter_options \\ []) do
    name = __MODULE__.Quota
    config = [name: name, limits: %{"synthetic" => [rpm: 1]}] ++ limiter_options
    pid = start_supervised!({RateLimiter, config})
    model = struct!(JournalModel, [{:owner, self()} | opts])
    {pid, ExAgent.new(model: model, rate_limiter: name)}
  end

  defp quota_probe_deadline, do: System.monotonic_time(:millisecond) + 2_000

  defp reference(record),
    do: Record.runtime_reference(record, "conversation")

  defp config(store),
    do: %{
      store: store,
      id: "conversation",
      durability: :ephemeral,
      expires_at: nil,
      deadline_at: nil,
      lease_ms: 200,
      active_time_limit_ms: nil,
      definition: %{"id" => "fixture", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "journal-model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} when is_integer(index) and index >= 0 ->
          {:ok, %{model | index: index}}
        end
      }
    }
end
