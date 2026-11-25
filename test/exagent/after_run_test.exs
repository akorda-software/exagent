defmodule ExAgent.AfterRunTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  alias ExAgent.{
    Coordination,
    Permissions,
    Result,
    RunError,
    SequenceApprovalFixture,
    Store,
    Tool
  }

  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: Model

  defmodule Observer do
    use ExAgent.Capability
    defstruct [:owner, :name, :failure]

    @impl true
    def after_run(cap, terminal) do
      send(cap.owner, {:observed, cap.name, terminal})

      case cap.failure do
        :raise ->
          raise "private observer message"

        :throw ->
          throw("private observer message")

        :exit ->
          exit("private observer message")

        :wait ->
          send(cap.owner, {:waiting, self(), Process.get(:"$callers"), Process.get(:private_key)})

          receive do
            :release -> :ok
          end

        nil ->
          {:error, :ignored}
      end
    end
  end

  defp observer(name, failure \\ nil), do: %Observer{owner: self(), name: name, failure: failure}

  defp call(name, args),
    do: {:tool_calls, [%ToolCall{tool_name: name, args: args, tool_call_id: "call"}]}

  def telemetry(_, _, %{agent: "observer-order"}, owner), do: send(owner, :closed)
  def telemetry(_, _, _, _), do: :ok

  test "blocked observers release both terminals and allow the next capability to run" do
    for mode <- [:sync, :stream] do
      agent = ExAgent.new(model: "test", capabilities: [observer(:last), observer(:first, :wait)])

      task =
        Task.async(fn ->
          Process.put(:private_key, :private)

          case mode do
            :sync -> ExAgent.run(agent, "go")
            :stream -> Enum.at(ExAgent.run_stream(agent, "go"), -1)
          end
        end)

      assert_receive {:waiting, pid, [owner | _], nil}, 2000
      assert owner == task.pid
      refute pid == owner
      monitor = Process.monitor(pid)
      assert {tag, %Result{} = result} = Task.await(task, 1500)
      assert tag in [:ok, :result]
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}
      assert_received {:observed, :last, ^result}
    end
  end

  def hold_admission(_, _, %{agent: "admission-crash", run_id: id}, owner) do
    send(owner, {:admitted, self(), id})

    receive do
      :release -> :ok
    end
  end

  def hold_admission(_, _, _, _), do: :ok

  test "worker loss during run start delivers a failed terminal before any public progress" do
    id = make_ref()
    :ok = :telemetry.attach(id, [:exagent, :run, :start], &__MODULE__.hold_admission/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    owner = self()
    agent = ExAgent.new(name: "admission-crash", model: "test", capabilities: [observer(:leaf)])

    task =
      Task.async(fn ->
        ExAgent.run_stream(agent, "go", on_progress: fn _ -> send(owner, :progress) end)
        |> Enum.to_list()
      end)

    assert_receive {:admitted, worker, run_id}, 2000
    Process.exit(worker, :kill)

    assert [{:error, %RunError{reason: {:worker_exit, :killed}, partial: partial} = terminal}] =
             Task.await(task)

    assert %{run_id: ^run_id, status: :failed, usage_status: :partial, request_count: 0} = partial
    assert_received {:observed, :leaf, ^terminal}
    refute_received {:observed, _, _}
    refute_received :progress
  end

  test "after_run sees the actual terminal after stop, in reverse order, and isolates failures" do
    id = make_ref()
    :ok = :telemetry.attach(id, [:exagent, :run, :stop], &__MODULE__.telemetry/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    agent =
      ExAgent.new(
        name: "observer-order",
        model: %Model{label: "accepted"},
        capabilities: [
          observer(:outer),
          observer(:raised, :raise),
          observer(:thrown, :throw),
          observer(:exited, :exit)
        ]
      )

    log =
      capture_log(fn ->
        assert {:ok, %Result{output: "accepted"} = result} = ExAgent.run(agent, "go")
        assert_receive first_message
        assert first_message == :closed

        for name <- [:exited, :thrown, :raised, :outer] do
          assert_receive {:observed, actual, ^result}
          assert actual == name
        end

        refute_received {:observed, _, _}
      end)

    assert log =~ "after_run"
    refute log =~ "private observer message"
  end

  test "lazy streams observe exactly the error the consumer receives, even after worker death" do
    for failure <- [fn _, _ -> raise "script" end, fn _, _ -> Process.exit(self(), :kill) end] do
      agent = ExAgent.new(model: %Model{script: [failure]}, capabilities: [observer(:stream)])
      stream = ExAgent.run_stream(agent, "go")
      refute_received {:observed, _, _}
      assert {:error, %RunError{} = error} = Enum.at(stream, -1)
      assert_received {:observed, :stream, ^error}
      refute_received {:observed, _, _}
    end
  end

  test "a delegated attempt invokes the child's observers with the child's lineage" do
    child = ExAgent.new(model: "test", capabilities: [observer(:child)])

    parent =
      ExAgent.new(
        model: %Model{script: [call("delegate", %{"prompt" => "hi"}), "done"]},
        capabilities: [observer(:parent)],
        tools: [Coordination.delegation_tool(child)]
      )

    assert {:ok, %Result{run_id: id} = result} = ExAgent.run(parent, "go")
    assert_receive {:observed, first, %Result{parent_run_id: ^id}}
    assert first == :child
    assert_received {:observed, :parent, ^result}
    refute_received {:observed, _, _}
  end

  test "a confirmed pause and admitted resume each notify once; a stale reference never replays" do
    start_supervised!({Store.ETS, table: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "observer")

    config =
      Map.merge(SequenceApprovalFixture.config(store), %{
        definition: %{"id" => "observer", "version" => "1"},
        model_ref: %{"id" => "model", "version" => "1"},
        model_codec: %{
          dump: fn m -> {:ok, %{"index" => m.index}} end,
          load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
        }
      })

    tool =
      Tool.new(
        name: "echo",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ -> "ok" end
      )

    agent =
      ExAgent.new(
        model: %Model{script: [call("echo", %{}), "done"]},
        tools: [tool],
        capabilities: [observer(:durable)]
      )

    opts = [continuation: config, permissions: Permissions.new!(rules: [{"echo", :ask}])]
    assert {:ok, %Result{status: :paused} = paused} = ExAgent.run(agent, "hi", opts)
    assert_received {:observed, :durable, ^paused}
    {:ok, record} = Store.load_record(store, :agent, "run")
    [{id, _}] = Map.to_list(record["execution"]["progress"]["approvals"])
    {:ok, %{record: decided}} = SequenceApprovalFixture.decide(store, record, id)
    ref = SequenceApprovalFixture.reference(decided)

    assert {:result, %Result{output: "done"} = done} =
             Enum.at(ExAgent.resume_stream(agent, ref, opts), -1)

    assert_received {:observed, :durable, ^done}
    assert paused.run_id == done.run_id and paused.attempt_id != done.attempt_id
    assert {:error, %RunError{reason: :continuation_conflict}} = ExAgent.resume(agent, ref, opts)
    refute_received {:observed, _, _}
  end
end
