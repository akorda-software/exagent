defmodule ExAgent.ToolStandaloneTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Jobs, Tool}
  alias ExAgent.Coordination.ToolStep

  defp tool(call, opts \\ []) do
    Tool.new(Keyword.merge([name: "action", takes_ctx: false, call: call], opts))
  end

  test "a newline in a tool name cannot escape a deny rule or extend an allow rule" do
    owner = self()
    permissions = ExAgent.Permissions.new!(rules: [{"*", :deny}, {"read", :allow}])

    for name <- ["re\nad", "read\n"] do
      action = tool(fn _ -> send(owner, :effect) end, name: name)
      assert {:ok, %{status: :not_executed}} = Tool.execute(action, %{}, permissions: permissions)
    end

    refute_received :effect
  end

  test "a timed-out write records exactly one effect and its unknown outcome" do
    count = :atomics.new(1, [])

    write =
      tool(
        fn _ ->
          :atomics.add(count, 1, 1)
          Process.sleep(200)
          %{done: true}
        end,
        timeout: 50
      )

    assert {:ok, %{status: :unknown, usage: nil}} = Tool.execute(write, %{})
    assert :atomics.get(count, 1) == 1
  end

  test "validation rejects arguments without dispatch and large results come from history" do
    parent = self()
    schema = %{type: "object", properties: %{n: %{type: "integer"}}, required: ["n"]}
    payload = String.duplicate("x", 70_000)

    write =
      tool(
        fn _ ->
          send(parent, :effect)
          payload
        end,
        parameters_json_schema: schema
      )

    for bad <- [%{}, %{n: "1"}, [1], %{"n" => 1, n: 1}, %{n: self()}] do
      assert {:ok, %{status: :validation_error}} = Tool.execute(write, bad)
    end

    refute_received :effect
    assert {:ok, %{status: :succeeded, content: ^payload}} = Tool.execute(write, %{n: 1})
    assert_received :effect
  end

  test "caller death leaves no live callback process for single or batched calls" do
    parent = self()

    for mode <- [:single, :batch] do
      tag = make_ref()
      before = MapSet.new(Process.list())

      write =
        tool(fn _ ->
          send(parent, {tag, self()})
          Process.sleep(:infinity)
        end)

      owner =
        spawn(fn ->
          case mode do
            :single -> Tool.execute(write, %{})
            :batch -> Tool.execute_many([{write, %{}}, {write, %{}}])
          end
        end)

      workers =
        for _ <- 1..if(mode == :single, do: 1, else: 2) do
          assert_receive {^tag, pid}, 1_000
          refute MapSet.member?(before, pid)
          {pid, Process.monitor(pid)}
        end

      Process.exit(owner, :kill)

      for {pid, ref} <- workers do
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
        refute pid in Process.list()
      end
    end
  end

  test "an argument outside the supported JSON number domain is a validation failure" do
    test = self()
    action = tool(fn _ -> send(test, :effect) end)

    assert {:ok, %{status: :validation_error, reason: :invalid_arguments}} =
             Tool.execute(action, %{nested: [1.0e30]})

    refute_received :effect
  end

  for previous <- [:unknown, :failed] do
    @tag previous: previous
    test "a denied read retry preserves the earlier #{previous} result", %{previous: status} do
      test = self()
      approvals = :atomics.new(1, [])
      usage = %ExAgent.Message.Usage{input_tokens: 3, output_tokens: 2}

      read =
        tool(
          fn _ ->
            send(test, :read)
            if status == :unknown, do: {:unknown, :lost, usage}, else: {:error, :lost}
          end,
          effect: :read
        )

      approve = fn _ -> if :atomics.add_get(approvals, 1, 1) == 1, do: :approve, else: :deny end

      assert {:error, %{receipts: [receipt], not_started: []} = report} =
               Tool.execute_many([{read, %{}}],
                 attempts: 3,
                 permissions: ExAgent.Permissions.new!(default: :ask),
                 approve: approve
               )

      assert receipt.status == status
      assert receipt.reason == {:tool_execution_failed, "action", :lost}
      assert receipt.attempts == 2
      assert report[status] == [0]
      if status == :unknown, do: assert(receipt.usage == usage)
      assert_received :read
      refute_received :read
    end
  end

  test "a failed or killed mapper leaves the tool undispatched" do
    owner = self()
    action = tool(fn _ -> send(owner, :effect) end)

    for mapper <- [
          fn _, _ -> raise "invalid input" end,
          fn _, _ -> Process.exit(self(), :kill) end
        ] do
      assert {:error, %{receipts: [receipt], not_started: [0], unknown: []}} =
               Tool.chain([{action, mapper}], nil)

      assert %{status: :not_executed, reason: :argument_mapping_failed, attempts: 0} = receipt
    end

    refute_received :effect
  end

  test "a deadline that has passed prevents even the first argument mapper" do
    test = self()
    action = tool(fn _ -> send(test, :effect) end)

    map = fn _, _ ->
      send(test, :map)
      %{}
    end

    assert {:error, %{receipts: [%{reason: :deadline_exceeded, attempts: 0}], not_started: [0]}} =
             Tool.chain([{action, map}], nil, deadline: System.monotonic_time(:millisecond) - 1)

    refute_received :effect
    refute_received :map
  end

  for mode <- [:chain, :compensation] do
    @tag :wall_clock
    @tag mode: mode
    test "the shared deadline stops a blocked #{mode} mapper and no effect is dispatched", %{
      mode: mode
    } do
      test = self()
      action = tool(fn _ -> send(test, :late_effect) end)

      hold = fn ->
        send(test, {:hold, self()})
        receive do: (:proceed -> %{})
      end

      opts = [deadline: System.monotonic_time(:millisecond) + 600]

      task =
        Task.async(fn ->
          case mode do
            :chain ->
              Tool.chain([{action, fn _, _ -> hold.() end}], nil, opts)

            :compensation ->
              undo = [compensate: {action, fn _ -> hold.() end}]
              done = tool(fn _ -> "confirmed" end)
              fail = tool(fn _ -> {:error, :failed} end)
              Tool.execute_many([{done, %{}, undo}, {fail, %{}}], opts)
          end
        end)

      assert_receive {:hold, mapper}, 1_000
      ref = Process.monitor(mapper)

      try do
        assert_receive {:DOWN, ^ref, :process, ^mapper, _}, 2_000
        assert {:error, report} = Task.await(task)

        receipt =
          case mode do
            :chain ->
              hd(report.receipts)

            :compensation ->
              assert report.confirmed == [0] and report.failed == [1]
              [{0, undo}] = report.compensations
              undo
          end

        assert %{status: :not_executed, attempts: 0, reason: :deadline_exceeded} = receipt
        refute_received :late_effect
      after
        send(mapper, :proceed)
      end
    end
  end

  test "three independent 150 ms actions finish in under 250 ms, in input order" do
    slow =
      tool(fn %{"i" => i} ->
        Process.sleep(150)
        i
      end)

    entries = for i <- 1..3, do: {slow, %{i: i}}
    {us, {:ok, report}} = :timer.tc(fn -> Tool.execute_many(entries, max_concurrency: 3) end)
    assert us < 250_000
    assert Enum.map(report.receipts, & &1.content) == [1, 2, 3]
    assert report.confirmed == [0, 1, 2]
  end

  test "a failure drains admitted work, compensates confirmed entries once and reports failure" do
    parent = self()

    write =
      tool(fn _ ->
        send(parent, :effect)
        "ok"
      end)

    undo =
      tool(fn _ ->
        send(parent, :compensation)
        {:error, :undo_failed}
      end)

    fail =
      tool(fn _ ->
        send(parent, :failed_attempt)
        {:error, :failed}
      end)

    compensate = [compensate: {undo, fn _receipt -> %{} end}]

    for mode <- [:batch, :chain] do
      result =
        case mode do
          :batch ->
            Tool.execute_many([{write, %{}, compensate}, {fail, %{}}, {write, %{}}],
              max_concurrency: 1,
              failure_policy: :fail_fast
            )

          :chain ->
            args = fn _, _ -> %{} end
            Tool.chain([{write, args, compensate}, {fail, args}, {write, args}], %{})
        end

      assert {:error,
              %{
                confirmed: [0],
                failed: [1],
                not_started: [2],
                unknown: [],
                compensations: [{0, %{status: :failed}}]
              }} = result

      assert_received :effect
      assert_received :failed_attempt
      assert_received :compensation
      refute_received :effect
      refute_received :failed_attempt
      refute_received :compensation
    end
  end

  test "Jobs agent tool for a ToolStep exposes the prompt schema and executes the leaf" do
    jobs = start_supervised!({Jobs, []})
    ref = %{"id" => "action", "version" => "1"}

    step =
      ToolStep.new("action", tool(fn %{"n" => n} -> n + 1 end), %{definition: ref, policy: ref})

    wrapped =
      Jobs.agent_tool(jobs: jobs, name: "background", description: "Increment", agent: step.agent)

    assert %{"properties" => %{"prompt" => %{"type" => "string"}}, "required" => ["prompt"]} =
             Tool.definition(wrapped).parameters

    assert {:ok, %{status: :succeeded, content: %{"job_id" => id}}} =
             Tool.execute(wrapped, %{prompt: ~s({"n":1})})

    assert {:ok, %{status: :succeeded, result: "2"}} = Jobs.wait(jobs, id, 5_000)
  end

  test "permissions, synchronous approval, usage and a shared absolute deadline reach the normal tool path" do
    parent = self()
    usage = %ExAgent.Message.Usage{input_tokens: nil, output_tokens: 7}

    action =
      tool(fn _ ->
        send(parent, :approved_call)
        {:ok, "done", usage}
      end)

    ask = ExAgent.Permissions.new!(default: :ask)
    assert {:ok, %{status: :not_executed}} = Tool.execute(action, %{}, permissions: ask)

    assert {:ok, %{status: :not_executed}} =
             Tool.execute(action, %{}, deadline: System.monotonic_time(:millisecond) - 5)

    refute_received :approved_call

    assert {:ok, %{status: :succeeded, usage: %{input_tokens: nil, output_tokens: 7}}} =
             Tool.execute(action, %{}, permissions: ask, approve: fn _ -> :approve end)

    assert_received :approved_call
  end

  test "explicit attempts retry reads and invalid configuration fails before earlier entries can write" do
    parent = self()
    count = :atomics.new(1, [])

    read =
      tool(
        fn _ -> if :atomics.add_get(count, 1, 1) == 1, do: {:unknown, :lost}, else: :ok_value end,
        effect: :read
      )

    assert {:ok, %{status: :succeeded, attempts: 2}} = Tool.execute(read, %{}, attempts: 2)

    write =
      tool(fn _ ->
        send(parent, :write)
        1
      end)

    for opts <- [
          [attempts: 1],
          [timeout: 0],
          [deadline: :invalid],
          [approve: :no],
          [retries: 1],
          [timeout: 1, timeout: 2]
        ] do
      assert_raise ArgumentError, fn -> Tool.execute(write, %{}, opts) end
    end

    ref = %{id: "ref", version: "1"}

    for invalid <- [
          %{write | kind: :external},
          %{write | requires_deferral: true},
          %{write | call: nil},
          %{write | description: 123},
          %{write | parameters_json_schema: %{type: "invalid"}}
        ] do
      assert_raise ArgumentError, fn -> Tool.execute_many([{write, %{}}, {invalid, %{}}]) end

      assert_raise ArgumentError, fn ->
        ToolStep.new("x", invalid, %{definition: ref, policy: ref})
      end
    end

    for count <- [0, 33],
        do: assert_raise(ArgumentError, fn -> Tool.execute_many([], max_concurrency: count) end)

    assert_raise ArgumentError, fn -> Tool.execute_many(List.duplicate({write, %{}}, 65)) end

    assert_raise ArgumentError, fn ->
      Tool.execute_many([{write, %{}}, {%{write | concurrency: :exclusive}, %{}}])
    end

    assert_raise ArgumentError, fn ->
      Tool.chain(List.duplicate({write, fn _, _ -> %{} end}, 33), nil)
    end

    refute_received :write
  end

  test "model-free runs mark telemetry, and unavailable model tokens stay absent" do
    id = make_ref()

    events =
      for path <- [
            [:run, :start],
            [:run, :stop],
            [:model, :request, :stop],
            [:model, :attempt, :stop],
            [:tool, :stop]
          ],
          do: [:exagent | path]

    :ok = :telemetry.attach_many(id, events, &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    assert {:ok, %{usage: nil}} = Tool.execute(tool(fn _ -> true end), %{})

    for event <- events do
      assert_receive {^event, %{standalone: true}, measurements}
      refute Map.has_key?(measurements, :input_tokens)
      refute Map.has_key?(measurements, :output_tokens)
    end

    metrics = Map.new(ExAgent.Telemetry.metrics(), &{&1.name, &1})

    for metric <- [
          [:exagent, :model, :request, :start, :count],
          [:exagent, :model, :attempt, :start, :count],
          [:exagent, :model, :attempt, :stop, :count]
        ] do
      refute metrics[metric].keep.(%{standalone: true})
      assert metrics[metric].keep.(%{})
    end

    assert metrics[[:exagent, :tool, :standalone, :count]].keep.(%{standalone: true})
  end

  test "old durable jobs retain their v1 model identity, stage codec and JSON status envelope" do
    ref = %{"id" => "action", "version" => "1"}

    assert {:ok, agent, descriptor, []} =
             Jobs.Durable.tool(ref, tool(fn _ -> {:tool_error, "conflict"} end), ref)

    assert descriptor.model_ref == %{"id" => "exagent-tool-job", "version" => "1"}

    assert {:ok, %{"tool" => "action", "version" => 1}} =
             ExAgent.Model.continuation_binding(agent.model)

    assert {:ok, %{"stage" => "dispatch"}} = descriptor.model_codec.dump.(agent.model)

    assert {:ok, %{stage: "result"}} =
             descriptor.model_codec.load.(agent.model, %{"stage" => "result"})

    assert {:ok, %{output: output}} = ExAgent.run(agent, "{}")
    assert Jason.decode!(output) == %{"status" => "tool_error", "content" => "conflict"}
  end

  def observe(event, measurements, metadata, owner),
    do: send(owner, {event, metadata, measurements})

  test "batch compensation follows confirmation order, skips uncertain calls and drains a failed undo" do
    parent = self()
    # Release the slow first entry only after the faster second entry's worker
    # has published its receipt to the stream and exited.
    id = make_ref()
    :ok = :telemetry.attach(id, [:exagent, :run, :stop], &__MODULE__.watch_confirmation/4, parent)
    on_exit(fn -> :telemetry.detach(id) end)

    slow =
      tool(fn _ ->
        send(parent, {:slow, self()})

        receive do
          :release -> "first"
        end
      end)

    fast = tool(fn _ -> "second" end)
    unknown = tool(fn _ -> {:unknown, :lost} end)

    undo =
      tool(fn %{"label" => label} ->
        send(parent, {:undo, label})
        if label == "first", do: {:unknown, :lost_ack}, else: true
      end)

    comp = [compensate: {undo, fn receipt -> %{label: receipt.content} end}]

    task =
      Task.async(fn ->
        Tool.execute_many([{slow, %{}, comp}, {fast, %{}, comp}, {unknown, %{}, comp}])
      end)

    assert_receive {:slow, slow_pid}, 1_000
    assert_receive {:confirmed_owner, worker}, 1_000
    ref = Process.monitor(worker)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 1_000
    send(slow_pid, :release)

    assert {:error,
            %{
              confirmed: [0, 1],
              unknown: [2],
              failed: [],
              compensations: [{0, %{status: :unknown}}, {1, %{status: :succeeded}}]
            }} = Task.await(task)

    assert_receive {:undo, "first"}
    assert_receive {:undo, "second"}
    refute_received {:undo, _}
  end

  def watch_confirmation(_, _, %{standalone: true}, parent),
    do: send(parent, {:confirmed_owner, self()})

  def watch_confirmation(_, _, _, _), do: :ok

  test "chain maps initial input and earlier receipts, and stops on every non-success" do
    apply = tool(fn %{"value" => v} -> v + 1 end)
    first = {apply, fn initial, [] -> initial end}
    next = {apply, fn %{value: 1}, [r] -> %{value: r.content} end}
    assert {:ok, %{receipts: [_, %{content: 3}]}} = Tool.chain([first, next], %{value: 1})

    for {call, status} <- [
          {fn _ -> {:tool_error, "missing"} end, :tool_error},
          {fn _ -> {:unknown, :lost} end, :unknown},
          {fn _ -> {:retry, "invalid"} end, :validation_error}
        ] do
      assert {:error, %{receipts: [_, %{status: ^status}, %{status: :not_executed}]}} =
               Tool.chain([first, {tool(call), fn _, _ -> %{} end}, next], %{value: 1})
    end
  end

  test "an omitted confirmed result preserves its effect status and fails a batch" do
    big = tool(fn _ -> String.duplicate("x", 1_200_000) end)

    assert {:error,
            %{
              confirmed: [0],
              receipts: [%{status: :succeeded, payload_omitted: %{}, reason: reason}]
            }} =
             Tool.execute_many([{big, %{}}])

    assert reason != nil
  end
end
