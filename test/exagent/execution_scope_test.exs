defmodule ExAgent.ExecutionScopeTest do
  use ExUnit.Case, async: true

  alias ExAgent.{
    Coordination,
    CostGuard,
    ExecutionScope,
    Message,
    Permissions,
    RunError,
    Tool,
    UsageLimits
  }

  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Observability.OpenTelemetry

  defmodule Controlled do
    @behaviour ExAgent.Model
    defstruct [:owner, label: "controlled", wait: false, input: 7, output: 4, response: nil]
    def model_name(model), do: model.label
    def system(_), do: "test"

    def request(model, _, settings, _) do
      if model.owner,
        do: send(model.owner, {:model_started, model.label, self(), settings.timeout})

      if model.wait,
        do:
          (receive do
             :release -> :ok
           end)

      response =
        model.response ||
          %Response{
            finish_reason: :stop,
            parts: [%Part.Text{content: model.label}],
            usage: %Usage{input_tokens: model.input, output_tokens: model.output}
          }

      {:ok, response, model}
    end
  end

  test "two delegates compete atomically for the final request reservation" do
    owner = self()
    child = ExAgent.new(model: %Controlled{owner: owner, wait: true})
    parent = parent(child, ["a", "b"], usage_limits: %UsageLimits{request_limit: 2})
    task = Task.async(fn -> ExAgent.run(parent, "go") end)
    assert_receive {:model_started, "controlled", child_pid, _}, 1_000
    refute_receive {:model_started, _, _, _}
    send(child_pid, :release)
    assert {:error, %RunError{partial: result}} = Task.await(task)
    assert result.request_count == 2
    assert result.usage.input_tokens == 8
    assert result.usage.output_tokens == 6
    assert Enum.sort(Enum.map(returns(result), & &1.status)) == [:failed, :succeeded]
    refute_receive {:model_started, _, _, _}
  end

  test "parent request_limit one admits no delegated model even when the child raises its limit" do
    child =
      ExAgent.new(
        model: %Controlled{owner: self()},
        usage_limits: %UsageLimits{request_limit: 100}
      )

    agent = parent(child, ["delegate"], usage_limits: %UsageLimits{request_limit: 1})
    assert {:error, %RunError{partial: result}} = ExAgent.run(agent, "go")
    assert result.request_count == 1
    assert result.usage.input_tokens == 1
    refute_receive {:model_started, _, _, _}
  end

  test "reserved requests recheck the shared budget after observability and before model IO" do
    owner = self()
    waiting = ExAgent.new(model: %Controlled{owner: owner, label: "waiting", input: 2})
    charging = ExAgent.new(model: %Controlled{owner: owner, label: "charging", input: 8})

    observability =
      OpenTelemetry.new(
        content: true,
        redact: fn
          :input_messages, messages ->
            wait? =
              Enum.any?(
                messages,
                &match?(%{"role" => "user", "parts" => [%{"content" => "wait"}]}, &1)
              )

            # The run span sees the prompt first; the second sight is the
            # model request, after its reservation and before its IO.
            if wait? and Process.put(:wait_prompt_seen, true) do
              send(owner, {:before_waiting_dispatch, self()})
              receive do: (:dispatch -> :ok)
            end

            :drop

          _, _ ->
            :drop
        end
      )

    delegate =
      tool(
        "delegate",
        fn ctx, _ ->
          send(owner, {:delegate, self()})
          waiting_run = Task.async(fn -> ExAgent.run_child(ctx, waiting, "wait") end)
          receive do: (:charge -> :ok)
          {:ok, _} = ExAgent.run_child(ctx, charging, "charge")
          send(owner, :charge_accounted)
          send(owner, {:waiting_result, Task.await(waiting_run)})
          "done"
        end,
        true
      )

    for {limit, expected_input} <- [{8, 9}, {12, 11}] do
      agent =
        ExAgent.new(
          model: %TestModel{
            usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
            script: [{:tool_calls, [call("delegate")]}]
          },
          tools: [delegate],
          usage_limits: %UsageLimits{
            accounting: :estimated,
            request_limit: 3,
            input_tokens_limit: limit
          }
        )

      run = Task.async(fn -> ExAgent.run(agent, "go", observability: observability) end)
      assert_receive {:delegate, delegate_pid}, 1_000
      assert_receive {:before_waiting_dispatch, waiting_pid}, 1_000
      send(delegate_pid, :charge)
      assert_receive {:model_started, "charging", _, _}, 1_000
      assert_receive :charge_accounted, 1_000
      send(waiting_pid, :dispatch)

      assert {:error, %RunError{reason: {:usage_limit_exceeded, :requests, 3}, partial: root}} =
               Task.await(run)

      assert %{request_count: 3, usage: %Usage{input_tokens: ^expected_input}} = root

      if limit == 8 do
        assert_received {:waiting_result,
                         {:error,
                          %RunError{
                            reason: {:usage_limit_exceeded, :input_tokens, 9},
                            partial: %{request_count: 1, usage_status: :unknown}
                          }}}

        refute_received {:model_started, "waiting", _, _}
      else
        assert_received {:waiting_result, {:ok, %{output: "waiting", request_count: 1}}}
        assert_received {:model_started, "waiting", _, _}
      end

      refute_received {:model_started, _, _, _}
    end
  end

  test "atomic batch admission refuses all builders and effects when the batch cannot fit" do
    owner = self()

    builder = fn _, _ ->
      send(owner, :builder)
      ExAgent.new(model: "test")
    end

    agent = parent(builder, ["a", "b"], usage_limits: %UsageLimits{tool_calls_limit: 1})

    assert {:error, %RunError{reason: {:usage_limit_exceeded, :tool_calls, 2}, partial: result}} =
             ExAgent.run(agent, "go")

    refute_receive :builder
    assert Enum.map(returns(result), & &1.status) == [:not_executed, :not_executed]
    assert result.tool_calls == 0
  end

  test "ancestor tool budgets cover the child batch without preventing the last admitted parent tool" do
    owner = self()

    effect =
      tool("effect", fn _ ->
        send(owner, :effect)
        "done"
      end)

    child =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call("effect")]}, "done"]},
        tools: [effect],
        usage_limits: %UsageLimits{tool_calls_limit: 100}
      )

    agent = parent(child, ["delegate"], usage_limits: %UsageLimits{tool_calls_limit: 1})
    assert {:error, %RunError{partial: result}} = ExAgent.run(agent, "go")
    assert result.request_count == 2
    assert result.tool_calls == 1
    refute_receive :effect

    last_step =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call("effect")]}]},
        tools: [effect],
        usage_limits: %UsageLimits{request_limit: 1}
      )

    assert {:error, %RunError{reason: {:usage_limit_exceeded, :requests, 1}}} =
             ExAgent.run(last_step, "go")

    assert_receive :effect
  end

  test "a later callback cannot dispatch after a child exhausts the reserved batch's budget" do
    owner = self()
    child = ExAgent.new(model: %Controlled{input: 7})

    charge =
      tool(
        "charge",
        fn ctx, _ ->
          {:ok, %{usage: %Usage{input_tokens: 7}}} = ExAgent.run_child(ctx, child, "charge")
          "charged"
        end,
        true
      )

    write =
      tool("write", fn _ ->
        send(owner, :receipt)
        "written"
      end)

    agent =
      ExAgent.new(
        model: %TestModel{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 2},
          script: [{:tool_calls, [call("charge"), call("write")]}]
        },
        tools: [%{charge | concurrency: :exclusive}, write],
        usage_limits: %UsageLimits{input_tokens_limit: 5}
      )

    permissions = Permissions.new!(default: :allow, rules: [{"write", :ask}])

    approve = fn %Part.ToolCall{tool_name: "write"} ->
      send(owner, :write_approved)
      :approve
    end

    reason = {:usage_limit_exceeded, :input_tokens, 8}

    assert {:error, %RunError{reason: ^reason, partial: partial}} =
             ExAgent.run(agent, "go", permissions: permissions, approve: approve)

    assert %{request_count: 2, tool_calls: 2, usage: %Usage{input_tokens: 8}} = partial
    assert_received :write_approved
    refute_received :receipt

    assert [
             %Part.ToolReturn{tool_name: "charge", status: :succeeded, content: "charged"},
             %Part.ToolReturn{tool_name: "write", status: :not_executed, content: content}
           ] = returns(partial)

    assert content == inspect(reason)
  end

  test "an approval callback failure leaves the tool unexecuted" do
    owner = self()
    record = tool("record", fn _ -> send(owner, :effect) end)
    call = %{call("record") | tool_call_id: "call-1"}
    permissions = Permissions.new!(default: :ask)
    on_event = fn event -> send(owner, {:event, event.type}) end

    agent =
      ExAgent.new(model: %TestModel{script: [{:tool_calls, [call]}, "later"]}, tools: [record])

    for {approve, cause} <- [
          {fn _ -> raise "private approval failure" end,
           %RuntimeError{message: "private approval failure"}},
          {fn _ -> throw(:approval_failure) end, {:throw, :approval_failure}},
          {fn _ -> exit(:approval_failure) end, {:exit, :approval_failure}}
        ] do
      assert {:error,
              %RunError{
                reason: {:tool_approval_failed, "record", ^cause},
                partial: %{request_count: 1} = partial
              } = error} =
               ExAgent.run_internal(agent, "go",
                 permissions: permissions,
                 approve: approve,
                 on_event: on_event
               )

      assert [
               %Part.ToolReturn{
                 tool_call_id: "call-1",
                 status: :not_executed,
                 content: "The tool approval callback failed."
               }
             ] = returns(partial)

      refute RunError.unconfirmed_effect?(error)
      refute_received {:event, :tool_call_started}
      refute_received :effect
    end
  end

  test "allow on a delegated tool does not widen the authority of child operations" do
    owner = self()
    child = effect_child(owner)
    agent = parent(child, ["delegate"])
    policy = Permissions.new!(default: :deny, rules: [{"delegate", :allow}])
    assert {:ok, _} = ExAgent.run(agent, "go", permissions: policy)
    refute_receive :effect
  end

  test "invalid permission policies reject direct and delegated model requests" do
    owner = self()

    child = %{
      effect_child(owner)
      | model: %TestModel{
          script: [
            fn ->
              send(owner, :model_requested)
              {:tool_calls, [call("effect")]}
            end,
            "done"
          ]
        }
    }

    message = "invalid run option :permissions: expected an ExAgent.Permissions"

    for permissions <- [false, %{default: :deny}] do
      assert_raise ArgumentError, message, fn ->
        ExAgent.run(child, "go", permissions: permissions)
      end

      assert_raise ArgumentError, String.replace(message, "run", "delegation_tool"), fn ->
        parent(child, ["delegate"], [], permissions: permissions)
      end

      refute_received :model_requested
      refute_received :effect
    end
  end

  test "each ancestral ask requires its own approver and child callbacks cannot substitute" do
    owner = self()
    root_policy = Permissions.new!(rules: [{"effect", :ask}])
    child_policy = Permissions.new!(rules: [{"effect", :ask}])

    child_approve = fn _ ->
      send(owner, {:approved, :child})
      :approve
    end

    child = effect_child(owner)
    agent = parent(child, ["delegate"], [], permissions: child_policy, approve: child_approve)

    assert {:ok, _} = ExAgent.run(agent, "go", permissions: root_policy)
    refute_receive :effect
    refute_receive {:approved, :child}

    root_approve = fn call ->
      assert call.tool_name == "effect"
      send(owner, {:approved, :parent})
      :approve
    end

    assert {:ok, _} = ExAgent.run(agent, "go", permissions: root_policy, approve: root_approve)
    assert_receive {:approved, :parent}
    assert_receive {:approved, :child}
    assert_receive :effect
  end

  test "deny wins before any ancestor approval is requested" do
    owner = self()
    root_policy = Permissions.new!(rules: [{"effect", :ask}])
    child_policy = Permissions.new!(rules: [{"effect", :deny}])
    agent = parent(effect_child(owner), ["delegate"], [], permissions: child_policy)

    assert {:ok, _} =
             ExAgent.run(agent, "go",
               permissions: root_policy,
               approve: fn _ ->
                 send(owner, :asked)
                 :approve
               end
             )

    refute_receive :asked
    refute_receive :effect
  end

  test "grandparent usage includes every request once, with explicit tree identities" do
    owner = self()

    leaf =
      ExAgent.new(
        model: %TestModel{usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1}}
      )

    child = parent(leaf, ["leaf"])

    delegate =
      tool(
        "child",
        fn ctx, _ ->
          {:ok, result} = ExAgent.run_child(ctx, child, "go")

          send(owner, {:child_result, result})
          {:ok, result.output}
        end,
        true
      )

    root =
      ExAgent.new(
        model: %TestModel{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
          script: [{:tool_calls, [call("child")]}, "done"]
        },
        tools: [delegate]
      )

    assert {:ok, result} = ExAgent.run(root, "go")
    assert_receive {:child_result, child_result}
    assert result.request_count == 5
    assert result.usage.input_tokens == 5
    assert result.usage.output_tokens == 5
    assert child_result.request_count == 3
    assert child_result.root_run_id == result.run_id
    assert child_result.parent_run_id == result.run_id
    assert child_result.run_id not in [result.run_id, "ignored"]
  end

  test "failed child retains completed model usage without a second tool contribution" do
    child_model = %TestModel{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [{:tool_calls, [call("fail")]}]
    }

    child = ExAgent.new(model: child_model, tools: [tool("fail", fn _ -> {:error, :failed} end)])
    assert {:error, %RunError{partial: result}} = ExAgent.run(parent(child, ["delegate"]), "go")
    assert result.request_count == 2
    assert result.usage.input_tokens == 2
    assert result.usage.output_tokens == 2
    assert [%Part.ToolReturn{usage: nil, status: :failed}] = returns(result)
  end

  test "monetary budgets reject missing configuration preIO and actual estimator failures after the report" do
    model = %Controlled{owner: self()}
    agent = ExAgent.new(model: model, usage_limits: %UsageLimits{max_budget_cents: 10})

    assert {:error, %RunError{}} = ExAgent.run(agent, "go")

    assert_raise ArgumentError, ~r/option :estimate_cost: expected a function/, fn ->
      ExAgent.run(agent, "go", estimate_cost: :invalid)
    end

    refute_receive {:model_started, _, _, _}

    for estimator <- [fn _ -> -1 end, fn _ -> :unknown end, fn _ -> raise "bad estimator" end] do
      assert {:error, %RunError{partial: partial}} =
               ExAgent.run(agent, "go", estimate_cost: estimator)

      assert_receive {:model_started, _, _, _}
      assert partial.request_count == 1
      assert partial.cost_status == :unknown
    end
  end

  test "estimated budgets count a model's partial cost before dispatching tools" do
    owner = self()

    effect =
      tool("effect", fn _ ->
        send(owner, :effect)
        "done"
      end)

    unpriced = Usage.normalized(%{input_tokens: 2, output_tokens: 3})

    for stream? <- [false, true],
        {dollars, limit, blocked?} <- [{0.11, 10, true}, {0.11, 12, false}, {0, 10, false}] do
      priced = Usage.normalized(%{input_tokens: 2, output_tokens: 3, total_cost: dollars})

      first =
        Message.new_response([call("effect")],
          usage: Usage.add(priced, unpriced),
          finish_reason: :tool_calls
        )

      agent =
        ExAgent.new(
          model: %TestModel{script: [first, "done"]},
          tools: [effect],
          usage_limits: %UsageLimits{
            request_limit: 3,
            max_budget_cents: limit,
            accounting: :estimated
          }
        )

      outcome = ExAgent.run(agent, "go", stream_text: stream?)

      result =
        if blocked? do
          assert {:error,
                  %RunError{
                    reason: {:usage_limit_exceeded, :budget_cents, 11.0},
                    partial: partial
                  }} = outcome

          assert partial.request_count == 1
          refute_received :effect
          partial
        else
          assert {:ok, result} = outcome
          assert result.request_count == 2
          assert_received :effect
          result
        end

      assert result.cost_status == :unknown
      assert result.cost_cents == nil

      assert %{"availability" => "partial", "cents" => nil, "subtotal_cents" => subtotal} =
               result.usage.accounting["cost"]

      assert subtotal == dollars * 100
    end
  end

  test "legacy pricing cannot silently price a heterogeneous child using the parent rate" do
    child = ExAgent.new(model: %Controlled{owner: self()})
    agent = parent(child, ["delegate"], usage_limits: %UsageLimits{max_budget_cents: 100})

    assert {:error, %RunError{partial: result}} =
             ExAgent.run(agent, "go", estimate_cost: fn usage -> usage.input_tokens end)

    assert result.request_count == 1
    refute_receive {:model_started, _, _, _}

    price = fn model, usage ->
      if ExAgent.Model.model_name(model) == "controlled",
        do: usage.input_tokens * 2,
        else: usage.input_tokens
    end

    assert {:ok, result} = ExAgent.run(agent, "go", estimate_cost: price)
    assert_receive {:model_started, _, _, _}
    assert result.cost_cents == 16
    assert result.cost_status == :known
    assert result.request_count == 3
  end

  test "no estimator leaves cost unknown, not zero, and legacy tool usage is unpriced" do
    assert {:ok, result} = ExAgent.run(ExAgent.new(model: "test"), "go")
    assert result.cost_cents == nil
    assert result.cost_status == :unknown

    costly = tool("external", fn _ -> {:ok, "ok", %Usage{input_tokens: 9, output_tokens: 3}} end)

    agent =
      ExAgent.new(
        model: %TestModel{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
          script: [{:tool_calls, [call("external")]}, "done"]
        },
        tools: [costly]
      )

    assert {:ok, result} =
             ExAgent.run(agent, "go", estimate_cost: fn usage -> usage.input_tokens end)

    assert result.usage.input_tokens == 11
    assert result.cost_cents == nil
  end

  test "request snapshots/final and legacy contributions reconcile by identity" do
    model = %TestModel{}

    {:ok, scope} =
      ExecutionScope.start("root", model,
        estimate_cost: CostGuard.estimator(%{input_per_1k_cents: 1, output_per_1k_cents: 1})
      )

    on_exit(fn -> ExecutionScope.stop(scope) end)
    assert :ok = ExecutionScope.admit_request(scope, "request", model)
    assert :ok = ExecutionScope.record_usage(scope, "request", usage(1, 1))
    assert :ok = ExecutionScope.record_usage(scope, "request", usage(2, 3))
    assert :ok = ExecutionScope.record_usage(scope, "request", usage(5, 8), true)
    assert :ok = ExecutionScope.record_usage(scope, "request", usage(5, 8), true)

    assert {:error, :request_already_finalized} =
             ExecutionScope.record_usage(scope, "request", usage(6, 8), true)

    assert :ok = ExecutionScope.finish_request(scope, "request")
    assert {:ok, snapshot} = ExecutionScope.snapshot(scope)
    assert snapshot.request_count == 1
    assert {snapshot.usage.input_tokens, snapshot.usage.output_tokens} == {5, 8}
    assert snapshot.usage.accounting["quality"] == "reported"
    assert snapshot.usage.accounting["cost"]["quality"] == "estimated"
    assert_in_delta snapshot.cost_cents, 0.013, 0.0000001

    assert :ok = ExecutionScope.contribute(scope, "tool", usage(3, 4))
    assert :ok = ExecutionScope.contribute(scope, "tool", usage(3, 4))
    assert {:ok, snapshot} = ExecutionScope.snapshot(scope)
    assert {snapshot.usage.input_tokens, snapshot.usage.output_tokens} == {8, 12}
    assert snapshot.usage.accounting["cost"]["availability"] == "partial"
    assert snapshot.cost_cents == nil
  end

  test "incomplete failed requests retain known usage and do not refund request admission" do
    model = %TestModel{}

    {:ok, scope} =
      ExecutionScope.start("root", model, usage_limits: %UsageLimits{request_limit: 1})

    on_exit(fn -> ExecutionScope.stop(scope) end)
    assert :ok = ExecutionScope.admit_request(scope, "request", model)
    assert :ok = ExecutionScope.record_usage(scope, "request", usage(2, 1))
    assert :ok = ExecutionScope.record_usage(scope, "request", usage(nil, nil))
    assert :ok = ExecutionScope.record_usage(scope, "request", nil, false)
    assert :ok = ExecutionScope.finish_request(scope, "request")
    assert {:ok, snapshot} = ExecutionScope.snapshot(scope)
    assert {snapshot.usage.input_tokens, snapshot.usage.output_tokens} == {2, 1}
    assert snapshot.usage.accounting["availability"]["input"] != "available"
    assert snapshot.usage_status == :partial

    assert {:error, {:usage_limit_exceeded, :requests, 1}} =
             ExecutionScope.admit_request(scope, "again", model)
  end

  test "model concurrency is fail-fast and the parent slot is released before delegation" do
    model = %TestModel{}
    {:ok, scope} = ExecutionScope.start("root", model, max_concurrent_requests: 1)
    on_exit(fn -> ExecutionScope.stop(scope) end)
    assert :ok = ExecutionScope.admit_request(scope, "first", model)

    assert {:error, {:concurrency_limit_exceeded, 1}} =
             ExecutionScope.admit_request(scope, "second", model)

    assert :ok = ExecutionScope.finish_request(scope, "first")
    assert :ok = ExecutionScope.admit_request(scope, "second", model)

    assert {:ok, result} =
             ExAgent.run(parent(ExAgent.new(model: "test"), ["delegate"]), "go",
               max_concurrent_requests: 1
             )

    assert result.request_count == 3
  end

  test "local max_steps remains separate from aggregate request limits" do
    agent = parent(ExAgent.new(model: "test"), ["delegate"], max_steps: 1)

    assert {:error, %RunError{reason: {:max_steps_exceeded, 1}, partial: result}} =
             ExAgent.run(agent, "go")

    assert result.run_step == 1
    assert result.request_count == 2
  end

  test "deadlines can only shorten and expired runs make no model invocation" do
    deadline = System.monotonic_time(:millisecond) + 5_000
    model = %TestModel{}
    {:ok, scope} = ExecutionScope.start("root", model, deadline: deadline)
    on_exit(fn -> ExecutionScope.stop(scope) end)
    assert {:ok, child} = ExecutionScope.join(scope, "child", model, deadline: deadline + 50_000)
    assert child.deadline == deadline
    assert ExecutionScope.remaining_timeout(child, 100_000) <= 5_000
    agent = ExAgent.new(model: %Controlled{owner: self()})

    assert {:error, %RunError{reason: :deadline_exceeded}} =
             ExAgent.run(agent, "go", deadline: System.monotonic_time(:millisecond) - 1)

    refute_receive {:model_started, _, _, _}
  end

  test "native counter and concurrency constraints reject before model invocation" do
    model = %Controlled{owner: self()}

    for limits <- [
          %UsageLimits{request_limit: -1},
          %UsageLimits{tool_calls_limit: 1.5},
          %UsageLimits{max_budget_cents: -0.1}
        ] do
      assert_raise ArgumentError, ~r/^invalid ExAgent.new option :usage_limits/, fn ->
        ExAgent.new(model: model, usage_limits: limits)
      end
    end

    for opts <- [[max_concurrent_requests: 0], [deadline: "later"]] do
      assert_raise ArgumentError, ~r/^invalid run option/, fn ->
        ExAgent.run(ExAgent.new(model: model), "go", opts)
      end
    end

    refute_receive {:model_started, _, _, _}
  end

  test "fractional cent pricing preserves small operations and uses cents per thousand" do
    estimator = CostGuard.estimator(%{input_per_1k_cents: 250, output_per_1k_cents: 1000})
    assert estimator.(usage(1000, 0)) == 250
    assert estimator.(usage(1, 0)) == 0.25

    assert_in_delta Enum.sum(Enum.map(1..1000, fn _ -> estimator.(usage(1, 0)) end)),
                    250,
                    0.0000001

    assert CostGuard.estimator(%{}).(usage(1, 1)) == :unknown
    assert_raise ArgumentError, fn -> CostGuard.estimator(%{input_per_1k_cents: -1}) end
  end

  test "qualified counts still need to be nonnegative for flat pricing" do
    price = CostGuard.estimator(%{input_per_1k_cents: 250, output_per_1k_cents: 250})
    reported = Usage.qualify(usage(1, 1))
    assert price.(%{reported | input_tokens: -1}) == :unknown
    assert price.(%{reported | output_tokens: -1}) == :unknown
  end

  test "a pricing overflow keeps a subtotal and blocks tools over budget" do
    owner = self()
    tool = Tool.new(name: "effect", takes_ctx: false, call: fn _ -> send(owner, :effect) end)
    call = %Part.ToolCall{tool_name: "effect", tool_call_id: "wide", args: %{}}
    limits = %UsageLimits{accounting: :estimated, request_limit: 2, max_budget_cents: 1}
    estimate = CostGuard.estimator(%{input_per_1k_cents: 1.0e308, output_per_1k_cents: 1.0e308})

    for tokens <- [1, 1_000] do
      assert {:partial, price} = estimate.(usage(tokens, tokens))
      assert price > limits.max_budget_cents

      model = %TestModel{script: [{:tool_calls, [call]}, "done"], usage: usage(tokens, tokens)}
      agent = ExAgent.new(model: model, tools: [tool], usage_limits: limits)

      assert {:error,
              %RunError{
                reason: {:usage_limit_exceeded, :budget_cents, ^price},
                partial: %{request_count: 1, tool_calls: 0}
              }} = ExAgent.run(agent, "go", estimate_cost: estimate)

      refute_received :effect
    end
  end

  test "a flat tariff quotes the priced tokens when the other direction has no rate" do
    input = CostGuard.estimator(%{input_per_1k_cents: 250})
    output = CostGuard.estimator(%{output_per_1k_cents: 250})
    assert input.(usage(1, 2)) == {:partial, 0.25}
    assert output.(usage(1, 2)) == {:partial, 0.5}
    assert input.(usage(1, 0)) == 0.25
    assert input.(usage(0, 1)) == :unknown
    assert input.(usage(1, nil)) == :unknown
    assert CostGuard.estimator(%{output_per_1k_cents: 0}).(usage(1, 2)) == {:partial, 0.0}

    assert CostGuard.estimate(fn _, _ -> {:partial, -1} end, nil, usage(1, 2)) ==
             {:error, :invalid_cost_estimate}
  end

  test "a flat tariff rejects unknown fields when the estimator is built" do
    for pricing <- [
          %{input_per_1k_cents: 1_000, output_per_1k_cent: 1_000},
          %{"input_per_1k_cents" => 1_000},
          %{input_per_1k_cents: 1_000, output_per_1k_cents: 1_000, currency: "USD"}
        ] do
      assert_raise ArgumentError,
                   "pricing accepts only :input_per_1k_cents and :output_per_1k_cents",
                   fn ->
                     CostGuard.estimator(pricing)
                   end
    end
  end

  test "flat pricing preserves the coverage of accumulated and restored token counts" do
    price = CostGuard.estimator(%{input_per_1k_cents: 1_000, output_per_1k_cents: 500})
    strict = %UsageLimits{max_budget_cents: 10}
    full = Usage.qualify(usage(8, 2))
    legacy = Usage.from_map!(%{"input_tokens" => 8, "output_tokens" => 2})

    for {sample, expected} <- [
          {full, 9.0},
          {Usage.sum([usage(8, 1), usage(nil, 1)]), {:partial, 9.0}},
          {Usage.sum([usage(4, 2), usage(4, nil)]), {:partial, 9.0}},
          {Usage.partial(usage(0, 0)), {:partial, 0.0}},
          {usage(0, 0), 0.0},
          {put_in(full.accounting["availability"]["input"], "unavailable"), :unknown}
        ] do
      assert price.(sample) == expected
      decision = if is_number(expected), do: :ok, else: {:error, :cost_unknown}
      assert UsageLimits.check_before_request(strict, sample, 1, expected) == decision
    end

    assert price.(legacy) == :unknown

    assert {:error, {:accounting_unavailable, "cost", :unreported}} =
             UsageLimits.check_before_request(strict, legacy, 1, price.(legacy))
  end

  test "an incomplete price contributes to the monetary limit before tools run" do
    owner = self()

    tool =
      Tool.new(
        name: "effect",
        takes_ctx: false,
        call: fn _ ->
          send(owner, :effect)
          "ok"
        end
      )

    first = Message.new_response([call("effect")], usage: usage(8, 2), finish_reason: :tool_calls)

    last =
      Message.new_response([%Part.Text{content: "done"}],
        usage: usage(0, 0),
        finish_reason: :stop
      )

    price = CostGuard.estimator(%{input_per_1k_cents: 1_000})

    for {policy, cap, expected} <- [
          {:estimated, 8, {:usage_limit_exceeded, :budget_cents, 8.0}},
          {:strict, 9, :cost_unknown},
          {:estimated, 9, :ok}
        ] do
      agent =
        ExAgent.new(
          model: %TestModel{script: [first, last]},
          tools: [tool],
          usage_limits: %UsageLimits{accounting: policy, max_budget_cents: cap, request_limit: 2}
        )

      outcome = ExAgent.run(agent, "go", estimate_cost: price)

      result =
        case expected do
          :ok ->
            assert {:ok, %{output: "done", request_count: 2} = result} = outcome
            assert_received :effect
            result

          reason ->
            assert {:error, %RunError{reason: ^reason, partial: %{request_count: 1} = result}} =
                     outcome

            refute_received :effect
            result
        end

      assert result.cost_status == :unknown
      assert result.cost_cents == nil

      assert %{"availability" => "partial", "subtotal_cents" => 8.0} =
               result.usage.accounting["cost"]
    end
  end

  test "owner death closes the scope and cancels a blocked delegated model" do
    {run, scope, child} = blocked_tree(self())
    scope_monitor = Process.monitor(scope.pid)
    child_monitor = Process.monitor(child)
    Process.exit(run, :kill)
    assert_receive {:DOWN, ^scope_monitor, :process, _, _}, 1_000
    assert_receive {:DOWN, ^child_monitor, :process, _, _}, 1_000
  end

  test "scope loss cancels delegated work and the root returns a partial error" do
    {run, scope, child} = blocked_tree(self())
    child_monitor = Process.monitor(child)
    run_monitor = Process.monitor(run)
    Process.exit(scope.pid, :kill)
    assert_receive {:DOWN, ^child_monitor, :process, _, _}, 1_000
    assert_receive {:root_result, {:error, %RunError{}}}, 1_000
    assert_receive {:DOWN, ^run_monitor, :process, ^run, :normal}, 1_000
  end

  test "successful and failed root executions retire their ephemeral scopes" do
    owner = self()

    for fail? <- [false, true] do
      capture =
        tool(
          "capture",
          fn ctx, _ ->
            send(owner, {:scope, ctx.execution_scope})
            if fail?, do: {:error, :stop}, else: "ok"
          end,
          true
        )

      agent =
        ExAgent.new(
          model: %TestModel{script: [{:tool_calls, [call("capture")]}, "done"]},
          tools: [capture]
        )

      ExAgent.run(agent, "go")
      assert_receive {:scope, scope}
      refute Process.alive?(scope.pid)
      assert {:error, :execution_scope_closed} = ExecutionScope.check(scope)
    end
  end

  defp blocked_tree(owner) do
    child = ExAgent.new(model: %Controlled{owner: owner, wait: true})

    builder = fn ctx, _ ->
      send(owner, {:scope, ctx.execution_scope})
      child
    end

    agent = parent(builder, ["delegate"])
    run = spawn(fn -> send(owner, {:root_result, ExAgent.run(agent, "go")}) end)
    assert_receive {:scope, scope}, 1_000
    assert_receive {:model_started, _, child_pid, _}, 1_000
    {run, scope, child_pid}
  end

  defp effect_child(owner),
    do:
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call("effect")]}, "done"]},
        tools: [
          tool("effect", fn _ ->
            send(owner, :effect)
            "done"
          end)
        ]
      )

  defp parent(child, names, agent_opts \\ [], child_opts \\ []) do
    tools = Enum.map(names, &Coordination.delegation_tool(child, [name: &1] ++ child_opts))

    batch =
      Message.new_response(Enum.map(names, &call(&1, %{"prompt" => "child"})),
        finish_reason: :tool_calls,
        usage: usage(1, length(names))
      )

    model = %TestModel{script: [batch, "done"], usage: usage(1, 1)}

    ExAgent.new([model: model, tools: tools] ++ agent_opts)
  end

  defp call(name, args \\ %{}), do: %Part.ToolCall{tool_name: name, args: args}

  defp tool(name, callback, ctx? \\ false),
    do:
      Tool.new(
        name: name,
        takes_ctx: ctx?,
        parameters_json_schema: %{"type" => "object"},
        call: callback
      )

  defp returns(result),
    do: Enum.filter(Message.parts(result.messages), &match?(%Part.ToolReturn{}, &1))

  defp usage(input, output), do: %Usage{input_tokens: input, output_tokens: output}
end
