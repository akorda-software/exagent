defmodule ExAgent.ToolAdmissionTest do
  # K3 C4: hooks, validation, permissions and the synchronous `:approve` form
  # the admission, which has its own budget equal to the tool's timeout. The
  # timeout of the effect counts from its dispatch.
  use ExUnit.Case, async: true

  alias ExAgent.Message.{Part, Request}
  alias ExAgent.{Permissions, Tool}

  @timeout 1_000

  defmodule SlowPreparation do
    use ExAgent.Capability

    @impl true
    def before_tool_call(_cap, call, _ctx) do
      Process.sleep(2_000)
      {:ok, call}
    end
  end

  defp effect(sleep) do
    owner = self()

    Tool.new(
      name: "effect",
      parameters_json_schema: %{type: "object"},
      takes_ctx: false,
      timeout: @timeout,
      call: fn _ ->
        send(owner, :effect_started)
        Process.sleep(sleep)
        send(owner, :effect_finished)
        "done"
      end
    )
  end

  defp agent(tool, options \\ []) do
    call = %Part.ToolCall{tool_name: "effect", tool_call_id: "c1", args: %{}}
    model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "answer"]}
    ExAgent.new([model: model, tools: [tool]] ++ options)
  end

  defp ask, do: Permissions.new!(rules: [{"effect", :ask}])

  defp approve_after(ms) do
    fn _call ->
      Process.sleep(ms)
      :approve
    end
  end

  defp returns(messages) do
    for %Request{parts: parts} <- messages,
        %Part.ToolReturn{} = part <- parts,
        do: {part.status, part.content}
  end

  test "an approval slower than the tool timeout stops the call before its effect" do
    assert {:error,
            %ExAgent.RunError{reason: {:tool_admission_timeout, "effect"}, partial: partial} =
              error} =
             ExAgent.run(agent(effect(0)), "go",
               permissions: ask(),
               approve: approve_after(2_000)
             )

    refute_received :effect_started

    assert [{:not_executed, "The tool call was stopped before it ran."}] =
             returns(partial.messages)

    refute ExAgent.RunError.unconfirmed_effect?(error)
  end

  test "the admission and the effect each get the whole timeout" do
    assert {:ok, %{output: "answer"} = result} =
             ExAgent.run(agent(effect(600)), "go",
               permissions: ask(),
               approve: approve_after(600)
             )

    assert_received :effect_finished
    assert [{:succeeded, "done"}] = returns(result.messages)
  end

  test "an effect that outlives the timeout after its approval stays unknown" do
    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "effect", {:exit, :timeout}},
              partial: partial
            } = error} =
             ExAgent.run(agent(effect(2_000)), "go",
               permissions: ask(),
               approve: approve_after(10)
             )

    assert_received :effect_started
    refute_received :effect_finished
    assert [{:unknown, _}] = returns(partial.messages)
    assert ExAgent.RunError.unconfirmed_effect?(error)
  end

  test "a slow preparation hook is part of the admission" do
    agent = agent(effect(0), capabilities: [SlowPreparation])

    assert {:error,
            %ExAgent.RunError{reason: {:tool_admission_timeout, "effect"}, partial: partial}} =
             ExAgent.run(agent, "go")

    refute_received :effect_started
    assert [{:not_executed, _}] = returns(partial.messages)
  end

  test "the run deadline also bounds the admission" do
    deadline = System.monotonic_time(:millisecond) + 500

    assert {:error, %ExAgent.RunError{reason: reason, partial: partial} = error} =
             ExAgent.run(agent(effect(0)), "go",
               permissions: ask(),
               approve: approve_after(2_000),
               deadline: deadline
             )

    assert System.monotonic_time(:millisecond) < deadline + @timeout
    # Under load the deadline can pass before the call is admitted at all.
    assert reason in [{:tool_admission_timeout, "effect"}, :deadline_exceeded]
    refute_received :effect_started
    assert Enum.all?(returns(partial.messages), &match?({:not_executed, _}, &1))
    refute ExAgent.RunError.unconfirmed_effect?(error)
  end
end
