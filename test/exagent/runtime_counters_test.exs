defmodule ExAgent.RuntimeCountersTest do
  use ExUnit.Case, async: true
  alias ExAgent.Tool
  alias ExAgent.Message.Part

  # Counters, limits and retry budgets are not part of `ExAgent.ModelRequest`
  # or the response a hook sees: hooks can neither read nor replenish them.
  defmodule Change do
    use ExAgent.Capability
    defstruct []
    def before_model_request(_, req, ctx), do: change(:before, req, ctx)
    def after_model_request(_, response, _req, ctx), do: change(:after, response, ctx)

    defp change(hook, value, ctx) do
      if ctx.deps.hook == hook do
        send(ctx.deps.owner, {:confirmed, hook, value})
        ctx.deps.change.(value)
      else
        {:ok, value}
      end
    end
  end

  defmodule Observe do
    use ExAgent.Capability
    defstruct []
    def before_model_request(_, req, ctx), do: observe(:before, req, req, ctx)
    def after_model_request(_, response, req, ctx), do: observe(:after, response, req, ctx)

    defp observe(hook, value, req, ctx) do
      send(ctx.deps.owner, {:observed, hook, req.step, value})
      {:ok, value}
    end
  end

  defp call(id, mode) do
    {:tool_calls,
     [%Part.ToolCall{tool_name: "effect", tool_call_id: id, args: %{"mode" => mode}}]}
  end

  defp tool(max \\ 1) do
    owner = self()

    Tool.new(
      name: "effect",
      max_retries: max,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{"mode" => %{"type" => "string"}}
      },
      call: fn _, args ->
        send(owner, {:effect, args["mode"]})
        if args["mode"] == "retry", do: {:retry, "again"}, else: {:ok, "done"}
      end
    )
  end

  defp run(script, hook, change, opts \\ []) do
    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: script},
        tools: [tool()],
        capabilities: Keyword.get(opts, :caps, [Change, %Observe{}]),
        output: Keyword.get(opts, :output, :text),
        max_steps: Keyword.get(opts, :max_steps, 5),
        usage_limits: Keyword.get(opts, :usage_limits),
        output_retries: 1
      )

    ExAgent.run(agent, "input", deps: %{owner: self(), hook: hook, change: change})
  end

  @forged %{
    tool_retries: %{"effect" => 0},
    output_retries_used: 0,
    run_step: 0,
    tool_calls: 0,
    max_steps: 100,
    output_retries: 100
  }

  defp forge(value), do: {:ok, Map.merge(value, @forged)}

  defp caps(:module), do: [Change, %Observe{}]
  defp caps(:struct), do: [%Change{}, Observe]

  for hook <- [:before, :after], form <- [:module, :struct] do
    test "#{hook} forged counter fields are dropped between callbacks (#{form})" do
      hook = unquote(hook)

      assert {:ok, result} =
               run([call("a", "retry"), call("b", "ok"), "done"], hook, &forge/1,
                 caps: caps(unquote(form))
               )

      assert result.output == "done"
      assert {result.request_count, result.run_step, result.tool_calls} == {3, 3, 2}

      for step <- 1..3 do
        assert_receive {:confirmed, ^hook, confirmed}
        assert_receive {:observed, ^hook, ^step, observed}
        refute Map.has_key?(confirmed, :run_step)
        refute Map.has_key?(observed, :run_step) or Map.has_key?(observed, :tool_retries)
      end

      assert_receive {:effect, "retry"}
      assert_receive {:effect, "ok"}
      refute_receive {:effect, _}
    end
  end

  for hook <- [:before, :after] do
    test "#{hook} cannot replenish exhausted tool retries" do
      assert {:error, error} =
               run([call("a", "retry"), call("b", "retry"), "extra"], unquote(hook), &forge/1)

      assert inspect(error.reason) =~ "tool_retries_exhausted"
      assert error.partial.request_count == 2
      assert_receive {:effect, "retry"}
      assert_receive {:effect, "retry"}
      refute_receive {:effect, _}
    end

    test "#{hook} cannot replenish max_steps or run_step" do
      assert {:error, %{reason: {:max_steps_exceeded, 1}, partial: partial}} =
               run([call("a", "ok"), "extra"], unquote(hook), &forge/1, max_steps: 1)

      assert partial.request_count == 1
      assert partial.run_step == 1
      assert partial.tool_calls == 1
    end

    test "#{hook} cannot replenish tool_calls under a real admission limit" do
      assert {:error, error} =
               run([call("a", "ok"), call("b", "ok"), "extra"], unquote(hook), &forge/1,
                 usage_limits: %ExAgent.UsageLimits{tool_calls_limit: 1}
               )

      assert inspect(error.reason) =~ "tool_calls"
      assert error.partial.tool_calls == 1
      assert_receive {:effect, "ok"}
      refute_receive {:effect, _}
    end

    test "#{hook} cannot replenish used output retries or the configured output limit" do
      owner = self()

      invalid = fn _, _ ->
        send(owner, :model_io)
        "not typed"
      end

      assert {:error, error} =
               run([invalid, invalid, invalid], unquote(hook), &forge/1,
                 output: ExAgent.CompositionOutputSuccessFixture.Output
               )

      assert inspect(error.reason) =~ "output_retries_exhausted"
      assert error.partial.request_count == 2
      assert_receive :model_io
      assert_receive :model_io
      refute_receive :model_io
      assert_receive {:observed, _, 2, _}
    end

    test "#{hook} invalid results are not repaired and later hooks and tool IO do not run" do
      owner = self()
      hook = unquote(hook)
      name = :"#{hook}_model_request"
      # The observer runs after the changing hook: before hooks run in list
      # order, after hooks in reverse.
      caps = observed_after_change(hook)

      script = fn _, _ ->
        send(owner, :model_io)
        call("a", "ok")
      end

      read_only = read_only_cause(hook)

      for {change, reason} <- [
            {fn _ -> nil end, :invalid_return},
            {fn _ -> {:ok, %{}} end, :invalid_return},
            {fn _ -> {:error, :refused} end, :refused},
            {fn v -> {:ok, %{v | parts: :none}} end, nil},
            {fn
               %{step: _} = v ->
                 {:ok, %{v | step: 99}}

               v ->
                 {:ok, %{v | usage: %ExAgent.Message.Usage{input_tokens: 99, output_tokens: 99}}}
             end, read_only},
            {fn _ -> raise "bad callback" end, nil}
          ] do
        assert {:error, error} = run([script], hook, change, caps: caps)
        assert {:capability_failed, Change, ^name, cause} = error.reason
        if reason, do: assert(cause == reason)
        refute_receive {:observed, ^hook, _, _}
        refute_receive {:effect, _}
      end

      if model_io_refuted?(hook), do: refute_received(:model_io)
    end
  end

  defp observed_after_change(:before), do: [Change, %Observe{}]
  defp observed_after_change(:after), do: [%Observe{}, Change]
  defp read_only_cause(:before), do: {:read_only, :step}
  defp read_only_cause(:after), do: {:read_only, :usage}
  defp model_io_refuted?(hook), do: hook == :before

  test "legitimate selection, projection, settings, model and response transformations survive" do
    owner = self()

    selected = %ExAgent.Models.Test{
      script: [
        fn messages, params ->
          send(owner, {:selected_io, messages, params.function_tools})
          "original"
        end
      ]
    }

    projection = [ExAgent.Message.new_request([%Part.User{content: "projected"}])]

    change = fn req ->
      {:ok,
       %{
         req
         | model: selected,
           messages: projection,
           settings: %{req.settings | temperature: 0.25},
           tools: Enum.take(req.inventory, 1)
       }}
    end

    assert {:ok, %{output: "original"}} = run(["unused"], :before, change)
    assert_receive {:selected_io, ^projection, [%{name: "effect"}]}
    assert_receive {:observed, :before, 1, observed}
    assert observed.settings.temperature == 0.25

    rewrite = fn response -> {:ok, %{response | parts: [%Part.Text{content: "rewritten"}]}} end
    assert {:ok, %{output: "rewritten"}} = run(["original"], :after, rewrite)
  end
end
