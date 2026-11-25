defmodule ExAgent.RunLoadTest do
  use ExUnit.Case, async: true
  alias ExAgent.{ExecutionScope, Models.Test, Tool}
  alias ExAgent.Message.{Part, Usage}

  # Sample the driver in the same callback at opposite ends of the run.
  # Measuring stack words avoids wall-clock and heap allocator assumptions.
  for path <- [:tool, :output_retry] do
    @path path
    test "completed steps release their protection frames on the #{@path} path" do
      owner = self()
      steps = 20

      script =
        for step <- 1..steps do
          fn _, _ ->
            if step in [1, steps], do: send(owner, Process.info(self(), :stack_size))

            cond do
              step == steps ->
                "done"

              @path == :tool ->
                {:tool_calls,
                 [%Part.ToolCall{tool_name: "echo", tool_call_id: "#{step}", args: %{}}]}

              true ->
                "retry"
            end
          end
        end

      tool = Tool.new(name: "echo", takes_ctx: false, call: fn _ -> "ok" end)

      validator = fn
        "retry", _ -> {:retry, "try again"}
        _, _ -> :ok
      end

      agent =
        ExAgent.new(
          model: %Test{script: script},
          tools: [tool],
          output_retries: steps,
          output_validators: [validator]
        )

      assert {:ok, %{output: "done", request_count: ^steps}} = ExAgent.run(agent, "go")
      assert_received {:stack_size, first}
      assert_received {:stack_size, last}
      assert last <= first + 64
    end
  end

  test "a synchronous tool run constructs just its terminal result when nobody consumes progress" do
    parent = self()
    call = %Part.ToolCall{tool_name: "echo", tool_call_id: "c", args: %{}}
    tool = Tool.new(name: "echo", takes_ctx: false, call: fn _ -> "ok" end)
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])

    worker =
      Task.async(fn ->
        receive do
          :run -> :ok
        end

        {:ok, %{output: "done"}} = ExAgent.run(agent, "go")
        send(parent, :finished)

        receive do
          :stop -> :ok
        end
      end)

    pid = worker.pid
    session = :trace.session_create(:result_projections, self(), [])

    try do
      Code.ensure_loaded!(ExAgent.Run.Result)
      mfa = {ExAgent.Run.Result, :result, 3}
      1 = :trace.function(session, mfa, true, [])
      1 = :trace.process(session, pid, true, [:call, :arity])
      send(pid, :run)
      assert_receive :finished, 5000
      delivered = :trace.delivered(session, pid)
      assert_receive {:trace_delivered, ^pid, ^delivered}, 5000
      assert_received {:trace, ^pid, :call, ^mfa}
      refute_received {:trace, ^pid, :call, ^mfa}
    after
      :trace.session_destroy(session)
      send(pid, :stop)
      Task.await(worker)
    end
  end

  test "a finalized operation releases model-private binaries and preserves terminal accounting" do
    # An admitted model can own a large adapter cursor outside its reported usage.
    bytes = 131_071
    model = %Test{label: :binary.copy("a", bytes)}
    {:ok, scope} = ExecutionScope.start("load", model, [])
    on_exit(fn -> ExecutionScope.stop(scope) end)
    assert :ok = ExecutionScope.admit_request(scope, "req", model)
    usage = %Usage{input_tokens: 3, output_tokens: 2}
    assert :ok = ExecutionScope.record_usage(scope, "req", usage, true)
    assert {:ok, before_finish} = ExecutionScope.request_snapshot(scope, "req")
    assert :ok = ExecutionScope.finish_request(scope, "req")
    assert :ok = ExecutionScope.finish_request(scope, "req")
    assert :ok = ExecutionScope.record_usage(scope, "req", usage, true)
    assert {:ok, ^before_finish} = ExecutionScope.request_snapshot(scope, "req")
    :erlang.garbage_collect(scope.pid)
    {:binary, refs} = Process.info(scope.pid, :binary)
    refute Enum.any?(refs, fn {_, size, _} -> size == bytes end)
  end
end
