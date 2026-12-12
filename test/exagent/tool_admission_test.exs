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

  @tag :wall_clock
  test "a far-future timeout cannot overflow either the phase timer or the batch backstop" do
    last = System.convert_time_unit(:erlang.system_info(:end_time), :native, :millisecond)
    remaining = last - System.monotonic_time(:millisecond)

    for timeout <- [4_294_967_296, div(remaining, 2), remaining] do
      assert {:ok, %{output: "answer"}} =
               ExAgent.run(agent(%{effect(0) | timeout: timeout}), "go")

      assert_received :effect_finished
    end

    tool = %{effect(0) | timeout: 9_223_372_036_854_775_807}
    assert {:ok, %{output: "answer"}} = ExAgent.run(agent(tool), "go")
    assert_received :effect_finished

    deadline = System.monotonic_time(:millisecond) + 200

    assert {:error, %ExAgent.RunError{reason: reason}} =
             ExAgent.run(agent(tool), "go",
               deadline: deadline,
               permissions: ask(),
               approve: approve_after(1_000)
             )

    assert reason in [{:tool_admission_timeout, "effect"}, :deadline_exceeded]
    refute_received :effect_finished
  end

  test "an abrupt exit in admission is not a timeout and cannot start the effect" do
    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "effect", {:exit, :killed}},
              partial: partial
            } = error} =
             ExAgent.run(agent(effect(0)), "go",
               permissions: ask(),
               approve: fn _ -> Process.exit(self(), :kill) end
             )

    refute_received :effect_started
    assert [{:not_executed, _}] = returns(partial.messages)
    refute ExAgent.RunError.unconfirmed_effect?(error)
  end

  test "an abrupt exit after dispatch stays unknown and is distinct from a timeout" do
    owner = self()

    tool = %{
      effect(0)
      | call: fn _ ->
          send(owner, :effect_started)
          Process.exit(self(), :kill)
        end
    }

    agent = agent(tool)
    usage = %ExAgent.Message.Usage{input_tokens: 4, output_tokens: 2}
    agent = put_in(agent.model.usage, usage)

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "effect", {:exit, :killed}},
              partial: partial
            } = error} = ExAgent.run(agent, "go")

    assert_received :effect_started
    assert [{:unknown, _}] = returns(partial.messages)
    assert ExAgent.RunError.unconfirmed_effect?(error)
    assert partial.usage_status == :partial
    assert partial.usage.input_tokens == 4 and partial.usage.output_tokens == 2
  end

  test "a late admission timer cannot kill an already granted effect" do
    alias ExAgent.Run.ToolTimer
    status = ToolTimer.new()
    assert ToolTimer.grant?(self(), status, System.monotonic_time(:millisecond) + 1_000)
    refute ToolTimer.grant?(self(), status, System.monotonic_time(:millisecond) - 1)
    refute ToolTimer.grant?(self(), status, System.monotonic_time(:millisecond) + 1_000)
    assert ToolTimer.exit_reason(status) == :killed
  end

  test "an extended batch backstop covers both admission and effect" do
    alias ExAgent.Run.ToolTimer
    owner = self()
    assert {4_294_967_295, :infinity} = ToolTimer.backstop(4_294_967_295)
    assert {:infinity, delay} = ToolTimer.backstop(4_294_967_296)
    assert delay == 4_294_967_296

    for phase <- [:admission, :effect] do
      status = ToolTimer.new()

      {worker, monitor} =
        spawn_monitor(fn ->
          guard = ToolTimer.arm(status, :batch, delay)

          if phase == :effect do
            true = ToolTimer.grant?(self(), status, System.monotonic_time(:millisecond) + 60_000)
          end

          send(owner, {:guard, self(), guard})
          receive do: (:finish -> :ok)
        end)

      try do
        assert_receive {:guard, ^worker, {watcher, timer}}, 1_000
        watch = Process.monitor(watcher)
        assert is_integer(Process.read_timer(timer))
        send(watcher, {:timeout, timer, :expire})
        assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
        assert_receive {:DOWN, ^watch, :process, ^watcher, _}, 1_000
        assert ToolTimer.exit_reason(status) == :timeout
        refute Process.read_timer(timer)
      after
        send(worker, :finish)
      end
    end
  end

  test "an abrupt worker exit releases the phase timer long before its deadline" do
    alias ExAgent.Run.ToolTimer
    test = self()

    for phase <- [:admission, :effect] do
      {worker, monitor} =
        spawn_monitor(fn ->
          status = ToolTimer.new()
          deadline = System.monotonic_time(:millisecond) + 60_000
          if phase == :effect, do: ToolTimer.grant?(self(), status, deadline)
          send(test, {:timer, ToolTimer.arm(status, phase, 60_000)})
          receive do: (:finish -> :ok)
        end)

      assert_receive {:timer, {watcher, timer}}, 1_000
      watch = Process.monitor(watcher)

      try do
        assert is_integer(Process.read_timer(timer))
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000
        assert_receive {:DOWN, ^watch, :process, _, _}, 1_000
        refute Process.read_timer(timer)
      after
        send(worker, :finish)
      end
    end
  end

  test "a dispatch request outliving its worker cannot become an unconfirmed effect" do
    test = self()
    agent = agent(effect(0))

    approve = fn _ ->
      send(test, {:admitting, self()})
      receive do: (:proceed -> :approve)
    end

    owner = Task.async(fn -> ExAgent.run(agent, "go", permissions: ask(), approve: approve) end)
    assert_receive {:admitting, worker}, 1_000
    ref = Process.monitor(worker)
    :erlang.suspend_process(owner.pid)

    try do
      send(worker, :proceed)
      assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 2_000
      {:messages, messages} = Process.info(owner.pid, :messages)
      assert Enum.any?(messages, &(is_tuple(&1) and elem(&1, 0) == :exagent_tool_dispatched))
    after
      :erlang.resume_process(owner.pid)
    end

    assert {:error,
            %ExAgent.RunError{reason: {:tool_admission_timeout, "effect"}, partial: partial} =
              error} = Task.await(owner)

    refute_received :effect_started
    assert [{:not_executed, _}] = returns(partial.messages)
    refute ExAgent.RunError.unconfirmed_effect?(error)
  end

  test "cancelling while a parallel grant is queued drains it without starting the effect" do
    owner = self()
    first = Tool.new(name: "first", takes_ctx: false, call: fn _ -> "one" end)
    second = %{effect(0) | timeout: 5_000}

    calls = [
      %Part.ToolCall{tool_name: "first", tool_call_id: "c1", args: %{}},
      %Part.ToolCall{tool_name: "effect", tool_call_id: "c2", args: %{}}
    ]

    model = %ExAgent.Models.Test{script: [{:tool_calls, calls}, "answer"]}
    agent = ExAgent.new(model: model, tools: [first, second], max_concurrent_tools: 2)

    approve = fn _ ->
      send(owner, {:waiting, self()})
      receive do: (:proceed -> :approve)
    end

    progress = fn result ->
      if match?([{:succeeded, _}, {:unknown, _}], returns(result.messages)) do
        assert_receive {:waiting, worker}, 2_000
        send(owner, {:watching_grant, Process.monitor(worker)})
        send(worker, :proceed)
        # Leave the actual request in the owner's mailbox at cancellation.
        assert_receive {:exagent_tool_dispatched, _, ^worker, "c2", _, _} = grant, 2_000
        send(self(), grant)
        throw(:exagent_stream_cancelled)
      end
    end

    opts = [permissions: ask(), approve: approve, on_progress: progress]
    assert {:error, %ExAgent.RunError{reason: :cancelled}} = ExAgent.run(agent, "go", opts)
    assert_received {:watching_grant, ref}
    assert_receive {:DOWN, ^ref, :process, _, _}, 2_000
    refute_received {:exagent_tool_dispatched, _, _, "c2", _, _}
    refute_received :effect_started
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
