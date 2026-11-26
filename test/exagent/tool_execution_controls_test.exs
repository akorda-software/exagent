defmodule ExAgent.ToolExecutionControlsTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Tool

  # Each call records how many calls were running when it started and ended.
  defp tool(name, opts) do
    owner = self()
    active = Keyword.fetch!(opts, :active)
    sleep = Keyword.get(opts, :sleep, 60)

    Tool.new(
      [
        name: name,
        parameters_json_schema: %{type: "object"},
        takes_ctx: false,
        call: fn args ->
          running = :atomics.add_get(active, 1, 1)
          send(owner, {:started, name, args["n"], running})
          Process.sleep(sleep)
          send(owner, {:finished, name, args["n"], :atomics.get(active, 1)})
          :atomics.sub(active, 1, 1)
          "#{name}-#{args["n"]}"
        end
      ] ++ Keyword.drop(opts, [:active, :sleep])
    )
  end

  defp call(name, n),
    do: %Part.ToolCall{tool_name: name, tool_call_id: "#{name}#{n}", args: %{"n" => n}}

  defp returns(messages) do
    for %Request{parts: parts} <- messages,
        %Part.ToolReturn{} = part <- parts,
        do: {part.tool_call_id, part.status, part.content}
  end

  defp events(acc \\ []) do
    receive do
      {kind, name, n, running} when kind in [:started, :finished] ->
        events([{kind, "#{name}#{n}", running} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "agent step, retry and timeout limits require integers at construction" do
    model = %ExAgent.Models.Test{}
    assert %{max_steps: 50, output_retries: 1, tool_timeout: 30_000} = ExAgent.new(model: model)

    assert %{max_steps: 1, output_retries: 0, tool_timeout: 1} =
             ExAgent.new(model: model, max_steps: 1, output_retries: 0, tool_timeout: 1)

    assert ExAgent.new(model: model, tool_timeout: 4_294_967_296).tool_timeout == 4_294_967_296

    for key <- [:max_steps, :output_retries, :tool_timeout],
        value <- [nil, 0, -1, 1.0, :infinity, "1"],
        {key, value} !== {:output_retries, 0} do
      error =
        assert_raise ArgumentError, fn ->
          ExAgent.new([{key, value}, model: model])
        end

      assert Exception.message(error) =~ inspect(key)
    end
  end

  test "agent construction rejects unknown, duplicate and non-keyword options" do
    model = %ExAgent.Models.Test{}
    private = "SYNTHETIC_PRIVATE_AGENT_OPTION"

    cases = [
      {[permissions: ExAgent.Permissions.new!(default: :deny)],
       "unknown or duplicate ExAgent.new options: [:permissions]"},
      {[max_steps: 3, max_steps: 1], "unknown or duplicate ExAgent.new options: [:max_steps]"},
      {[{"max_steps", private}], "ExAgent.new options must be a keyword list"}
    ]

    for {opts, message} <- cases do
      error = assert_raise ArgumentError, message, fn -> ExAgent.new([model: model] ++ opts) end
      refute Exception.message(error) =~ private
    end
  end

  test "tool concurrency accepts positive integers before any run dispatch" do
    model = %ExAgent.Models.Test{}
    agent = ExAgent.new(model: model, max_concurrent_tools: 2)

    for value <- [0, -1, 1.0, :infinity, "2"] do
      assert_raise ArgumentError, ~r/:max_concurrent_tools.*positive integer/, fn ->
        ExAgent.new(model: model, max_concurrent_tools: value)
      end

      assert_raise ArgumentError, ~r/:max_concurrent_tools.*positive integer/, fn ->
        ExAgent.run(agent, "go", max_concurrent_tools: value)
      end
    end
  end

  test "configured tool slots are independent of schedulers and respect exclusive barriers" do
    owner = self()

    tool =
      Tool.new(
        name: "work",
        takes_ctx: false,
        call: fn %{"n" => n} ->
          send(owner, {:working, n, self()})
          receive do: (:finish -> n)
        end
      )

    exclusive = %{tool | name: "exclusive", concurrency: :exclusive}
    calls = Enum.map(1..7, &call(if(&1 == 5, do: "exclusive", else: "work"), &1))
    model = %ExAgent.Models.Test{script: [{:tool_calls, calls}, "done"]}
    agent = ExAgent.new(model: model, tools: [tool, exclusive], max_concurrent_tools: 3)

    for {limit, opts} <- [{3, []}, {2, [max_concurrent_tools: 2]}] do
      run = Task.async(fn -> agent |> ExAgent.run_stream("go", opts) |> Enum.to_list() end)

      first =
        for _ <- 1..limit, into: %{} do
          assert_receive {:working, n, pid}, 2_000
          {n, pid}
        end

      assert Enum.sort(Map.keys(first)) == Enum.to_list(1..limit)
      refute_receive {:working, _, _}, 30

      send(first[limit], :finish)

      for n <- (limit + 1)..4 do
        assert_receive {:working, ^n, pid}, 2_000
        send(pid, :finish)
      end

      refute_receive {:working, _, _}, 30
      for n <- 1..(limit - 1), do: send(first[n], :finish)
      assert_receive {:working, 5, pid}, 2_000
      refute_receive {:working, _, _}, 30
      send(pid, :finish)

      for _ <- 1..2 do
        assert_receive {:working, n, pid}, 2_000
        assert n in [6, 7]
        send(pid, :finish)
      end

      events = Task.await(run)
      assert {:result, %{output: "done"}} = List.last(events)

      assert for({:tool_call_finished, %{return: part}} <- events, do: part.tool_call_id) ==
               Enum.map(calls, & &1.tool_call_id)
    end
  end

  test "an exclusive call runs alone while parallel calls around it overlap" do
    active = :atomics.new(1, [])
    read = tool("read", active: active)
    write = tool("write", active: active, concurrency: :exclusive)

    script = [
      {:tool_calls,
       [call("read", 1), call("read", 2), call("write", 3), call("read", 4), call("read", 5)]},
      "done"
    ]

    agent = ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: [read, write])
    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "go")

    # The model sees results in its own call order.
    assert Enum.map(returns(messages), &elem(&1, 0)) == ~w(read1 read2 write3 read4 read5)

    order = events()
    index = fn event -> Enum.find_index(order, &match?(^event, Tuple.delete_at(&1, 2))) end

    # The write starts after read1/read2 finish and ends before read4/read5 start.
    for id <- ~w(read1 read2), do: assert(index.({:finished, id}) < index.({:started, "write3"}))
    for id <- ~w(read4 read5), do: assert(index.({:finished, "write3"}) < index.({:started, id}))
    assert Enum.find(order, &match?({:started, "write3", _}, &1)) == {:started, "write3", 1}
    assert Enum.find(order, &match?({:finished, "write3", _}, &1)) == {:finished, "write3", 1}

    read_concurrency = min(2, System.schedulers_online())

    assert Enum.any?(order, fn
             {:finished, id, ^read_concurrency} when id in ["read1", "read2"] -> true
             _ -> false
           end)
  end

  test "a per-tool timeout kills only that tool's call" do
    active = :atomics.new(1, [])
    fast = tool("fast", active: active, sleep: 10)
    slow = tool("slow", active: active, sleep: 5_000, timeout: 50)

    script = [{:tool_calls, [call("fast", 1), call("slow", 2)]}, "recovered"]

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: script},
        tools: [fast, slow],
        tool_timeout: 10_000
      )

    {elapsed, result} = :timer.tc(fn -> ExAgent.run(agent, "go") end, :millisecond)

    assert {:error, %ExAgent.RunError{partial: %{messages: messages}}} = result
    assert elapsed < 2_000

    assert [{"fast1", :succeeded, "fast-1"}, {"slow2", :unknown, _}] = returns(messages)
  end

  test "a parallel call waiting for a slot gets only the remaining run deadline" do
    owner = self()
    last = System.schedulers_online() + 1

    wait =
      Tool.new(
        name: "wait",
        takes_ctx: true,
        call: fn ctx, %{"n" => n} ->
          deadline = ctx.deps
          if n == last, do: send(owner, {:last_started, System.monotonic_time(:millisecond)})
          finish_at = if n == last, do: deadline + 200, else: deadline - 500
          Process.sleep(max(0, finish_at - System.monotonic_time(:millisecond)))
          send(owner, {:receipt, n})
          "done"
        end
      )

    calls = Enum.map(1..last, &call("wait", &1))
    model = %ExAgent.Models.Test{script: [{:tool_calls, calls}]}
    agent = ExAgent.new(model: model, tools: [wait])
    deadline = System.monotonic_time(:millisecond) + 1_200

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "wait", {:exit, :timeout}},
              partial: partial
            }} =
             ExAgent.run(agent, "go", deadline: deadline, deps: deadline)

    assert_received {:last_started, started}
    assert started < deadline
    for n <- 1..(last - 1), do: assert_received({:receipt, ^n})
    refute_received {:receipt, _}
    assert partial.request_count == 1

    statuses = Enum.map(returns(partial.messages), &elem(&1, 1))
    assert statuses == List.duplicate(:succeeded, last - 1) ++ [:unknown]
  end

  defmodule ObserveAdmission do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def before_tool_call(cap, call, _) do
      send(cap.owner, {:preparing, call.tool_call_id})
      {:ok, call}
    end
  end

  test "a call queued until the run deadline expires starts neither admission nor its effect" do
    owner = self()

    tool =
      Tool.new(
        name: "wait",
        takes_ctx: false,
        call: fn %{"n" => n} ->
          send(owner, {:dispatched, n})
          receive do: (:finish -> "done")
        end
      )

    model = %ExAgent.Models.Test{script: [{:tool_calls, [call("wait", 1), call("wait", 2)]}]}

    agent =
      ExAgent.new(model: model, tools: [tool], capabilities: [%ObserveAdmission{owner: owner}])

    deadline = System.monotonic_time(:millisecond) + 600

    assert {:error, %ExAgent.RunError{partial: partial}} =
             ExAgent.run(agent, "go", deadline: deadline, max_concurrent_tools: 1)

    assert_received {:preparing, "wait1"}
    assert_received {:dispatched, 1}
    refute_received {:preparing, "wait2"}
    refute_received {:dispatched, 2}
    assert [{"wait1", :unknown, _}, {"wait2", :not_executed, _}] = returns(partial.messages)
  end

  test "a per-tool timeout may extend the agent default" do
    active = :atomics.new(1, [])
    patient = tool("patient", active: active, sleep: 150, timeout: 2_000)

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [{:tool_calls, [call("patient", 1)]}, "done"]},
        tools: [patient],
        tool_timeout: 50
      )

    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "go")
    assert [{"patient1", :succeeded, "patient-1"}] = returns(messages)
  end

  test "parallel calls with different timeouts still run together" do
    active = :atomics.new(1, [])
    docs = tool("docs", active: active, sleep: 150, timeout: 2_000)
    other = tool("other", active: active, sleep: 150)

    script = [
      {:tool_calls, [call("docs", 1), call("other", 2), call("docs", 3), call("other", 4)]},
      "done"
    ]

    agent = ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: [docs, other])

    assert {:ok, %{messages: messages}} = ExAgent.run(agent, "go")
    assert_parallel_batch(events(), 4)
    assert Enum.map(returns(messages), &elem(&1, 0)) == ~w(docs1 other2 docs3 other4)
  end

  test "in a mixed group only the call past its own timeout is killed" do
    active = :atomics.new(1, [])
    slow = tool("slow", active: active, sleep: 5_000, timeout: 60)
    patient = tool("patient", active: active, sleep: 200, timeout: 2_000)
    script = [{:tool_calls, [call("slow", 1), call("patient", 2)]}, "recovered"]

    agent = ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: [slow, patient])
    {elapsed, result} = :timer.tc(fn -> ExAgent.run(agent, "go") end, :millisecond)

    assert {:error, %ExAgent.RunError{partial: %{messages: messages}}} = result
    assert elapsed < 2_000
    assert [{"slow1", :unknown, _}, {"patient2", :succeeded, "patient-2"}] = returns(messages)
  end

  test "a grouped call that traps exits is still stopped at its own timeout" do
    trap =
      Tool.new(
        name: "trap",
        parameters_json_schema: %{type: "object"},
        takes_ctx: false,
        timeout: 100,
        call: fn _ ->
          Process.flag(:trap_exit, true)
          Process.sleep(1_500)
          "trap-done"
        end
      )

    active = :atomics.new(1, [])
    patient = tool("patient", active: active, sleep: 50, timeout: 3_000)
    script = [{:tool_calls, [call("trap", 1), call("patient", 2)]}, "recovered"]

    agent = ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: [trap, patient])
    {elapsed, result} = :timer.tc(fn -> ExAgent.run(agent, "go") end, :millisecond)

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "trap", {:exit, :timeout}},
              partial: %{messages: messages}
            }} = result

    assert elapsed < 1_000

    assert [
             {"trap1", :unknown, "The tool did not return a confirmed result."},
             {"patient2", :succeeded, "patient-2"}
           ] = returns(messages)
  end

  test "default tools keep one concurrent batch" do
    active = :atomics.new(1, [])
    read = tool("read", active: active, sleep: 100)

    script = [{:tool_calls, Enum.map(1..4, &call("read", &1))}, "done"]
    agent = ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: [read])

    assert {:ok, _} = ExAgent.run(agent, "go")
    assert_parallel_batch(events(), 4)
  end

  defp assert_parallel_batch(events, calls) do
    concurrency = min(calls, System.schedulers_online())
    assert Enum.count(events, &match?({:finished, _, _}, &1)) == calls
    assert Enum.any?(events, &match?({:finished, _, ^concurrency}, &1))
    refute Enum.any?(events, fn {_, _, running} -> running > concurrency end)
  end

  test "invalid execution controls are rejected when the tool or agent is built" do
    base = [name: "t", parameters_json_schema: %{type: "object"}, call: fn _, _ -> :ok end]

    for bad <- [[timeout: 0], [timeout: :infinity], [concurrency: :serial]] do
      assert_raise ArgumentError, fn -> Tool.new(base ++ bad) end

      assert_raise ArgumentError, fn ->
        ExAgent.new(model: "test", tools: [struct!(Tool, base ++ bad)])
      end
    end
  end

  test "the tool retry budget accepts zero and rejects non-counters" do
    assert Tool.new(max_retries: 0).max_retries == 0

    for value <- ["0", nil, -1, 1.0, :infinity] do
      assert_raise ArgumentError, ~r/:max_retries/, fn -> Tool.new(max_retries: value) end

      assert_raise ArgumentError, ~r/:max_retries/, fn ->
        ExAgent.new(model: "test", tools: [%Tool{max_retries: value}])
      end
    end
  end

  test "execution controls do not change the definition sent to the model" do
    base = [name: "t", parameters_json_schema: %{type: "object"}, call: fn _, _ -> :ok end]

    assert Tool.definition(Tool.new(base)) ==
             Tool.definition(Tool.new(base ++ [timeout: 10, concurrency: :exclusive]))
  end
end
