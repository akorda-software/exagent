defmodule ExAgent.FlowApprovalDrainTest do
  use ExUnit.Case, async: true

  alias ExAgent.Coordination.Flow
  alias ExAgent.Continuation.{Record, Transition}
  alias ExAgent.{Continuation, Permissions, Store, Tool}
  alias ExAgent.Message.Part.ToolCall

  defmodule FatalAfter do
    use ExAgent.Capability
    defstruct []
    def after_tool_call(_, _, _, _), do: raise("confirmed A wrapper failure")
  end

  defmodule Journal do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record(c, key), do: Store.ETS.load_record(c.table, key)
    def scan_records(c, namespace, query), do: Store.ETS.scan_records(c.table, namespace, query)

    def transition(c, key, revision, command) do
      current =
        case load_record(c, key) do
          {:ok, record} -> record
          _ -> nil
        end

      frame = current && current["execution"]["progress"]["runtime"]
      payload = command["payload"]

      target =
        is_map(frame) and frame["frontier"]["epoch"] == 2 and
          frame["frontier"]["reason"] == "approval" and payload["call_id"] == "b1"

      mode =
        Agent.get_and_update(c.control, fn state ->
          state =
            if target and command["operation"] == "call_prepared",
              do: Map.put(state, :capture, {current, key, revision, command}),
              else: state

          if target and command["operation"] == state[:operation] and state[:used] != true,
            do: {state[:mode], Map.put(state, :used, true)},
            else: {nil, state}
        end)

      result =
        if mode == :before,
          do: {:error, :before_commit},
          else: Store.ETS.transition(c.table, key, revision, command)

      if mode == :after and match?({:ok, _}, result), do: {:error, :lost_ack}, else: result
    end
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp codec do
    %{
      dump: fn m -> {:ok, %{"index" => m.index}} end,
      load: fn m, d -> {:ok, %{m | index: d["index"]}} end
    }
  end

  defp call(name, id, args \\ %{}),
    do: %ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp tool(owner, name) do
    Tool.new(
      name: name,
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object"},
      call: fn _ ->
        send(owner, {:effect, name, self()})
        {:ok, "#{name} confirmed"}
      end
    )
  end

  defp branch(id, script, tools) do
    %{
      id: id,
      agent: ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: tools),
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: codec()
    }
  end

  defp definition(owner, opts \\ []) do
    initial = fn name, tool_call ->
      fn _, _ ->
        hold(owner, {:initial_model, name})
        {:tool_calls, [tool_call]}
      end
    end

    a =
      branch(
        "A",
        [initial.("A", call("a1", "a1")), {:tool_calls, [call("a2", "a2")]}, "A done"],
        [tool(owner, "a1"), tool(owner, "a2")]
      )

    a = if opts[:fatal], do: %{a | agent: %{a.agent | capabilities: [%FatalAfter{}]}}, else: a
    b_tool = opts[:b_tool] || tool(owner, "b1")
    b_call = call(b_tool.name, "b1", opts[:b_args] || %{})
    b = branch("B", [initial.("B", b_call), "B done"], [b_tool])

    flow =
      Flow.new(
        id: "approval-drain",
        version: "1",
        kind: :parallel,
        failure_policy: if(opts[:fatal], do: :fail_fast, else: :collect),
        max_concurrency: 2,
        steps: [a, b]
      )

    flow
  end

  defp reference(record) do
    %{
      version: 1,
      id: "flow",
      record_id: record["record_id"],
      revision: record["revision"],
      run_id: record["execution"]["run_id"]
    }
  end

  defp stored(c) do
    {:ok, record} = Store.load_record(c.store, :agent, "flow")
    assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})
    record
  end

  defp approve_all(c, record) do
    Enum.reduce(record["execution"]["progress"]["approvals"], record, fn {id, approval},
                                                                         current ->
      if is_nil(approval["decision"]) do
        {:ok, %{record: next}} =
          ExAgent.Test.Review.decide(c.store, "flow", :approve,
            record_id: current["record_id"],
            revision: current["revision"],
            operation_id: "approve-#{current["revision"]}",
            actor: "human",
            authorize: fn actor, _, _ -> {:ok, actor} end,
            approval_id: id,
            payload_hash: approval["payload_hash"]
          )

        next
      else
        current
      end
    end)
  end

  defp options(c),
    do: [
      continuation: c.config,
      step_options: %{"A" => [permissions: c.permissions], "B" => [permissions: c.permissions]}
    ]

  defp hold(owner, signal) do
    ref = Process.monitor(owner)
    send(owner, {signal, {self(), ref}})

    receive do
      {:release, ^ref} -> Process.demonitor(ref, [:flush])
      {:DOWN, ^ref, :process, ^owner, _} -> Process.exit(self(), :kill)
    end
  end

  defp release({pid, ref}), do: send(pid, {:release, ref})

  # ExUnit bounds the test as a whole. A completed Flow cannot send more signals.
  defp await_signal(%Task{ref: ref}, signal) do
    receive do
      {^signal, value} ->
        value

      {^ref, {:ok, result}} ->
        flunk("Flow reached #{result.status} before #{inspect(signal)}")

      {^ref, {:error, error}} ->
        flunk("Flow failed before #{inspect(signal)} (#{inspect(error.reason)})")
    end
  end

  defp first_round(c, flow, opts) do
    task = Task.async(fn -> Flow.run(flow, "input", opts) end)
    {a_pid, _} = a = await_signal(task, {:initial_model, "A"})
    {b_pid, _} = b = await_signal(task, {:initial_model, "B"})
    release(a)
    release(b)

    assert {:ok, %{status: :paused, request_count: 2, tool_calls: 2}} =
             Task.await(task, :infinity)

    refute Process.alive?(a_pid)
    refute Process.alive?(b_pid)
    refute_received {:effect, _, _}
    record = stored(c)
    assert map_size(record["execution"]["progress"]["approvals"]) == 2
    approve_all(c, record)
  end

  defp gate_progress(owner, signal, observe \\ fn _ -> :ok end) do
    started = :atomics.new(1, [])

    fn progress ->
      if :atomics.exchange(started, 1, 1) == 0, do: hold(owner, signal)
      observe.(progress)
    end
  end

  defp gated_resume(c, flow, ready, opts, event \\ :paused) do
    owner = self()

    a_progress =
      gate_progress(owner, :a_waiting, fn %{status: status} ->
        if status != :running, do: send(owner, {:a_terminal, status})
      end)

    b_progress = gate_progress(owner, :b_waiting)

    step_options =
      opts[:step_options]
      |> Map.update!("A", &Keyword.put(&1, :on_progress, a_progress))
      |> Map.update!("B", &Keyword.put(&1, :on_progress, b_progress))

    task =
      Task.async(fn ->
        Flow.resume(flow, reference(ready), Keyword.put(opts, :step_options, step_options))
      end)

    # Both workers must be admitted before A can open the new drain.
    {a_pid, _} = a = await_signal(task, :a_waiting)
    b = await_signal(task, :b_waiting)
    a_monitor = Process.monitor(a_pid)
    release(a)
    assert ^event = await_signal(task, :a_terminal)

    receive do
      {:DOWN, ^a_monitor, :process, ^a_pid, :normal} ->
        :ok

      {:DOWN, ^a_monitor, :process, ^a_pid, reason} ->
        flunk("Branch A exited: #{inspect(reason)}")
    end

    assert_received {:effect, "a1", effect_pid}
    refute Process.alive?(effect_pid)
    middle = stored(c)
    assert middle["execution"]["lease_until"] > System.system_time(:millisecond)
    assert middle["execution"]["progress"]["runtime"]["frontier"]["state"] == "draining"
    {task, b, middle}
  end

  defp recover(c, stopped) do
    # The writer and workers have stopped. Expire the lease in the private
    # journal after exercising the checkpoint retry with a live claim.
    key = {c.store.namespace, :agent, "flow"}
    {:ok, physical} = Record.key(key)
    expired = put_in(stopped, ["execution", "lease_until"], stopped["updated_at"])
    {:ok, bytes} = Record.encode(expired, key)
    true = :ets.insert(__MODULE__, {physical, bytes})

    {:ok, %{record: ready}} =
      Continuation.recover(c.store, "flow",
        record_id: stopped["record_id"],
        revision: stopped["revision"],
        operation_id: "recover-#{stopped["revision"]}",
        actor: "host",
        authorize: fn actor, _, _ -> {:ok, actor} end,
        diagnostics: true
      )

    ready
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    control = start_supervised!({Agent, fn -> %{} end}, id: :journal_control)
    store = Store.scoped({Journal, %{table: __MODULE__, control: control}}, "flow-approval-drain")

    %{
      store: store,
      control: control,
      permissions: Permissions.new!(default: :ask),
      config: %{
        store: store,
        id: "flow",
        policy: ref("policy"),
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 30_000
      }
    }
  end

  test "an approved branch drains its older ask after a sibling opens a new ask", c do
    flow = definition(self())
    opts = options(c)
    ready = first_round(c, flow, opts)
    {task, {b_pid, _} = b, _} = gated_resume(c, flow, ready, opts)
    release(b)
    assert {:ok, second} = Task.await(task, :infinity)
    assert second.status == :paused and second.request_count == 4 and second.tool_calls == 3
    refute Process.alive?(b_pid)
    assert_received {:effect, "b1", effect_pid}
    refute Process.alive?(effect_pid)
    refute_received {:effect, _, _}
    pending = stored(c)
    approvals = pending["execution"]["progress"]["approvals"]
    assert map_size(approvals) == 3

    assert Map.take(approvals, Map.keys(ready["execution"]["progress"]["approvals"])) ===
             ready["execution"]["progress"]["approvals"]

    assert {:error, %ExAgent.RunError{reason: {:continuation_not_ready, :pending}}} =
             Flow.resume(flow, reference(pending), opts)

    assert stored(c) === pending
    refute_received {:effect, _, _}
    ready = approve_all(c, pending)
    assert {:ok, result} = Flow.resume(flow, reference(ready), opts)
    assert result.status == :succeeded and result.request_count == 5 and result.tool_calls == 3
    assert_received {:effect, "a2", pid}
    refute Process.alive?(pid)
    refute_received {:effect, _, _}
    assert stored(c)["execution"]["state"] == "completed"
  end

  test "current deny overrides an older approval while another branch awaits a new decision", c do
    flow = definition(self())
    opts = options(c)
    ready = first_round(c, flow, opts)

    deny_opts =
      Keyword.put(opts, :step_options, %{
        "A" => [permissions: c.permissions],
        "B" => [permissions: Permissions.new!(default: :deny)]
      })

    {task, b, _} = gated_resume(c, flow, ready, deny_opts)
    release(b)
    assert {:ok, %{status: :paused}} = Task.await(task, :infinity)
    refute_received {:effect, "b1", _}
    pending = stored(c)
    frame = pending["execution"]["progress"]["runtime"]

    [{_, batch}] =
      Enum.filter(frame["tool_batches"], fn {_, batch} -> Map.has_key?(batch["calls"], "b1") end)

    assert batch["calls"]["b1"]["source"] == %{"kind" => "host", "reason" => "permission_denied"}
    ready = approve_all(c, pending)
    assert {:ok, %{status: :succeeded}} = Flow.resume(flow, reference(ready), deny_opts)
    assert_received {:effect, "a2", _}
    refute_received {:effect, _, _}
    stored(c)
  end

  test "exact args, epoch, attempt, fence, suspended nodes and paused records still reject preparation",
       c do
    flow = definition(self())
    opts = options(c)
    ready = first_round(c, flow, opts)
    {task, b, _} = gated_resume(c, flow, ready, opts)
    release(b)
    assert {:ok, %{status: :paused}} = Task.await(task, :infinity)
    {current, key, revision, command} = Agent.get(c.control, & &1.capture)
    now = current["updated_at"]
    assert :ok = Record.validate(current, key)
    assert {:ok, %{replayed: false}} = Transition.apply(current, key, revision, command, now)

    for {field, value} <- [
          {"args", %{"changed" => true}},
          {"epoch", 999},
          {"attempt_id", "old-attempt"},
          {"fence", 999},
          {"request_id", "other-request"}
        ] do
      changed = put_in(command, ["payload", field], value)
      assert {:error, _} = Transition.apply(current, key, revision, changed, now)
    end

    frame = current["execution"]["progress"]["runtime"]
    {a_id, a} = Enum.find(frame["children"], fn {_, node} -> node["link"]["step_id"] == "A" end)
    assert a["status"] == "suspended"

    suspended =
      command
      |> put_in(["payload", "run_id"], a_id)
      |> put_in(["payload", "request_id"], a["frame"]["model_request_id"])
      |> put_in(["payload", "call_id"], "a2")

    assert {:error, :invalid_frame10_transition} =
             Transition.apply(current, key, revision, suspended, now)

    pending = stored(c)

    assert {:error, :operation_conflict} =
             Transition.apply(pending, key, pending["revision"], command, pending["updated_at"])

    paused_command = Map.put(command, "operation_id", "paused-unauthorized")

    assert {:error, :stale_owner} =
             Transition.apply(
               pending,
               key,
               pending["revision"],
               paused_command,
               pending["updated_at"]
             )

    assert_received {:effect, "b1", _}
    refute_received {:effect, _, _}
    ready = approve_all(c, pending)
    assert {:ok, %{status: :succeeded}} = Flow.resume(flow, reference(ready), opts)
    assert_received {:effect, "a2", _}
    refute_received {:effect, _, _}
    closed = stored(c)
    closed_command = Map.put(command, "operation_id", "closed-unauthorized")

    assert {:error, :stale_owner} =
             Transition.apply(
               closed,
               key,
               closed["revision"],
               closed_command,
               closed["updated_at"]
             )
  end

  test "a confirmed fatal drain never admits an older approved sibling", c do
    flow = definition(self(), fatal: true)
    opts = options(c)
    ready = first_round(c, flow, opts)
    {task, {b_pid, _} = b, middle} = gated_resume(c, flow, ready, opts, :failed)
    assert middle["execution"]["progress"]["runtime"]["frontier"]["reason"] == "fatal"
    release(b)
    assert {:error, %ExAgent.RunError{partial: partial}} = Task.await(task, :infinity)
    assert partial.status == :failed
    refute Process.alive?(b_pid)
    refute_received {:effect, _, _}
    closed = stored(c)
    assert closed["execution"]["state"] == "failed"
    assert Enum.all?(closed["execution"]["effects"], fn {_, e} -> e["state"] == "confirmed" end)
  end

  for {operation, mode} <- [
        {"call_prepared", :before},
        {"call_prepared", :after},
        {"begin_effect", :after}
      ] do
    @tag operation: operation, fault_mode: mode
    test "#{operation} #{mode}: exact checkpoint replay performs no IO and explicit recovery preserves effect authority",
         c do
      flow = definition(self())

      opts =
        if c.operation == "begin_effect",
          do: options(%{c | config: Map.put(c.config, :active_time_limit_ms, 50_000)}),
          else: options(c)

      ready = first_round(c, flow, opts)
      Agent.update(c.control, &Map.merge(&1, %{operation: c.operation, mode: c.fault_mode}))

      {task, {b_pid, _} = b, _} = gated_resume(c, flow, ready, opts)
      release(b)
      assert {:error, %ExAgent.RunError{partial: partial}} = Task.await(task, :infinity)
      refute Process.alive?(b_pid)
      operation = c.operation
      token = partial.continuation_checkpoint

      assert %{"command" => %{"operation" => ^operation, "payload" => %{"call_id" => "b1"}}} =
               token

      stopped = stored(c)
      assert stopped["execution"]["state"] == "claimed"
      refute_received {:effect, _, _}
      assert {:ok, _} = Continuation.retry_checkpoint(c.store, token)
      replayed = stored(c)
      refute_received {:effect, _, _}

      if c.operation == "begin_effect" do
        assert Record.unresolved?(replayed["execution"])
        recovered = recover(c, replayed)
        assert recovered["execution"]["state"] == "uncertain"
        assert recovered["execution"]["effects"] === replayed["execution"]["effects"]
        budget = recovered["execution"]["progress"]["active_budget"]
        assert budget["limit_ms"] == 50_000 and budget["remaining_ms"] == 0
        assert budget["reserved_ms"] == nil and budget["refund_at"] == nil

        assert {:error, %ExAgent.RunError{reason: {:continuation_not_ready, :uncertain}}} =
                 Flow.resume(flow, reference(recovered), opts)

        assert stored(c) === recovered
        refute_received {:effect, _, _}
      else
        refute Record.unresolved?(replayed["execution"])
        recovered = recover(c, replayed)
        assert recovered["execution"]["state"] == "ready"
        assert recovered["execution"]["effects"] === replayed["execution"]["effects"]

        assert {:ok, %{status: :paused, request_count: 4, tool_calls: 3}} =
                 Flow.resume(flow, reference(recovered), opts)

        assert_received {:effect, "b1", pid}
        refute Process.alive?(pid)
        refute_received {:effect, _, _}
        pending = stored(c)
        ready = approve_all(c, pending)

        assert {:ok, %{status: :succeeded, request_count: 5, tool_calls: 3}} =
                 Flow.resume(flow, reference(ready), opts)

        assert_received {:effect, "a2", _}
        refute_received {:effect, _, _}
        closed = stored(c)

        assert Map.take(closed["execution"]["effects"], Map.keys(stopped["execution"]["effects"])) ===
                 stopped["execution"]["effects"]
      end
    end
  end

  test "an approved delegate can attach and pause its own ask during the newer sibling drain",
       c do
    owner = self()

    delegate =
      ExAgent.Coordination.delegation_tool(fn _, _ -> flunk("durable builder replay") end,
        name: "delegate",
        prompt_arg: "task",
        continuation: %{
          definition: ref("D"),
          policy: ref("policy"),
          model_ref: ref("model"),
          model_codec: codec()
        }
      )

    child =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [
            {:tool_calls, [call("d1", "d1")]},
            "D done"
          ]
        },
        tools: [tool(owner, "d1")]
      )

    catalog = [
      %{
        definition: ref("D"),
        policy: ref("policy"),
        model_ref: ref("model"),
        load: fn _, _ ->
          {:ok, child, [permissions: Permissions.new!(default: :ask)], %{model_codec: codec()}}
        end
      }
    ]

    flow = definition(owner, b_tool: delegate, b_args: %{"task" => "D input"})
    opts = Keyword.put(options(c), :delegate_definitions, catalog)
    ready = first_round(c, flow, opts)
    {task, {b_pid, _} = b, _} = gated_resume(c, flow, ready, opts)
    release(b)

    assert {:ok, %{status: :paused, request_count: 4, tool_calls: 4}} =
             Task.await(task, :infinity)

    refute Process.alive?(b_pid)
    refute_received {:effect, _, _}
    pending = stored(c)
    assert map_size(pending["execution"]["progress"]["approvals"]) == 4
    ready = approve_all(c, pending)

    assert {:ok, %{status: :succeeded, request_count: 7, tool_calls: 4}} =
             Flow.resume(flow, reference(ready), opts)

    assert_received {:effect, "a2", pid_a}
    assert_received {:effect, "d1", pid_d}
    refute Process.alive?(pid_a)
    refute Process.alive?(pid_d)
    refute_received {:effect, _, _}
    stored(c)
  end
end
