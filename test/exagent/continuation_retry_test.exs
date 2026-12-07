defmodule ExAgent.ContinuationRetryTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Memory, RequestError, Store, TestRepo, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.UsageLimits
  import ExUnit.CaptureLog

  defmodule SelectRequest do
    use ExAgent.Capability
    defstruct [:owner, :hidden_tool]

    def before_model_request(hook, req, _ctx) do
      send(hook.owner, :before_model)
      [%Request{parts: parts}] = req.messages
      parts = List.replace_at(parts, -1, %Part.User{content: "projected"})

      {:ok,
       %{
         req
         | messages: [%Request{parts: parts}],
           tools: Enum.reject(req.tools, &(&1.name == hook.hidden_tool)),
           settings: %{req.settings | temperature: 0.7}
       }}
    end
  end

  defmodule RetryModel do
    @behaviour ExAgent.Model
    defstruct [:owner, :journal, index: 0]
    def model_name(_), do: "retry-model"
    def system(_), do: "synthetic"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}

    def validate_resume(model, messages, settings, %{idempotency_key: "unsupported-key"}) do
      send(
        model.owner,
        {:retry_preflight, ExAgent.Message.to_json(messages), settings.temperature}
      )

      {:error, {:unsupported, :idempotency_transport}}
    end

    def validate_resume(_, _, _, _), do: :ok

    def request(model, messages, settings, params) do
      attempt = Agent.get_and_update(model.journal, &{&1 + 1, &1 + 1})
      send(model.owner, {:model_settings, attempt, settings.temperature})

      send(
        model.owner,
        {:model_attempt, self(), attempt, params.idempotency_key,
         ExAgent.Message.to_json(messages), params.instructions}
      )

      if attempt == 1,
        do:
          (receive do
             :release -> :ok
           end)

      response = %Response{
        finish_reason: :stop,
        parts: [%Part.Text{content: "retried model"}],
        usage: %Usage{input_tokens: 2, output_tokens: 3}
      }

      {:ok, response, %{model | index: model.index + 1}}
    end
  end

  defmodule FloatArgs do
    use ExAgent.Capability
    defstruct []
    def before_tool_call(_, call, _), do: {:ok, %{call | args: %{"n" => 1.0}}}
  end

  setup context do
    store =
      case Map.get(context, :backend, :ets) do
        :ets ->
          start_supervised!({Store.ETS, name: __MODULE__})
          {Store.ETS, __MODULE__}

        backend ->
          table = "retry_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
          :ok = Store.Postgres.migrate(TestRepo, table)

          if backend == :segmented do
            for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
                do: TestRepo.query!(sql)
          end

          on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)
          {Store.Postgres, {TestRepo, table: table, segments: backend == :segmented}}
      end

    %{store: Store.scoped(store, "retry")}
  end

  for wrap? <- [false, true] do
    test "model retry at the persisted hard request limit is rejected with wrap-up #{wrap?}",
         %{store: store} do
      owner = self()
      journal = start_supervised!({Agent, fn -> 0 end})
      config = %{config(store) | lease_ms: 900}

      agent =
        ExAgent.new(
          model: %RetryModel{owner: owner, journal: journal},
          capabilities: if(unquote(wrap?), do: [UsageLimits.WrapUp.new()], else: [])
        )

      {:ok, runner} =
        Task.start(fn ->
          ExAgent.run(agent, "original",
            continuation: config,
            usage_limits: %UsageLimits{request_limit: 1}
          )
        end)

      assert_receive {:model_attempt, ^runner, 1, nil, _, _}, 2_000
      kill(runner)
      record = recover(store)

      assert {:ok, %{status: :uncertain, retryable_effects: [binding]}} =
               Continuation.get(store, config.id)

      opts = retry_options("at-hard-limit", "dedup") ++ [agent: agent, continuation: config]

      assert {:error, {:usage_limit_exceeded, :requests, 1}} =
               Continuation.retry_effect(store, config.id, binding, opts)

      catalog_binding = Map.take(config, [:definition, :policy, :model_ref, :model_codec])
      catalog = ExAgent.Catalog.new([{config.definition, agent, catalog_binding}])
      catalog_opts = retry_options("catalog-at-hard-limit", "dedup") ++ [catalog: catalog]

      assert {:error, {:usage_limit_exceeded, :requests, 1}} =
               Continuation.retry_effect(store, config.id, binding, catalog_opts)

      assert {:ok, ^record} = Store.load_record(store, :agent, config.id)
      refute_received {:model_attempt, _, 2, _, _, _}
    end
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "a rejected model retry leaves the original effect reconcilable on #{backend}",
         %{store: store} do
      owner = self()
      journal = start_supervised!({Agent, fn -> 0 end})

      agent =
        ExAgent.new(
          model: %RetryModel{owner: owner, journal: journal},
          capabilities: [%SelectRequest{owner: owner}]
        )

      config = %{config(store) | lease_ms: 900}

      {:ok, runner} =
        Task.start(fn -> ExAgent.run(agent, "original", continuation: config) end)

      assert_receive :before_model, 2_000
      assert_receive {:model_attempt, ^runner, 1, nil, messages, _}, 2_000
      kill(runner)
      record = recover(store)
      assert {:ok, %{retryable_effects: [binding]}} = Continuation.get(store, config.id)

      load = config.model_codec.load

      observed_codec = %{
        config.model_codec
        | load: fn template, data ->
            send(owner, :loaded_retry)
            load.(template, data)
          end
      }

      binding_options = Map.take(config, [:definition, :policy, :model_ref])

      catalog =
        ExAgent.Catalog.new([
          {config.definition, agent, Map.put(binding_options, :model_codec, observed_codec)}
        ])

      retry = retry_options("retry-model", "unsupported-key")

      for {invalid, field} <- [
            {[agent: catalog], ":agent"},
            {[catalog: :invalid], ":catalog"},
            {[catalog: catalog, agent: agent, continuation: config], ":catalog"}
          ] do
        assert_raise ArgumentError, ~r/invalid Continuation.retry_effect option #{field}/, fn ->
          Continuation.retry_effect(store, config.id, binding, invalid ++ retry)
        end
      end

      retry = [catalog: catalog] ++ retry

      assert {:error, :unauthorized} =
               Continuation.retry_effect(
                 store,
                 config.id,
                 binding,
                 Keyword.put(retry, :authorize, fn _, _, _ -> :deny end)
               )

      refute_received :loaded_retry
      refute_received {:retry_preflight, _, _}

      assert {:error, :invalid_effect_retry} =
               Continuation.retry_effect(
                 store,
                 config.id,
                 binding,
                 Keyword.delete(retry, :catalog)
               )

      assert {:error,
              {:model_request_failed,
               %RequestError{reason: {:unsupported, :idempotency_transport}}}} =
               Continuation.retry_effect(store, config.id, binding, retry)

      assert_received :loaded_retry
      assert_received {:retry_preflight, ^messages, 0.7}
      assert {:ok, ^record} = Store.load_record(store, :agent, config.id)

      assert {:ok, %{retryable_effects: [^binding], historical_uncertainty: nil}} =
               Continuation.get(store, config.id)

      evidence = %{
        response: %Response{finish_reason: :stop, parts: [%Part.Text{content: "original reply"}]},
        model_data: %{"index" => 1}
      }

      assert {:ok, %{status: :ready, continuation: reference}} =
               Continuation.reconcile_model(
                 store,
                 config.id,
                 binding.effect_id,
                 evidence,
                 admin(record, "confirm-original") ++ [agent: agent, continuation: config]
               )

      assert {:ok, %{output: "original reply", request_count: 1}} =
               ExAgent.resume(agent, reference, continuation: config)

      assert Agent.get(journal, & &1) == 1
      refute_received :before_model
    end
  end

  test "a bridge model retry uses the saved wire order and filtered executable tools", %{
    store: store
  } do
    owner = self()
    journal = start_supervised!({Agent, fn -> 0 end})
    visible = Tool.new(name: "read_note", call: fn _, _ -> "note" end)
    hidden = Tool.new(name: "save_note", call: fn _, _ -> "saved" end)
    search = Tool.Search.new(mode: :bridge, deferred: [visible, hidden])

    agent =
      ExAgent.new(
        model: %RetryModel{owner: owner, journal: journal},
        capabilities: [search, %SelectRequest{owner: owner, hidden_tool: hidden.name}]
      )

    config = %{config(store) | lease_ms: 900}
    {:ok, runner} = Task.start(fn -> ExAgent.run(agent, "original", continuation: config) end)
    assert_receive :before_model, 2_000
    assert_receive {:model_attempt, ^runner, 1, nil, _, _}, 2_000
    kill(runner)
    record = recover(store)
    assert {:ok, %{retryable_effects: [binding]}} = Continuation.get(store, config.id)

    data =
      get_in(record, [
        "execution",
        "effects",
        binding.effect_id,
        "intent",
        "payload",
        "request_data"
      ])

    assert data["wire_tool_names"] == ~w(search_tools describe_tool call_tool)

    assert Enum.sort(Map.keys(data["tools"])) ==
             ~w(call_tool describe_tool read_note search_tools)

    opts = retry_options("retry-bridge", "dedup") ++ [agent: agent, continuation: config]

    assert {:ok, %{continuation: reference}} =
             Continuation.retry_effect(store, config.id, binding, opts)

    assert {:ok, %{output: "retried model"}} =
             ExAgent.resume(agent, reference, continuation: config)

    assert_received {:model_attempt, _, 2, "dedup", _, _}
    refute_received :before_model
  end

  test "explicit tool retry delivers key, counts a new reservation, retains unknown cost and requires retention acknowledgement",
       %{store: store} do
    owner = self()
    journal = start_supervised!({Agent, fn -> 0 end})

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"n" => %{"type" => "number"}}
        },
        call: fn ctx, args ->
          attempt = Agent.get_and_update(journal, &{&1 + 1, &1 + 1})
          send(owner, {:tool_attempt, self(), ctx.idempotency_key, args})

          if attempt == 1,
            do:
              (receive do
                 :release -> :ok
               end)

          {:ok, "retried", %Usage{input_tokens: 1, output_tokens: 1}}
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        %Response{
          finish_reason: :tool_calls,
          parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{"n" => 1}}]
        },
        "done"
      ]
    }

    agent = ExAgent.new(model: model, tools: [tool])
    config = config(store)
    {:ok, runner} = Task.start(fn -> ExAgent.run(agent, "input", continuation: config) end)
    assert_receive {:tool_attempt, _, key, %{"n" => 1}} when is_binary(key), 2_000
    kill(runner)
    record = recover(store)
    {:ok, %{retryable_effects: [binding]}} = Continuation.get(store, "conversation")
    original = record["execution"]["effects"][binding.effect_id]

    opts = [
      operation_id: "retry-tool",
      actor: :host,
      authorize: &authorize/3,
      idempotency_key: key,
      diagnostics: true
    ]

    assert {:error, :invalid_effect_retry} =
             Continuation.retry_effect(store, "conversation", binding, opts)

    opts = Keyword.put(opts, :accept_duplicate_risk, true)

    assert_raise ArgumentError, ~r/duplicate Continuation.retry_effect options/, fn ->
      Continuation.retry_effect(
        store,
        "conversation",
        binding,
        opts ++ [accept_duplicate_risk: false]
      )
    end

    assert {:ok, ^record} = Store.load_record(store, :agent, "conversation")

    assert {:ok, %{record: authorized}} =
             Continuation.retry_effect(store, "conversation", binding, opts)

    assert authorized["execution"]["state"] == "ready"
    assert authorized["execution"]["effects"][binding.effect_id] === original
    refute_receive {:tool_attempt, _, _, _}
    event = fn event -> send(owner, {:event, event.type, event.data}) end

    assert {:ok, result} =
             ExAgent.resume_internal(agent, reference(authorized),
               continuation: config,
               on_event: event
             )

    assert result.output == "done"
    assert result.tool_calls == 2
    assert result.effect_attempts["tool"] == 2
    assert result.historical_uncertainty.count == 1
    assert result.usage_status == :partial
    assert_receive {:tool_attempt, _, ^key, %{"n" => 1}}
    assert_receive {:event, :run_finished, %{historical_uncertainty: %{count: 1}}}
    refute_receive {:tool_attempt, _, _, _}

    {:ok, %{record: completed, historical_uncertainty: risk}} =
      Continuation.get(store, "conversation", diagnostics: true)

    assert completed["execution"]["effects"][binding.effect_id] === original

    assert {:ok, %{replayed: true}} =
             Continuation.retry_effect(
               store,
               "conversation",
               binding,
               Keyword.put(opts, :accept_duplicate_risk, true)
             )

    refute_receive {:tool_attempt, _, _, _}
    {:ok, page} = Continuation.prune_page(store, completed["updated_at"] + 1, "host")
    assert [%{id: "conversation", outcome: {:error, :active_or_retained}}] = page.items
    assert {:error, _} = ExAgent.run(agent, "new run", continuation: config)
    refute_receive {:tool_attempt, _, _, _}

    assert {:ok, %{record: acknowledged}} =
             Continuation.acknowledge_history(
               store,
               "conversation",
               admin(completed, "ack-retention") ++
                 [evidence_hash: risk.evidence_hash, allow_evidence_deletion: true]
             )

    assert acknowledged["execution"]["effects"][binding.effect_id] === original
    {:ok, page} = Continuation.prune_page(store, acknowledged["updated_at"] + 1, "host")
    assert [%{id: "conversation", outcome: :deleted}] = page.items
    assert {:error, :not_found} = Continuation.get(store, "conversation")
  end

  # The retried request keeps the hook's settings from its request data; the
  # frame holds the run's settings, where later requests start.
  test "Model retry preserves the effective request and delivers the retry key without repeating before-model",
       %{store: store} do
    owner = self()
    journal = start_supervised!({Agent, fn -> 0 end})
    scope = "retry:#{System.unique_integer([:positive])}"
    on_exit(fn -> Memory.clear(:ets, scope) end)

    assert {:ok, _} =
             Memory.update(:ets, scope, fn _ -> {:ok, %{"/memories/n" => "original"}} end)

    agent =
      ExAgent.new(
        model: %RetryModel{owner: owner, journal: journal},
        capabilities: [
          Memory.capability(:ets, scope: scope, preload: true),
          %SelectRequest{owner: owner}
        ]
      )

    config = config(store)

    {:ok, runner} =
      Task.start(fn -> ExAgent.run(agent, "canonical input", continuation: config) end)

    assert_receive :before_model
    # Capability v2 hooks cannot set a model idempotency key: the first attempt
    # has none and the host supplies one with retry_effect/4.
    assert_receive {:model_attempt, ^runner, 1, nil, messages, instructions}, 2_000

    assert {:ok,
            [%Request{parts: [%Part.User{content: notes}, %Part.User{content: "projected"}]}]} =
             ExAgent.Message.from_json(messages)

    assert notes =~ "<memory source=\"exagent.memory\""
    assert notes =~ "\noriginal\n"

    assert {:ok, %{status: :executing, retryable_effects: [], record: live}} =
             Continuation.get(store, "conversation", diagnostics: true)

    assert [%{"state" => "running", "intent" => %{"kind" => "model"}}] =
             Map.values(live["execution"]["effects"])

    kill(runner)
    record = recover(store)
    {:ok, %{retryable_effects: [binding]}} = Continuation.get(store, "conversation")
    assert binding.revision == record["revision"]
    original = record["execution"]["effects"][binding.effect_id]

    definition_binding = Map.take(config, [:definition, :policy, :model_ref, :model_codec])
    catalog = ExAgent.Catalog.new([{config.definition, agent, definition_binding}])

    opts = [
      operation_id: "retry-model",
      actor: :host,
      authorize: &authorize/3,
      idempotency_key: "stable-model-key",
      accept_duplicate_risk: true,
      catalog: catalog,
      diagnostics: true
    ]

    # E-o1: the public error stays generic; the debug log names the option.
    log =
      capture_log([level: :debug], fn ->
        assert {:error, :invalid_effect_retry} =
                 Continuation.retry_effect(
                   store,
                   "conversation",
                   binding,
                   Keyword.delete(opts, :idempotency_key)
                 )
      end)

    assert log =~ "retry_effect/4 refused: :idempotency_key is missing or malformed"
    assert {:ok, ^record} = Store.load_record(store, :agent, "conversation")

    assert {:ok, %{record: authorized}} =
             Continuation.retry_effect(store, "conversation", binding, opts)

    evidence = %{
      response:
        ExAgent.Message.new_response([%Part.Text{content: "late original"}], finish_reason: :stop),
      model_data: %{"index" => 1}
    }

    assert {:error, :invalid_model_reconciliation} =
             Continuation.reconcile_model(
               store,
               "conversation",
               binding.effect_id,
               evidence,
               admin(authorized, "late-original") ++ [agent: agent, continuation: config]
             )

    assert {:ok, ^authorized} = Store.load_record(store, :agent, "conversation")
    assert {:ok, _} = Memory.update(:ets, scope, fn _ -> {:ok, %{"/memories/n" => "changed"}} end)

    price = fn _ ->
      send(owner, :priced_retry)
      11
    end

    assert {:ok, result} =
             ExAgent.resume(agent, reference(authorized),
               continuation: config,
               estimate_cost: price
             )

    assert result.output == "retried model" and result.model.index == 1
    assert result.request_count == 2
    assert result.effect_attempts["model"] == 2
    assert result.historical_uncertainty.count == 1
    assert result.usage_status == :partial
    assert result.usage.accounting["cost"]["availability"] == "partial"
    assert result.usage.accounting["cost"]["subtotal_cents"] == 11
    assert_receive {:model_attempt, _, 2, "stable-model-key", ^messages, ^instructions}
    assert_received {:model_settings, 1, 0.7}
    assert_received {:model_settings, 2, 0.7}
    assert record["execution"]["progress"]["runtime"]["settings"]["temperature"] == nil
    assert_receive :priced_retry
    refute_receive :priced_retry
    refute_receive :before_model
    refute_receive {:model_attempt, _, _, _, _, _}
    {:ok, %{record: completed}} = Continuation.get(store, "conversation", diagnostics: true)
    assert completed["execution"]["effects"][binding.effect_id] === original

    assert {:ok, %{replayed: true}} =
             Continuation.retry_effect(
               store,
               "conversation",
               binding,
               Keyword.delete(opts, :catalog)
             )

    refute_receive {:model_attempt, _, _, _, _, _}
  end

  test "retry authorization is fenced across two callers and cannot reuse a receipt with another key",
       %{store: store} do
    {agent, config, record, binding, journal, key} = uncertain_tool(store, self())
    opts = retry_options("race-a", key)

    assert {:error, :unauthorized} =
             Continuation.retry_effect(
               store,
               "conversation",
               binding,
               Keyword.put(opts, :authorize, fn _, _, _ -> :deny end)
             )

    assert {:error, _} =
             Continuation.retry_effect(
               store,
               "conversation",
               %{binding | revision: binding.revision - 1},
               opts
             )

    assert {:error, _} =
             Continuation.retry_effect(
               store,
               "conversation",
               %{binding | intent_hash: String.duplicate("0", 64)},
               opts
             )

    tasks =
      for operation <- ["race-a", "race-b"],
          do:
            Task.async(fn ->
              Continuation.retry_effect(
                store,
                "conversation",
                binding,
                retry_options(operation, key)
              )
            end)

    results = Enum.map(tasks, &Task.await/1)
    assert [{:ok, %{record: authorized}}] = Enum.filter(results, &match?({:ok, _}, &1))
    assert [{:error, :conflict}] = Enum.filter(results, &match?({:error, _}, &1))
    assert Agent.get(journal, & &1) == 1

    assert authorized["execution"]["effects"][binding.effect_id] ===
             record["execution"]["effects"][binding.effect_id]

    operation = Enum.find(["race-a", "race-b"], &Map.has_key?(authorized["receipts"], &1))

    assert {:error, :operation_conflict} =
             Continuation.retry_effect(
               store,
               "conversation",
               binding,
               retry_options(operation, "other-key")
             )

    assert {:ok, %{replayed: true}} =
             Continuation.retry_effect(
               store,
               "conversation",
               binding,
               retry_options(operation, key)
             )

    store_key = {store.namespace, :agent, "conversation"}
    {:ok, physical} = ExAgent.Continuation.Record.key(store_key)
    {:ok, original_bytes} = ExAgent.Continuation.Record.encode(authorized, store_key)

    for {field, value} <- [
          {"idempotency_key", "tampered-key"},
          {"new_effect_id", binding.effect_id},
          {"operation_id", "missing-receipt"}
        ] do
      corrupt =
        put_in(
          authorized,
          ["execution", "progress", "effect_retries", binding.effect_id, field],
          value
        )

      :ets.insert(__MODULE__, {physical, Jason.encode!(corrupt)})

      assert {:error, %{reason: :invalid_record}} =
               ExAgent.resume(agent, reference(authorized), continuation: config)

      assert Agent.get(journal, & &1) == 1
    end

    :ets.insert(__MODULE__, {physical, original_bytes})

    assert {:ok, %{tool_calls: 2}} =
             ExAgent.resume(agent, reference(authorized), continuation: config)

    assert_receive {:counted_tool, _, 2, ^key, %{"n" => 1}}
    assert Agent.get(journal, & &1) == 2
  end

  test "a refused write retry keeps the generic error and logs the failed check (E-o1)",
       %{store: store} do
    {_agent, _config, record, binding, journal, key} = uncertain_tool(store, self())

    refusals = [
      {Keyword.delete(retry_options("no-risk", key), :accept_duplicate_risk),
       "requires accept_duplicate_risk: true"},
      {retry_options("other-key", "another-key"), "differs from the recorded key"},
      {retry_options("bad-key", "has space"), ":idempotency_key is missing or malformed"},
      {retry_options("foreign", key), "binding does not match"}
    ]

    for {{opts, expected}, index} <- Enum.with_index(refusals) do
      target = if index == 3, do: %{binding | record_id: "foreign"}, else: binding

      log =
        capture_log([level: :debug], fn ->
          assert {:error, :invalid_effect_retry} =
                   Continuation.retry_effect(store, "conversation", target, opts)
        end)

      assert log =~ "retry_effect/4 refused: "
      assert log =~ expected
      refute log =~ key
    end

    assert {:ok, ^record} = Store.load_record(store, :agent, "conversation")
    assert Agent.get(journal, & &1) == 1
  end

  test "current effective arguments and ancestor tool budget reject retry before IO without spending its reservation twice",
       %{store: store} do
    {agent, config, _, binding, journal, key} = uncertain_tool(store, self())

    {:ok, %{record: authorized}} =
      Continuation.retry_effect(
        store,
        "conversation",
        binding,
        retry_options("authorize", key)
      )

    changed = %{agent | capabilities: [%FloatArgs{}]}

    assert {:error, %{reason: :retry_payload_changed}} =
             ExAgent.resume(changed, reference(authorized), continuation: config)

    assert Agent.get(journal, & &1) == 1
    ready = recover(store)
    restricted = %{agent | usage_limits: %ExAgent.UsageLimits{tool_calls_limit: 1}}

    assert {:error, %{reason: {:usage_limit_exceeded, :tool_calls, 2}}} =
             ExAgent.resume(restricted, reference(ready), continuation: config)

    assert Agent.get(journal, & &1) == 1
    ready = recover(store)

    assert ready["execution"]["progress"]["runtime"]["scope"]["nodes"][
             ready["execution"]["run_id"]
           ]["tools"] == 1

    assert {:ok, %{tool_calls: 2}} = ExAgent.resume(agent, reference(ready), continuation: config)
    assert_receive {:counted_tool, _, 2, ^key, %{"n" => 1}}
    assert Agent.get(journal, & &1) == 2
  end

  test "death after the new intent requires another explicit linked decision and keeps both uncertain originals",
       %{store: store} do
    {agent, config, record, binding, journal, key} = uncertain_tool(store, self(), [1, 2])

    {:ok, %{record: authorized}} =
      Continuation.retry_effect(
        store,
        "conversation",
        binding,
        retry_options("first-retry", key)
      )

    {:ok, runner} =
      Task.start(fn -> ExAgent.resume(agent, reference(authorized), continuation: config) end)

    assert_receive {:counted_tool, _, 2, ^key, %{"n" => 1}}, 2_000
    kill(runner)
    uncertain = recover(store)
    assert uncertain["execution"]["state"] == "uncertain"

    assert {:error, %{reason: {:continuation_not_ready, :uncertain}}} =
             ExAgent.resume(agent, reference(uncertain), continuation: config)

    {:ok, %{retryable_effects: [second], historical_uncertainty: %{count: 1}}} =
      Continuation.get(store, "conversation")

    refute second.effect_id == binding.effect_id
    second_original = uncertain["execution"]["effects"][second.effect_id]

    owner = self()

    capture = fn _, :reconcile, target ->
      send(owner, {:proposal, target.payload})
      :deny
    end

    assert {:error, :unauthorized} =
             Continuation.reconcile(
               store,
               "conversation",
               second.effect_id,
               %{"status" => "succeeded", "data" => "receipt"},
               Keyword.put(admin(uncertain, "inspect-receipt"), :authorize, capture)
             )

    assert_received {:proposal, payload}

    assert {:error, :invalid_effect} =
             Store.transition(store, :agent, "conversation", uncertain["revision"], %{
               "operation" => "reconcile",
               "operation_id" => "late-tool-receipt",
               "record_id" => uncertain["record_id"],
               "actor_id" => "human",
               "payload" => Map.put(payload, "effect_id", binding.effect_id)
             })

    assert {:ok, ^uncertain} = Store.load_record(store, :agent, "conversation")

    assert {:error, :invalid_effect_retry} =
             Continuation.retry_effect(
               store,
               "conversation",
               second,
               retry_options("second-retry", "changed-key")
             )

    {:ok, %{record: authorized}} =
      Continuation.retry_effect(
        store,
        "conversation",
        second,
        retry_options("second-retry", key)
      )

    assert {:ok, result} = ExAgent.resume(agent, reference(authorized), continuation: config)
    assert result.tool_calls == 3 and result.effect_attempts["tool"] == 3
    assert result.historical_uncertainty.count == 2 and result.usage_status == :partial
    assert_receive {:counted_tool, _, 3, ^key, %{"n" => 1}}
    assert Agent.get(journal, & &1) == 3
    {:ok, %{record: completed}} = Continuation.get(store, "conversation", diagnostics: true)

    assert completed["execution"]["effects"][binding.effect_id] ===
             record["execution"]["effects"][binding.effect_id]

    assert completed["execution"]["effects"][second.effect_id] === second_original
  end

  test "retry does not replenish an abandoned active budget even when current configuration is looser",
       %{store: store} do
    {agent, config, _, binding, journal, key} =
      uncertain_tool(store, self(), [1], %{active_time_limit_ms: 1_000})

    {:ok, %{record: authorized}} =
      Continuation.retry_effect(
        store,
        "conversation",
        binding,
        retry_options("bounded-retry", key)
      )

    for limit <- [nil, 10_000] do
      assert {:error, %{reason: :deadline_exceeded}} =
               ExAgent.resume(agent, reference(authorized),
                 continuation: %{config | active_time_limit_ms: limit}
               )

      assert Agent.get(journal, & &1) == 1
    end

    {:ok, %{record: unchanged}} = Continuation.get(store, "conversation", diagnostics: true)
    assert unchanged["revision"] == authorized["revision"]
  end

  test "UTC expiry after explicit authorization still prevents the new attempt", %{store: store} do
    expiry = System.system_time(:millisecond) + 1_000

    {agent, config, _, binding, journal, key} =
      uncertain_tool(store, self(), [1], %{expires_at: expiry})

    {:ok, %{record: authorized}} =
      Continuation.retry_effect(
        store,
        "conversation",
        binding,
        retry_options("expiring-retry", key)
      )

    Process.sleep(max(expiry - System.system_time(:millisecond) + 1, 0))

    assert {:error, %{reason: :deadline_exceeded, partial: %{continuation_checkpoint: nil}}} =
             ExAgent.resume(agent, reference(authorized), continuation: config)

    assert Agent.get(journal, & &1) == 1

    assert {:ok, %{record: expired}} =
             Continuation.decide(store, "conversation", :expire, admin(authorized, "expire"))

    assert expired["execution"]["state"] == "expired"
    assert ExAgent.Continuation.Retry.summary(expired["execution"]).count == 1
  end

  defp uncertain_tool(store, owner, blocked \\ [1], overrides \\ %{}) do
    journal = start_supervised!({Agent, fn -> 0 end})

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"n" => %{"type" => "number"}}
        },
        call: fn ctx, args ->
          attempt = Agent.get_and_update(journal, &{&1 + 1, &1 + 1})
          send(owner, {:counted_tool, self(), attempt, ctx.idempotency_key, args})

          if attempt in blocked,
            do:
              (receive do
                 :release -> :ok
               end)

          {:ok, "done", %Usage{input_tokens: 1, output_tokens: 1}}
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        %Response{
          finish_reason: :tool_calls,
          parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{"n" => 1}}]
        },
        "done"
      ]
    }

    agent = ExAgent.new(model: model, tools: [tool])
    config = Map.merge(config(store), overrides)
    {:ok, runner} = Task.start(fn -> ExAgent.run(agent, "input", continuation: config) end)
    assert_receive {:counted_tool, _, 1, key, %{"n" => 1}} when is_binary(key), 2_000
    kill(runner)
    record = recover(store)
    {:ok, %{retryable_effects: [binding]}} = Continuation.get(store, "conversation")
    {agent, config, record, binding, journal, key}
  end

  defp retry_options(operation, key),
    do: [
      operation_id: operation,
      actor: :host,
      authorize: &authorize/3,
      idempotency_key: key,
      accept_duplicate_risk: true,
      diagnostics: true
    ]

  defp kill(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 2_000
  end

  defp recover(store) do
    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)

    Process.sleep(
      max(record["execution"]["lease_until"] - System.system_time(:millisecond) + 1, 0)
    )

    {:ok, %{record: recovered}} =
      Continuation.recover(store, "conversation", admin(record, "recover-#{record["revision"]}"))

    recovered
  end

  defp reference(record),
    do: Record.runtime_reference(record, "conversation")

  defp authorize(:host, _, _), do: {:ok, "human"}

  defp admin(record, op),
    do: [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: op,
      actor: :host,
      authorize: &authorize/3,
      diagnostics: true
    ]

  defp config(store),
    do: %{
      store: store,
      id: "conversation",
      durability: Store.capabilities(store).durability,
      expires_at: nil,
      deadline_at: nil,
      lease_ms: 300,
      active_time_limit_ms: nil,
      definition: %{"id" => "retry", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
end
