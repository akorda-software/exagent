defmodule ExAgent.UsageLimits.WrapUpTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Message, Result, Store, Tool, UsageLimits}
  alias ExAgent.Message.{Part, Request, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.UsageLimits.WrapUp

  test "the last admissible request wraps up without function tools in a run and a stream" do
    owner = self()

    for mode <- [:run, :run_stream] do
      agent = tool_agent(owner)
      limits = %UsageLimits{request_limit: 2}

      result =
        case mode do
          :run ->
            assert {:ok, result} = ExAgent.run(agent, "start", usage_limits: limits)
            result

          :run_stream ->
            stream = ExAgent.run_stream(agent, "start", usage_limits: limits)
            assert {:result, %Result{} = result} = Enum.at(stream, -1)
            result
        end

      assert %{output: "closing", request_count: 2} = result
      assert WrapUp.reason(result) == :request_limit
      assert_received :effect
      assert_received {:closing, []}
      refute_received :effect
    end
  end

  test "token and cost thresholds use measured usage from the execution scope" do
    for {limits, reason} <- [
          {%UsageLimits{total_tokens_limit: 30, request_limit: 4, accounting: :estimated},
           :total_tokens},
          {%UsageLimits{max_budget_cents: 3, request_limit: 4, accounting: :estimated},
           :budget_cents}
        ] do
      assert {:ok, result} =
               ExAgent.run(tool_agent(self()), "start",
                 estimate_cost: fn usage -> (usage.input_tokens || 0) * 0.22 end,
                 usage_limits: limits
               )

      assert result.output == "closing"
      assert WrapUp.reason(result) == reason
      assert_received {:closing, []}
      assert_received :effect
    end
  end

  test "a deadline threshold still leaves only one closing request even when the model retries" do
    owner = self()

    model = %Test{
      script: [
        fn _, params ->
          send(owner, {:closing, params.function_tools})
          ""
        end,
        fn _, _ ->
          send(owner, :extra_request)
          "unexpected"
        end
      ]
    }

    cap = WrapUp.new(remaining_ms: 60_000)
    agent = ExAgent.new(model: model, capabilities: [cap], output_retries: 2)
    deadline = System.monotonic_time(:millisecond) + 15_000

    assert {:error, %{partial: %{request_count: 1}}} =
             ExAgent.run(agent, "start", deadline: deadline)

    assert_received {:closing, []}
    refute_received :extra_request
  end

  test "wrap-up cannot authorize a request at the hard limit" do
    owner = self()
    agent = tool_agent(owner)

    assert {:error, %{reason: {:usage_limit_exceeded, :requests, 0}}} =
             ExAgent.run(agent, "start", usage_limits: %UsageLimits{request_limit: 0})

    refute_received {:closing, _}
    refute_received :effect
  end

  test "the guide's two-request child margin lets the parent use the last request" do
    owner = self()
    lookup = Tool.new(name: "lookup", call: fn _, _ -> "found" end)

    child_request = fn _, params ->
      send(owner, {:child_tools, Enum.map(params.function_tools, & &1.name)})

      if params.function_tools == [],
        do: "child final",
        else:
          {:tool_calls, [%Part.ToolCall{tool_name: "lookup", tool_call_id: "lookup", args: %{}}]}
    end

    child =
      ExAgent.new(
        model: %Test{script: List.duplicate(child_request, 4)},
        tools: [lookup],
        capabilities: [WrapUp.new(remaining_requests: 2)]
      )

    delegate = ExAgent.Coordination.delegation_tool(child, name: "sub")
    call = %Part.ToolCall{tool_name: "sub", tool_call_id: "sub", args: %{"prompt" => "go"}}

    closing = fn _, params ->
      send(owner, {:parent_tools, params.function_tools})
      "parent final"
    end

    parent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}, closing]},
        tools: [delegate],
        capabilities: [WrapUp.new()]
      )

    assert {:ok, %{output: "parent final", request_count: 5} = result} =
             ExAgent.run(parent, "start", usage_limits: %UsageLimits{request_limit: 5})

    assert WrapUp.reason(result) == :request_limit
    assert_received {:child_tools, ["lookup"]}
    assert_received {:child_tools, ["lookup"]}
    assert_received {:child_tools, []}
    assert_received {:parent_tools, []}

    guide = File.read!(Path.expand("../../docs/guides/models-and-limits.md", __DIR__))
    assert guide =~ "WrapUp.new(remaining_requests: 2)"
  end

  test "the closing request follows a certified C7 approval and its projection is journaled" do
    config = continuation()
    agent = tool_agent(self(), requires_approval: true)
    authority = [actor: :host, authorize: fn :host, :approve, _ -> {:ok, "reviewer"} end]
    limits = %UsageLimits{request_limit: 2}

    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent, "start", continuation: config, usage_limits: limits)

    refute_received :effect
    assert {:ok, [request]} = Continuation.pending(config.store, config.id)

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(config.store, request, :approve, authority)

    assert {:ok, %{output: "closing", request_count: 2} = result} =
             ExAgent.resume(agent, reference, continuation: config)

    assert WrapUp.reason(result) == :request_limit
    assert_received :effect
    assert_received {:closing, []}
    refute_received :effect

    assert {:ok, %{record: record}} = Continuation.get(config.store, config.id, diagnostics: true)

    assert Enum.any?(record["execution"]["effects"], fn
             {_,
              %{
                "intent" => %{
                  "kind" => "model",
                  "payload" => %{"step" => 2, "request_data" => data}
                }
              }} ->
               data["tools"] == %{} and data["messages"] =~ "ExAgent wrap-up"

             _ ->
               false
           end)
  end

  test "a provider cannot call a function tool from a closing request" do
    owner = self()
    agent = tool_agent(owner)

    assert {:error, %{partial: %{request_count: 1}}} =
             ExAgent.run(agent, "start", usage_limits: %UsageLimits{request_limit: 1})

    refute_received :effect
  end

  test "wrap-up keeps structured output tools and reports a content-free trigger" do
    owner = self()
    agent = tool_agent(owner)
    event = [:exagent, :usage_limits, :wrap_up]
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _, measurements, metadata, pid ->
          send(pid, {:wrap_up, measurements, metadata})
        end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    script = [
      fn _, params ->
        assert params.function_tools == []
        assert [%Tool{name: schema_tool}] = params.output_tools

        call = %Part.ToolCall{
          tool_name: schema_tool,
          tool_call_id: "final",
          args: %{"total" => 2}
        }

        {:tool_calls, [call]}
      end
    ]

    schema = %{
      "type" => "object",
      "properties" => %{"total" => %{"type" => "integer"}},
      "required" => ["total"]
    }

    agent =
      ExAgent.new(
        model: %{agent.model | script: script},
        tools: agent.tools,
        capabilities: agent.capabilities,
        output: schema
      )

    assert {:ok, %{output: %{"total" => 2}, run_id: run_id} = result} =
             ExAgent.run(agent, "Summarize", usage_limits: %UsageLimits{request_limit: 1})

    assert WrapUp.reason(result) == :request_limit
    assert_received {:wrap_up, %{count: 1}, %{run_id: ^run_id, reason: :request_limit} = metadata}
    assert map_size(metadata) == 2
    refute_received :effect
  end

  test "a reconciled closing request does not permit a new request after invalid output" do
    config = %{continuation() | lease_ms: 300}
    owner = self()
    agent = tool_agent(owner)
    [first, _] = agent.model.script

    script = [
      first,
      fn _messages, params ->
        send(owner, {:in_flight, self(), params.function_tools})

        receive do
          :release -> "closing"
        end
      end,
      fn _, _ ->
        send(owner, :extra_request)
        "unexpected"
      end
    ]

    agent = %{agent | model: %{agent.model | script: script}}
    limits = %UsageLimits{total_tokens_limit: 30, request_limit: 4, accounting: :estimated}

    {:ok, runner} =
      Task.start(fn ->
        ExAgent.run(agent, "start", continuation: config, usage_limits: limits)
      end)

    try do
      assert_receive {:in_flight, ^runner, []}, 2_000
      monitor = Process.monitor(runner)
      Process.exit(runner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}

      assert {:ok, %{record: running, lease_until: lease}} =
               Continuation.get(config.store, config.id, diagnostics: true)

      Process.sleep(max(lease - System.system_time(:millisecond) + 1, 0))

      # A renewal submitted before the owner died may commit after the read;
      # wait for that later horizon instead of racing the heartbeat.
      assert {:ok, %{record: recovered}} = recover_after_lease(config, running)

      assert {:ok, %{effects: effects}} = Continuation.get(config.store, config.id)

      assert %{effect_id: id} =
               Enum.find(effects, &(&1.kind == :model and &1.state == :uncertain))

      response =
        Message.new_response([%Part.Text{content: ""}],
          finish_reason: :stop,
          usage: %Usage{input_tokens: 1, output_tokens: 2}
        )

      opts = admin(recovered, "reconcile") ++ [agent: agent, continuation: config]

      assert {:ok, %{continuation: reference}} =
               Continuation.reconcile_model(
                 config.store,
                 config.id,
                 id,
                 %{response: response, model_data: %{"index" => 2}},
                 opts
               )

      assert {:error,
              %{
                reason: {:capability_failed, WrapUp, :before_model_request, :wrap_up_exhausted},
                partial: %{request_count: 2}
              }} = ExAgent.resume(agent, reference, continuation: config)

      assert_received :effect
      refute_received :effect
      refute_received :extra_request
    after
      if Process.alive?(runner), do: Process.exit(runner, :kill)
    end
  end

  defp admin(record, op) do
    [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: op,
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "operator"} end,
      diagnostics: true
    ]
  end

  defp tool_agent(owner, opts \\ []) do
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: %{}}

    tool =
      Tool.new(
        name: "lookup",
        takes_ctx: false,
        requires_approval: Keyword.get(opts, :requires_approval, false),
        call: fn _ ->
          send(owner, :effect)
          "found"
        end
      )

    model = %Test{
      usage: %Usage{input_tokens: 12, output_tokens: 8},
      script: [
        {:tool_calls, [call]},
        fn messages, params ->
          assert %Request{parts: [%Part.User{content: notice}]} = List.last(messages)
          assert notice =~ "final answer"
          send(owner, {:closing, params.function_tools})

          Message.new_response([%Part.Text{content: "closing"}],
            finish_reason: :stop,
            usage: %Usage{input_tokens: 1, output_tokens: 2}
          )
        end
      ]
    }

    cap = WrapUp.new(remaining_tokens: 10, remaining_budget_cents: 0.5)
    ExAgent.new(model: model, tools: [tool], capabilities: [cap])
  end

  defp continuation do
    table = __MODULE__.Snapshots
    start_supervised!({Store.ETS, name: table})

    %{
      store: Store.scoped({Store.ETS, table}, "wrap-up"),
      id: "wrap-up",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "wrap_test", "version" => "1"},
      policy: %{"id" => "wrap_test", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp recover_after_lease(config, running, attempts \\ 5) do
    case Continuation.recover(config.store, config.id, admin(running, "recover")) do
      {:error, :invalid_transition} when attempts > 0 ->
        {:ok, %{record: current, lease_until: lease}} =
          Continuation.get(config.store, config.id, diagnostics: true)

        Process.sleep(max(lease - System.system_time(:millisecond) + 1, 1))
        recover_after_lease(config, current, attempts - 1)

      result ->
        result
    end
  end
end
