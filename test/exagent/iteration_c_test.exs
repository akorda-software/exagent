defmodule ExAgent.IterationCTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Model, Tool, UsageLimits}
  alias ExAgent.Message.Part

  # A capability that keeps only the last N messages sent to the model
  # (history processor — the canonical capability use case).
  defmodule HistoryWindow do
    use ExAgent.Capability
    defstruct [:n]

    @impl true
    def before_model_request(%__MODULE__{n: n}, req, _ctx),
      do: {:ok, %{req | messages: Enum.take(req.history, -n)}}
  end

  # A capability that collects tool results into a target process.
  defmodule ToolSpy do
    use ExAgent.Capability
    defstruct [:to]

    @impl true
    def after_tool_call(%__MODULE__{to: to}, part, tool_call, _ctx) do
      send(to, {:tool_result, tool_call.tool_name, {:ok, part}})
      {:ok, part}
    end
  end

  describe "UsageLimits" do
    test "check_before_request returns :ok under the limits" do
      limits = %UsageLimits{request_limit: 5, total_tokens_limit: 1000}
      usage = %ExAgent.Message.Usage{input_tokens: 10, output_tokens: 5}

      assert :ok = UsageLimits.check_before_request(limits, usage, 1)
    end

    test "checks an accumulated cost quote with the configured accounting policy" do
      usage = %ExAgent.Message.Usage{input_tokens: 8, output_tokens: 2}
      price = ExAgent.CostGuard.estimator(%{input_per_1k_cents: 1_000})
      partial = price.(usage)
      estimated = %UsageLimits{accounting: :estimated, request_limit: 2, max_budget_cents: 9}
      strict = %{estimated | accounting: :strict}

      assert :ok = UsageLimits.check_before_request(estimated, usage, 1, partial)
      assert :ok = UsageLimits.check_before_request(estimated, usage, 1, {:partial, 0})
      assert :ok = UsageLimits.check_before_request(estimated, usage, 1, :unknown)

      assert {:error, {:usage_limit_exceeded, :budget_cents, 8.0}} =
               UsageLimits.check_before_request(
                 %{estimated | max_budget_cents: 8},
                 usage,
                 1,
                 partial
               )

      assert {:error, {:usage_limit_exceeded, :request_limit, 2}} =
               UsageLimits.check_before_request(estimated, usage, 2, partial)

      for quote <- [partial, :unknown, nil] do
        assert {:error, :cost_unknown} = UsageLimits.check_before_request(strict, usage, 2, quote)
      end

      for quote <- [-1, {:partial, -1}, {:partial, "8"}, {:ok, 8}, {:error, :unpriced}] do
        assert {:error, :invalid_cost_estimate} =
                 UsageLimits.check_before_request(estimated, usage, 2, quote)
      end
    end

    test "detects each kind of exceeded limit" do
      usage = %ExAgent.Message.Usage{input_tokens: 50, output_tokens: 30}

      assert {:error, {:usage_limit_exceeded, :request_limit, 3}} =
               UsageLimits.check_before_request(%UsageLimits{request_limit: 3}, usage, 3)

      assert {:error, {:usage_limit_exceeded, :total_tokens, 80}} =
               UsageLimits.check_before_request(%UsageLimits{total_tokens_limit: 80}, usage, 0)

      assert {:error, {:usage_limit_exceeded, :input_tokens, 50}} =
               UsageLimits.check_before_request(%UsageLimits{input_tokens_limit: 50}, usage, 0)
    end

    test "a looping run is stopped by request_limit" do
      call = %Part.ToolCall{tool_name: "noop", args: %{}}

      noop =
        Tool.new(
          name: "noop",
          description: "noop",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn _ -> {:ok, "x"} end
        )

      # model keeps calling the tool forever
      model = %ExAgent.Models.Test{
        script: [{:tool_calls, [call]}, {:tool_calls, [call]}, {:tool_calls, [call]}]
      }

      agent =
        ExAgent.new(model: model, tools: [noop], usage_limits: %UsageLimits{request_limit: 2})

      assert {:error, %ExAgent.RunError{reason: {:usage_limit_exceeded, :request_limit, 2}}} =
               ExAgent.run(agent, "x")
    end
  end

  describe "ModelProfile" do
    test "TestModel returns a permissive default profile" do
      assert %ExAgent.ModelProfile{supports_tools: true} =
               Model.profile(%ExAgent.Models.Test{})
    end

    test "reasoning mode is resolved from catalogue capabilities, not provider name" do
      for provider <- [:anthropic, :openai] do
        model = ExAgent.Models.ReqLLM.new(model: %{provider: provider, id: "x"})
        assert model.reasoning_mode == :disabled
      end

      # A text profile sends no reasoning control: the mode is the catalogue's.
      reasoning = %{provider: :openai, id: "x", capabilities: %{reasoning: %{enabled: true}}}
      assert ExAgent.Models.ReqLLM.new(model: reasoning).reasoning_mode == :enabled

      assert_raise ArgumentError, ~r/cannot turn reasoning off/, fn ->
        ExAgent.Models.ReqLLM.new(model: reasoning, reasoning_mode: :disabled)
      end
    end

    test "native JSON-schema output stays closed until R2.3 qualification" do
      for provider <- [:openai, :anthropic] do
        model = ExAgent.Models.ReqLLM.new(model: %{provider: provider, id: "x"})
        refute Model.profile(model).supports_json_schema_output
      end
    end
  end

  describe "Capabilities / hooks" do
    test "before_model_request can shrink the messages sent to the model" do
      parent = self()

      script = fn messages, _params ->
        send(parent, {:seen, messages})
        "done"
      end

      model = %ExAgent.Models.Test{script: [script]}

      history =
        Enum.map(1..5, fn i ->
          ExAgent.Message.new_request([%Part.User{content: "m#{i}"}])
        end)

      agent =
        ExAgent.new(
          model: model,
          capabilities: [%HistoryWindow{n: 2}]
        )

      assert {:ok, %{output: "done", messages: all}} =
               ExAgent.run(agent, "go", message_history: history)

      expected = Enum.slice(all, 4, 2)
      assert_received {:seen, ^expected}

      assert [
               %ExAgent.Message.Request{parts: [%Part.User{content: "m5"}]},
               %ExAgent.Message.Request{parts: [%Part.User{content: "go"}]}
             ] = expected

      assert Enum.take(all, 5) === history
    end

    test "after_tool_call observes tool results" do
      add =
        Tool.new(
          name: "add",
          description: "add",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn %{"a" => a, "b" => b} -> {:ok, a + b} end
        )

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls, [%Part.ToolCall{tool_name: "add", args: %{"a" => 2, "b" => 3}}]},
          "done"
        ]
      }

      agent = ExAgent.new(model: model, tools: [add], capabilities: [%ToolSpy{to: self()}])
      {:ok, _} = ExAgent.run(agent, "x")

      assert_received {:tool_result, "add", {:ok, %Part.ToolReturn{content: 5}}}
    end

    test "a module capability via `use ExAgent.Capability` is a no-op until overridden" do
      defmodule NoOpCap do
        use ExAgent.Capability
      end

      model = %ExAgent.Models.Test{label: "ok"}
      agent = ExAgent.new(model: model, capabilities: [NoOpCap])
      assert {:ok, %{output: "ok"}} = ExAgent.run(agent, "x")
    end
  end
end
