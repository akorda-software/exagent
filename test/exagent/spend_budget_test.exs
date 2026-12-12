defmodule ExAgent.SpendBudgetTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Classifier, Continuation, Message, Run, RunError, Store}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Usage
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.{Fallback, Test}
  alias ExAgent.UsageLimits.Budget
  alias ExAgent.UsageLimits.Budget.ETS, as: Ledger

  defmodule Adapter do
    @behaviour ExAgent.UsageLimits.Budget.Adapter

    @impl true
    def reserve(config, request, timeout) do
      send(config.owner, {:reserve, self(), request, timeout})

      case config[:reserve] do
        nil -> :ok
        run -> run.()
      end
    end

    @impl true
    def settle(config, id, outcome, _timeout) do
      send(config.owner, {:settle, id, outcome})

      case config[:settle] do
        nil -> :ok
        run -> run.()
      end
    end
  end

  test "local balance bypasses the writer, preserves uncertain holds and protects closed receipts" do
    name = __MODULE__.BalanceLedger

    owner =
      start_supervised!(
        {Ledger, name: name, limit_cents: 10, window_ms: :timer.hours(24), max_receipts: 1}
      )

    budget = Budget.new(adapter: {Ledger, name}, reservation_cents: 5)
    request = %{id: "held", request_id: "attempt", amount: 5_000_000}

    assert {:ok, %{limit_cents: 10, charged_cents: 0, held_cents: 0, partial?: false}} =
             Budget.balance(budget, [])

    assert :ok = Ledger.reserve(name, request, 1_000)

    :ok = :sys.suspend(owner)

    try do
      assert {:ok, %{charged_cents: nil, held_cents: 5, partial?: true}} =
               Budget.balance(budget, timeout: 500)
    after
      :ok = :sys.resume(owner)
    end

    assert :ok = Ledger.settle(name, "held", {:partial, 7_000_000}, 1_000)

    assert {:ok, %{charged_cents: nil, held_cents: 7, partial?: true}} =
             Budget.balance(budget, [])

    assert {:deny, :unknown} =
             Ledger.reserve(name, %{request | id: "next", amount: 4_000_000}, 1_000)

    assert :ok = Budget.reconcile(budget, "held", 6)
    assert :ok = Budget.reconcile(budget, "held", 6)
    assert {:error, :budget_settlement_conflict} = Budget.reconcile(budget, "held", 0)
    assert {:ok, %{charged_cents: 6, held_cents: 0, partial?: false}} = Budget.balance(budget, [])

    assert {:error, {:accounting_unavailable, "cost", :budget_unavailable}} =
             Ledger.reserve(name, request, 1_000)

    assert {:error, {:accounting_unavailable, "cost", :budget_unavailable}} =
             Ledger.reserve(name, %{request | id: "full", amount: 1_000_000}, 1_000)

    stop_supervised!({Ledger, name})

    assert {:error, {:accounting_unavailable, "cost", :budget_unavailable}} =
             Budget.balance(budget, [])

    assert {:error, {:unsupported, :budget_balance}} = Budget.balance(budget(), [])
  end

  test "settlement telemetry reports known cents and leaves unknown charges absent" do
    name = __MODULE__.TelemetryLedger

    start_supervised!(
      {Ledger, name: name, limit_cents: 10, window_ms: :timer.hours(24), thresholds: [10]}
    )

    budget = Budget.new(adapter: {Ledger, name}, reservation_cents: 2)
    ref = make_ref()
    settlement = [:exagent, :usage_limits, :budget, :settlement]
    threshold = [:exagent, :usage_limits, :budget, :threshold]

    :ok =
      :telemetry.attach_many(
        ref,
        [settlement, threshold],
        &__MODULE__.record_budget/4,
        {self(), name}
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    for usage <- [
          Usage.with_estimated_cost(nil, 1),
          Usage.with_estimated_cost(nil, {:partial, 3}),
          :unknown
        ] do
      agent =
        ExAgent.new(
          name: "budget telemetry",
          model: %Test{model_name: "metered", usage: usage},
          spend_budget: budget
        )

      assert {:ok, %{request_count: 1}} = ExAgent.run(agent, "prompt")
    end

    labels = %{"agent" => "budget telemetry", "kind" => "model", "model" => "metered"}

    assert_received {^settlement, %{count: 1, reservation_cents: 2, charged_cents: 1},
                     %{coverage: :available, outcome: :priced, source: :runtime, labels: ^labels}}

    assert_received {^settlement, %{count: 1, reservation_cents: 2, subtotal_cents: 3} = partial,
                     %{coverage: :partial, outcome: :held}}

    refute Map.has_key?(partial, :charged_cents)

    assert_received {^settlement, %{count: 1, reservation_cents: 2} = unknown,
                     %{coverage: :unavailable, outcome: :held, reservation_id: id}}

    refute Map.has_key?(unknown, :charged_cents)
    refute Map.has_key?(unknown, :subtotal_cents)

    assert_receive {^threshold, %{count: 1, charged_cents: 1, limit_cents: 10},
                    %{account: ^name, threshold: 10}}

    assert :ok = Budget.reconcile(budget, id, 1)
    assert {:ok, %{charged_cents: 2, held_cents: 3, partial?: true}} = Budget.balance(budget, [])
    refute_receive {^threshold, _, _}
  end

  test "TestModel complete estimates settle the development budget per response" do
    name = __MODULE__.TestModelLedger
    start_supervised!({Ledger, name: name, limit_cents: 10, window_ms: :timer.hours(24)})
    budget = Budget.new(adapter: {Ledger, name}, reservation_cents: 2)
    usage = Usage.with_estimated_cost(nil, 1)

    response =
      Message.new_response([%Message.Part.Text{content: "Ready"}], finish_reason: :stop)

    models = [
      %Test{label: "Ready", usage: usage},
      %Test{script: [%{response | usage: usage}]}
    ]

    for {model, charge} <- Enum.with_index(models, 1) do
      assert {:ok, %{output: "Ready", usage: observed_usage}} =
               ExAgent.run(agent(budget, model), "Start")

      assert %{"quality" => "estimated", "cents" => 1} = observed_usage.accounting["cost"]

      assert {:ok, %{charged_cents: ^charge, held_cents: 0, partial?: false}} =
               Budget.balance(budget, [])
    end

    model = %Test{usage: usage, script: [response]}
    assert {:ok, %{output: "Ready"}} = ExAgent.run(agent(budget, model), "Start")

    assert {:ok, %{charged_cents: 2, held_cents: 2, partial?: true}} = Budget.balance(budget, [])
  end

  def record_budget(
        event,
        measurements,
        %{labels: %{"agent" => "budget telemetry"}} = meta,
        {owner, _}
      ) do
    send(owner, {event, measurements, meta})
  end

  def record_budget(event, measurements, %{account: name} = meta, {owner, name}) do
    send(owner, {event, measurements, meta})
  end

  def record_budget(_event, _measurements, _meta, _context), do: :ok

  for stream? <- [false, true] do
    @stream stream?

    test "a tool settles qualified prices and retains unknown holds, stream=#{stream?}" do
      budget = Budget.new(adapter: {Adapter, %{owner: self()}}, reservation_cents: 0.02)
      call = tool_call("metered")
      tool = priced_tool("metered", self(), Usage.with_estimated_cost(nil, 0.125))
      unknown = priced_tool("unknown", self(), nil)
      model = %Test{script: [call, tool_call("unknown"), response(0)]}
      agent = ExAgent.new(model: model, tools: [tool, unknown], spend_budget: budget)

      if @stream do
        assert {:result, %{output: "answer"}} = Enum.at(ExAgent.run_stream(agent, "prompt"), -1)
      else
        assert {:ok, %{output: "answer"}} = ExAgent.run(agent, "prompt")
      end

      assert_received {:reserve, _, %{id: priced, amount: 500_000}, _}
      assert_received {:tool_called, "metered"}
      assert_received {:settle, ^priced, {:priced, 125_000}}
      assert_received {:reserve, _, %{id: unpriced, amount: 500_000}, _}
      assert_received {:tool_called, "unknown"}
      refute_received {:settle, ^unpriced, _}
    end
  end

  test "a priced C7 tool is refused before its intent and callable" do
    {store, continuation} = continuation()
    attempts = :atomics.new(1, [])

    reserve = fn ->
      if :atomics.add_get(attempts, 1, 1) == 1, do: :ok, else: {:deny, :unknown}
    end

    budget =
      Budget.new(adapter: {Adapter, %{owner: self(), reserve: reserve}}, reservation_cents: 0.02)

    model = %Test{script: [tool_call("metered"), response(0)]}
    tool = priced_tool("metered", self(), nil)
    agent = ExAgent.new(model: model, tools: [tool], spend_budget: budget)

    assert {:error,
            %RunError{reason: {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, :unknown}}}} =
             ExAgent.run(agent, "prompt", continuation: continuation)

    assert_received {:reserve, _, %{amount: 500_000}, _}
    refute_received {:tool_called, "metered"}

    assert {:ok, %{effects: effects, record: record}} =
             Continuation.get(store, continuation.id, diagnostics: true)

    assert [%{status: :not_executed, idempotency_key: nil, effect_id: id}] =
             Enum.filter(effects, &(&1.kind == :tool))

    assert get_in(record, ["execution", "effects", id, "intent", "payload", "phase"]) ==
             "pre_dispatch"
  end

  test "an approved C7 tool reserves only when the host resumes it" do
    {store, config} = continuation()

    tool = %{
      priced_tool("metered", self(), Usage.with_estimated_cost(nil, 0))
      | requires_approval: true
    }

    model = %Test{script: [tool_call("metered"), response(0)]}
    agent = ExAgent.new(model: model, tools: [tool], spend_budget: budget())

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "prompt", continuation: config)
    assert_received {:reserve, _, %{amount: 20_000}, _}
    refute_received {:reserve, _, _, _}
    refute_received {:tool_called, "metered"}
    assert {:ok, [pending]} = Continuation.pending(store, config.id)

    assert {:ok, %{continuation: ready}} =
             Continuation.decide(store, pending, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "human"} end
             )

    assert {:ok, %{output: "answer"}} = ExAgent.resume(agent, ready, continuation: config)
    assert_received {:reserve, _, %{id: id, amount: 500_000}, _}
    assert_received {:settle, ^id, {:priced, 0}}
    assert_received {:tool_called, "metered"}
    refute_received {:tool_called, "metered"}
  end

  test "fractional cents round up once at reservation and reconciliation" do
    opts = [adapter: {Adapter, %{owner: self()}}, reservation_cents: 0.00006000001]
    budget = Budget.new(opts)
    agent = agent(budget, model(self(), :answer, response(0.00006)))

    assert {:ok, %{output: "answer"}} = ExAgent.run(agent, "prompt")
    assert_received {:reserve, _, %{id: id, amount: 61}, _}
    assert_received {:settle, ^id, {:priced, 60}}

    assert :ok = Budget.reconcile(budget, "ledger-id", 0.00006000001)
    assert_received {:settle, "ledger-id", {:priced, 61}}
  end

  for workflow <- [Composition, Flow] do
    @workflow workflow

    test "#{inspect(workflow)} persists a priced refusal without dispatch" do
      {store, config} = continuation()
      attempts = :atomics.new(1, [])

      reserve = fn ->
        if :atomics.add_get(attempts, 1, 1) == 1, do: :ok, else: {:deny, 123}
      end

      tool = priced_tool("metered", self(), nil)
      model = %Test{script: [tool_call("metered"), response(0)]}
      agent = ExAgent.new(model: model, tools: [tool], spend_budget: budget(reserve: reserve))

      step =
        config
        |> Map.take([:definition, :policy, :model_ref, :model_codec])
        |> Map.merge(%{id: "step", agent: agent, output_ref: %{"id" => "text", "version" => "1"}})

      opts = [id: "priced-tools", version: "1", steps: [step]]
      opts = if @workflow == Flow, do: [kind: :parallel] ++ opts, else: opts
      workflow = @workflow.new(opts)
      root = Map.take(config, [:store, :id, :durability, :expires_at, :lease_ms, :policy])
      reason = {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, 123}}

      assert {:error, %RunError{reason: ^reason}} =
               @workflow.run(workflow, "prompt", continuation: root)

      assert_received {:reserve, _, %{amount: 500_000}, _}
      refute_received {:tool_called, "metered"}

      assert {:ok, %{effects: [%{kind: :model, status: :succeeded}], record: record}} =
               Continuation.get(store, config.id, diagnostics: true)

      [batch] = Map.values(get_in(record, ~w(execution progress runtime tool_batches)))
      call = batch["calls"]["metered"]
      assert call["state"] == "settled"
      assert call["source"] == %{"kind" => "host", "reason" => "admission_error"}
      assert call["control"]["error"]["details"] == %{"limit" => "budget_cents", "wait_ms" => 123}
    end
  end

  defp tool_call(name),
    do: {:tool_calls, [%ToolCall{tool_name: name, tool_call_id: name, args: %{}}]}

  defp priced_tool(name, owner, usage) do
    ExAgent.Tool.new(
      name: name,
      reservation_cents: 0.5,
      call: fn _, _ ->
        send(owner, {:tool_called, name})
        if usage, do: {:ok, "ok", usage}, else: {:ok, "ok"}
      end
    )
  end

  defmodule Choice do
    @behaviour Classifier
    defstruct [:owner, :outcome]

    @impl true
    def identity(_), do: {"test", "choice"}

    @impl true
    def classify(adapter, _input, _request) do
      send(adapter.owner, :classification_dispatched)
      adapter.outcome
    end
  end

  test "an inherited spend denial blocks a classifier guard before its request admission" do
    guard = Classifier.guardrail(choice(0.01), :input, "entry", allow: ["yes"])
    agent = %{agent(budget(reserve: fn -> {:deny, 200} end), %Test{}) | capabilities: [guard]}

    assert {:error,
            %RunError{
              reason:
                {:capability_failed, ExAgent.Guardrail, :input,
                 {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, 200}}},
              partial: %{request_count: 0}
            }} = ExAgent.run(agent, "input")

    assert_receive {:reserve, _, %{request_id: "classification_" <> _}, _}
    refute_received :classification_dispatched
  end

  test "an inherited classifier guard settles known spend and preserves an unpriced hold" do
    for {cents, settlement} <- [{0.01, {:priced, 10_000}}, {nil, nil}] do
      guard = Classifier.guardrail(choice(cents), :input, "entry", allow: ["yes"])
      agent = %{agent(budget(), %Test{script: [response(0)]}) | capabilities: [guard]}
      assert {:ok, %{request_count: 2}} = ExAgent.run(agent, "input")

      assert_receive {:reserve, _, %{id: id, request_id: "classification_" <> _}, _}
      assert_received :classification_dispatched

      if settlement do
        assert_received {:settle, ^id, ^settlement}
      else
        refute_received {:settle, ^id, _}
      end
    end
  end

  test "a classifier tool uses the durable parent's budget without a second logical request" do
    {_store, continuation} = continuation()
    tool = Classifier.tool(choice(0.01))

    call = %Message.Part.ToolCall{
      tool_call_id: "classify",
      tool_name: tool.name,
      args: %{text: "x"}
    }

    model = %Test{script: [{:tool_calls, [call]}, response(0)]}
    agent = %{agent(budget(), model) | tools: [tool]}

    assert {:ok, %{request_count: 2, tool_calls: 1}} =
             ExAgent.run(agent, "input", continuation: continuation)

    assert_receive {:reserve, _, %{id: id, request_id: "classification_" <> _}, _}
    assert_received :classification_dispatched
    assert_received {:settle, ^id, {:priced, 10_000}}
  end

  defp choice(cents) do
    result = %Classifier.Result{label: "yes", usage: usage(cents, true)}

    Classifier.new(
      adapter: %Choice{outcome: {:ok, result}, owner: self()},
      labels: %{
        "yes" => "Accept",
        "no" => "Reject"
      }
    )
  end

  test "a refusal happens before the request count, provider call and C7 intent" do
    {store, continuation} = continuation()
    budget = budget(reserve: fn -> {:deny, 200} end)
    agent = agent(budget, model(self(), :blocked, "unexpected"))

    assert {:error,
            %RunError{
              reason: {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, 200}},
              partial: partial
            }} =
             ExAgent.run(agent, "prompt", continuation: continuation)

    assert partial.request_count == 0
    assert_receive {:reserve, _, %{amount: 20_000}, _}
    assert {:ok, %{effects: []}} = Continuation.get(store, continuation.id)
    refute_received {:provider, :blocked}
  end

  test "an unacknowledged reservation never authorizes an intent" do
    {store, continuation} = continuation()
    budget = budget(timeout: 100, reserve: fn -> Process.sleep(:infinity) end)
    agent = agent(budget, model(self(), :blocked, "unexpected"))

    assert {:error,
            %RunError{
              reason: {:accounting_unavailable, "cost", :budget_unavailable},
              partial: partial
            }} =
             ExAgent.run(agent, "prompt", continuation: continuation, stream_text: true)

    assert partial.request_count == 0
    assert_receive {:reserve, worker, _, timeout}
    assert timeout in 1..100
    refute Process.alive?(worker)
    assert {:ok, %{effects: []}} = Continuation.get(store, continuation.id)
    refute_received {:provider, :blocked}
  end

  test "buffered and streamed terminals settle a qualified total, including zero" do
    budget = budget()

    for {stream?, cents, amount} <- [{false, 0, 0}, {true, 0.125, 125_000}] do
      agent = agent(budget, model(self(), :answer, response(cents)))

      if stream? do
        assert {:result, %{output: "answer"}} = Enum.at(ExAgent.run_stream(agent, "prompt"), -1)
      else
        assert {:ok, %{output: "answer"}} = ExAgent.run(agent, "prompt")
      end

      assert_receive {:reserve, _, %{id: id, request_id: request_id}, _}
      assert is_binary(request_id)
      assert_received {:provider, :answer}
      assert_received {:settle, ^id, {:priced, ^amount}}
    end
  end

  test "unknown usage retains the full reservation and a subtotal cannot refund it" do
    for {usage, expected} <- [{nil, :unknown}, {usage(0.125, false), {:partial, 125_000}}] do
      response = %Message.Response{
        parts: [%Message.Part.Text{content: "answer"}],
        finish_reason: :stop,
        usage: usage
      }

      assert {:ok, _} = ExAgent.run(agent(budget(), model(self(), :answer, response)), "prompt")
      assert_receive {:reserve, _, %{id: id}, _}

      case expected do
        :unknown -> refute_received {:settle, ^id, _}
        _ -> assert_received {:settle, ^id, ^expected}
      end
    end
  end

  test "a stream terminal that omits an earlier price settles only a subtotal" do
    terminal = %{response(0) | usage: Usage.qualify(nil)}
    script = Test.stream([{:usage, usage(0.125, true)}], {:finish, terminal})
    agent = agent(budget(), model(self(), :answer, script))

    assert {:result, %{output: "answer"}} = Enum.at(ExAgent.run_stream(agent, "prompt"), -1)
    assert_received {:reserve, _, %{id: id}, _}
    assert_received {:settle, ^id, {:partial, 125_000}}
    refute_received {:settle, ^id, {:priced, _}}
  end

  test "an unconfirmed settlement retries the same price and reservation ID" do
    attempts = :atomics.new(1, [])

    ack = fn ->
      if :atomics.add_get(attempts, 1, 1) == 1, do: {:error, :result_unconfirmed}, else: :ok
    end

    agent = agent(budget(settle: ack), model(self(), :answer, response(0)))
    assert {:ok, %{output: "answer"}} = ExAgent.run(agent, "prompt")
    assert_received {:reserve, _, %{id: id}, _}
    assert_received {:settle, ^id, {:priced, 0}}
    assert_receive {:settle, ^id, {:priced, 0}}
    assert_received {:provider, :answer}
    refute_received {:provider, :answer}
  end

  test "Fallback reserves each physical candidate and preserves a single logical admission" do
    error = %ExAgent.RequestError{provider: :test, status: 503, reason: :temporary}
    first = %{model(self(), :first, Test.stream([], {:error, error})) | model_name: "primary"}
    second = %{model(self(), :second, response(0.01)) | model_name: "recovery"}
    fallback = Fallback.new(models: [first, second], max_retries: 0)

    assert {:ok, %{output: "answer", request_count: 1}} =
             ExAgent.run(agent(budget(), fallback), "prompt", stream_text: true)

    assert_received {:reserve, _,
                     %{id: first_id, request_id: request_id, labels: %{"model" => "primary"}}, _}

    assert_received {:provider, :first}

    assert_received {:reserve, _,
                     %{id: second_id, request_id: ^request_id, labels: %{"model" => "recovery"}},
                     _}

    assert_received {:provider, :second}
    assert_received {:settle, ^second_id, {:priced, 10_000}}
    refute_received {:settle, ^first_id, _}
    assert first_id != second_id
  end

  test "a Fallback refusal after the first model call preserves the logical count" do
    error = %ExAgent.RequestError{provider: :test, status: 503, reason: :temporary}
    first = model(self(), :first, Test.stream([], {:error, error}))
    second = model(self(), :second, response(0.01))

    fallback =
      Fallback.new(models: [first, second], max_retries: 0, fallback_on_quota_denial: true)

    for stream? <- [false, true] do
      attempts = :atomics.new(1, [])

      reserve = fn ->
        if :atomics.add_get(attempts, 1, 1) == 1, do: :ok, else: {:deny, 200}
      end

      assert {:error,
              %RunError{
                reason: {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, 200}},
                partial: %{request_count: 1}
              }} =
               ExAgent.run(agent(budget(reserve: reserve), fallback), "prompt",
                 stream_text: stream?
               )

      assert_received {:reserve, _, %{id: first_id, request_id: request}, _}
      assert_received {:provider, :first}
      assert_received {:reserve, _, %{id: second_id, request_id: ^request}, _}
      assert first_id != second_id
      refute_received {:provider, :second}
      refute_received {:settle, _, _}
    end
  end

  test "a failed C7 checkpoint releases its unused reservation" do
    {_store, config} = continuation()
    reserve = fn -> GenServer.stop(__MODULE__.Store) end
    agent = agent(budget(reserve: reserve), model(self(), :blocked, "unexpected"))
    assert {:error, %RunError{}} = ExAgent.run(agent, "prompt", continuation: config)
    assert_received {:reserve, _, %{id: id}, _}
    assert_receive {:settle, ^id, :unused}
    refute_received {:provider, :blocked}
  end

  test "a child inherits the parent's spend account even when it declares another budget" do
    attempts = :atomics.new(1, [])

    parent_budget =
      budget(
        reserve: fn ->
          if :atomics.add_get(attempts, 1, 1) == 1, do: :ok, else: {:deny, :unknown}
        end
      )

    owner = self()
    child = agent(budget(), model(owner, :child, "unexpected"))

    validator = fn _output, context ->
      send(owner, {:child, ExAgent.run_child(context, child, "child")})
      :ok
    end

    parent =
      ExAgent.new(
        model: model(owner, :parent, "answer"),
        spend_budget: parent_budget,
        output_validators: [validator]
      )

    assert {:ok, %{output: "answer"}} = ExAgent.run(parent, "parent")

    assert_received {:child,
                     {:error,
                      %RunError{
                        reason:
                          {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, :unknown}}
                      }}}

    refute_received {:provider, :child}
    assert :atomics.get(attempts, 1) == 2
  end

  test "an approved C7 continuation reserves a fresh attempt on resume" do
    {store, config} = continuation()

    tool =
      ExAgent.Tool.new(
        name: "record",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object", "properties" => %{}},
        call: fn _ -> "recorded" end
      )

    call = %Message.Part.ToolCall{tool_name: tool.name, args: %{}, tool_call_id: "record"}

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}, response(0)]},
        tools: [tool],
        spend_budget: budget()
      )

    opts = [continuation: config, permissions: ExAgent.Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused, request_count: 1}} = ExAgent.run(agent, "record", opts)
    assert_received {:reserve, _, %{id: first, request_id: first_request}, _}
    refute_received {:settle, ^first, _}
    assert {:ok, [approval]} = Continuation.pending(store, config.id)

    assert {:ok, approved} =
             Continuation.decide(store, approval, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "host"} end
             )

    assert {:result, %{output: "answer", request_count: 2, tool_calls: 1}} =
             Enum.at(ExAgent.resume_stream(agent, approved.continuation, opts), -1)

    assert_received {:reserve, _, %{id: second, request_id: second_request}, _}
    assert first_request != second_request
    assert first != second
    assert_received {:settle, ^second, {:priced, 0}}
    refute_received {:settle, ^first, _}
  end

  test "a C7 output review uses the parent's budget" do
    {_store, config} = continuation()
    attempts = :atomics.new(1, [])

    reserve = fn ->
      if :atomics.add_get(attempts, 1, 1) == 2, do: {:deny, :unknown}, else: :ok
    end

    review =
      ExAgent.Judge.output_validator(
        model: model(self(), :review, "PASS"),
        criteria: "Answer the question."
      )

    agent =
      ExAgent.new(
        model: "test",
        spend_budget: budget(reserve: reserve),
        output_validators: [review]
      )

    assert {:error, %RunError{reason: reason}} =
             ExAgent.run(agent, "question", continuation: config)

    assert reason ==
             {:output_validation_failed,
              {:judge_failed, {:usage_limit_exceeded, :budget_cents, {:retry_after_ms, :unknown}}}}

    assert :atomics.get(attempts, 1) == 2
    refute_received {:provider, :review}
  end

  test "a spend policy mismatch cannot be accepted as a reviewer outage" do
    attempts = :atomics.new(1, [])

    reserve = fn ->
      if :atomics.add_get(attempts, 1, 1) == 1,
        do: :ok,
        else: {:error, :spend_budget_policy_mismatch}
    end

    review =
      ExAgent.Judge.output_validator(
        model: model(self(), :review, "PASS"),
        criteria: "Verify the answer.",
        on_error: :accept
      )

    agent =
      ExAgent.new(
        model: "test",
        spend_budget: budget(reserve: reserve),
        output_validators: [review]
      )

    assert {:error,
            %RunError{
              reason: {:output_validation_failed, {:judge_failed, :spend_budget_policy_mismatch}},
              partial: %{output: nil, request_count: 1}
            }} = ExAgent.run(agent, "go")

    refute_received {:provider, :review}
  end

  test "a C7 advisor consultation uses the parent's budget" do
    {_store, config} = continuation()
    attempts = :atomics.new(1, [])

    reserve = fn ->
      if :atomics.add_get(attempts, 1, 1) == 2, do: {:deny, :unknown}, else: :ok
    end

    advisor = ExAgent.Tool.Advisor.new(model: model(self(), :advisor, "advice"))

    call = %Message.Part.ToolCall{
      tool_name: advisor.name,
      args: %{"question" => "What should I report?"},
      tool_call_id: "consultation"
    }

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}, "answer"]},
        spend_budget: budget(reserve: reserve),
        tools: [advisor]
      )

    assert {:ok, %{output: "answer", request_count: 2}} =
             ExAgent.run(agent, "question", continuation: config)

    assert :atomics.get(attempts, 1) == 3
    refute_received {:provider, :advisor}
  end

  defp budget(opts \\ []) do
    {timeout, opts} = Keyword.pop(opts, :timeout, 1_000)

    Budget.new(
      adapter: {Adapter, Map.new([owner: self()] ++ opts)},
      reservation_cents: 0.02,
      timeout: timeout
    )
  end

  defp agent(budget, model), do: ExAgent.new(model: model, spend_budget: budget)

  defp model(owner, name, value) do
    %Test{
      script: [
        fn _, _ ->
          send(owner, {:provider, name})
          value
        end
      ]
    }
  end

  defp response(cents),
    do:
      Message.new_response([%Message.Part.Text{content: "answer"}],
        finish_reason: :stop,
        usage: usage(cents, true)
      )

  defp usage(cents, complete?), do: Usage.with_cost(nil, cents, "req_llm", complete?)

  defp continuation do
    start_supervised!({Store.ETS, name: __MODULE__.Store}, restart: :temporary)
    store = Store.scoped({Store.ETS, __MODULE__.Store}, "spend-budget")

    config = %{
      store: store,
      id: Run.new_id("budget_test"),
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "budget-test", "version" => "1"},
      policy: %{"id" => "budget-test", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    {store, config}
  end
end
