defmodule ExAgent.EventActorsTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Coordination.Actors, Jobs}
  alias ExAgent.Coordination.Actors.Ingress

  defmodule Counter do
    @behaviour ExAgent.Coordination.Actor

    @impl true
    def init(observer), do: %{observer: observer, count: 0, log: [], applied_jobs: 0}

    @impl true
    def handle_signal(:increment, _, state), do: {%{state | count: state.count + 1}, []}

    def handle_signal(:record, value, state), do: {%{state | log: state.log ++ [value]}, []}

    def handle_signal(:directive, directive, state), do: {state, [directive]}

    def handle_signal(:work, {tag, opts}, state) when is_list(opts) do
      {fun, job_opts} =
        Keyword.pop_lazy(opts, :fun, fn ->
          observer = state.observer

          fn ->
            send(observer, {:working, tag, self()})

            receive do
              :complete -> {:ok, Keyword.get(opts, :result, "done")}
              {:return, value} -> value
            end
          end
        end)

      job_opts = Keyword.delete(job_opts, :result)
      {state, [{:job, tag, "slow job", fun, job_opts}]}
    end

    def handle_signal(:work, ref, state) do
      observer = state.observer

      work = fn ->
        send(observer, {:working, self()})

        receive do
          :complete -> {:ok, "done"}
        end
      end

      {state, [{:job, ref, "slow job", work, []}]}
    end

    def handle_signal(:relay, target, state), do: {state, [{:send, target, {:increment, nil}}]}

    def handle_signal(:relay_batch, {target, values}, state) do
      directives = Enum.map(values, fn value -> {:send, target, {:record, value}} end)
      {state, directives}
    end

    def handle_signal(:spawn_child, {tag, id}, state) do
      {state, [{:spawn, tag, id, __MODULE__, state.observer, :stop, :temporary}]}
    end

    def handle_signal(:stop_child, tag, state) do
      {state, [{:stop_child, tag}]}
    end

    def handle_signal(:job_finished, %{tag: :first} = result, state) do
      send(state.observer, {:finished, result})
      {state, [{:job, :second, "next job", fn -> {:ok, "next"} end, []}]}
    end

    def handle_signal(:job_finished, result, state) do
      send(state.observer, {:finished, result})
      {%{state | applied_jobs: state.applied_jobs + 1}, []}
    end

    def handle_signal(:job_failed, %{tag: :chain_from_failure} = result, state) do
      send(state.observer, {:failed, result})
      {state, [{:job, :recovered, "recovery job", fn -> {:ok, "recovered"} end, []}]}
    end

    def handle_signal(:job_failed, result, state) do
      send(state.observer, {:failed, result})
      {state, []}
    end

    def handle_signal(:directive_failed, error, state) do
      send(state.observer, {:rejected, error})
      {state, []}
    end

    def handle_signal(_, _, state), do: {state, []}
  end

  defp new_runtime(opts \\ []) do
    suffix = System.unique_integer([:positive])
    jobs_opts = Keyword.get(opts, :jobs_opts, max_running: 1)
    max_pending = Keyword.get(opts, :max_pending, 1)
    timeout = Keyword.get(opts, :timeout, 5_000)

    runtime = %Actors{
      registry: Module.concat(__MODULE__, :"Registry_#{suffix}"),
      supervisor: Module.concat(__MODULE__, :"Supervisor_#{suffix}"),
      jobs: Module.concat(__MODULE__, :"Jobs_#{suffix}"),
      max_pending: max_pending,
      timeout: timeout,
      checkpoint_store: Keyword.get(opts, :checkpoint_store)
    }

    unless Keyword.get(opts, :skip_jobs, false) do
      start_supervised!(
        Supervisor.child_spec({Jobs, Keyword.put(jobs_opts, :name, runtime.jobs)},
          id: runtime.jobs
        )
      )
    end

    start_supervised!(Supervisor.child_spec({Actors, runtime}, id: runtime.supervisor))
    runtime
  end

  # B2/F06: the started runtime's configuration is authoritative, so a request
  # that needs its own deadline uses the internal path with that deadline
  # instead of a modified %Actors{} struct.
  defp call_within(runtime, id, type, payload, timeout),
    do: Ingress.deliver(%{Actors.resolve(runtime) | timeout: timeout}, id, type, payload, :call)

  defp snapshot_within(runtime, id, timeout),
    do: GenServer.call(Actors.whereis(runtime, id), :snapshot, timeout)

  defp hibernate_within(runtime, id, save, timeout) do
    deadline = ExAgent.CallTimeout.deadline(timeout)
    GenServer.call(Actors.whereis(runtime, id), {:hibernate, save, deadline}, timeout)
  catch
    :exit, {_reason, {GenServer, :call, _}} -> {:error, :delivery_unconfirmed}
  end

  defp await_until(fun, attempts \\ 200)
  defp await_until(_, 0), do: flunk("condition not reached")

  defp await_until(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(5)
      await_until(fun, attempts - 1)
    end
  end

  defp gate_pid(runtime, id) do
    [{_actor, %{pid: gate}}] = Registry.lookup(runtime.registry, {:actor, runtime.partition, id})
    gate
  end

  defp ownership_pid(runtime) do
    [{authority, _}] = Registry.lookup(runtime.registry, :ownership)
    authority
  end

  defp await_request(actor, kind) do
    await_until(fn ->
      {:messages, messages} = Process.info(actor, :messages)

      Enum.any?(messages, fn
        {:"$gen_call", _, request} when is_tuple(request) -> elem(request, 0) == kind
        _ -> false
      end)
    end)
  end

  defp observe(event, actor_id) do
    handler = make_ref()
    topic = [:exagent, :actor, event]
    :ok = :telemetry.attach(handler, topic, &__MODULE__.on_event/4, {self(), actor_id})
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def on_event([:exagent, :actor, event], _, %{actor_id: id} = meta, {pid, id}),
    do: send(pid, {event, meta.outcome})

  def on_event(_, _, _, _), do: :ok

  setup do
    %{runtime: new_runtime()}
  end

  test "saturation rejects work and a signal waiting past its deadline does not free its slot early",
       %{runtime: runtime} do
    {:ok, actor} = Actors.start(runtime, "one", Counter, self())
    gate = gate_pid(runtime, "one")
    :erlang.trace(gate, true, [:send])
    :erlang.trace(actor, true, [:send])
    :sys.suspend(actor)

    try do
      # B2/F06: only the started runtime's config counts, so the caller's
      # shorter deadline goes through the per-call path the Bus uses.
      caller =
        Task.async(fn -> Actors.dispatch_within(runtime, "one", :increment, nil, 60) end)

      assert_receive {:trace, ^gate, :send,
                      {:ingress, token, ^gate, _, _, :dispatch, :increment, nil}, ^actor},
                     1_000

      assert {:error, :busy} = Actors.dispatch(runtime, "one", :increment, nil)
      assert {:message_queue_len, 1} = Process.info(actor, :message_queue_len)
      assert {:error, :delivery_unconfirmed} = Task.await(caller)

      # Slot stays occupied until actor dequeues the expired message.
      assert {:error, :busy} = Actors.dispatch(runtime, "one", :increment, nil)
      assert {:message_queue_len, 1} = Process.info(actor, :message_queue_len)

      :sys.resume(actor)

      assert_receive {:trace, ^actor, :send, {:ingress_done, ^token, {:error, :timeout}}, ^gate},
                     1_000
    after
      :erlang.trace(gate, false, [:all])
      :erlang.trace(actor, false, [:all])
      :sys.resume(actor)
    end

    await_until(fn -> :sys.get_state(gate).pending == %{} end)
    assert {:ok, %{data: %{count: 0}}} = Actors.snapshot(runtime, "one")
    assert {:ok, %{count: 1}} = Actors.call(runtime, "one", :increment, nil)
  end

  test "a stuck ingress gate respects the caller deadline and discards unapplied signals", %{} do
    runtime = new_runtime(timeout: 30)
    {:ok, _actor} = Actors.start(runtime, "receiver", Counter, self())
    gate = gate_pid(runtime, "receiver")
    :sys.suspend(gate)

    {result, elapsed_ms} =
      try do
        caller =
          Task.async(fn ->
            started = System.monotonic_time(:millisecond)
            res = Actors.dispatch(runtime, "receiver", :increment, nil)
            {res, System.monotonic_time(:millisecond) - started}
          end)

        {res, ms} = Task.await(caller, 200)
        assert {:message_queue_len, 1} = Process.info(gate, :message_queue_len)
        {res, ms}
      after
        :sys.resume(gate)
      end

    assert result == {:error, :delivery_unconfirmed}
    assert elapsed_ms < 150

    await_until(fn ->
      {:message_queue_len, 0} == Process.info(gate, :message_queue_len) and
        :sys.get_state(gate).pending == %{}
    end)

    assert {:ok, %{data: %{count: 0}}} = snapshot_within(runtime, "receiver", 1_000)

    assert {:ok, %{count: 1}} =
             call_within(runtime, "receiver", :increment, nil, 1_000)
  end

  test "a stuck target gate respects the relay deadline and reports directive failure", %{} do
    runtime = new_runtime(timeout: 100)
    {:ok, _} = Actors.start(runtime, "origin", Counter, self())
    {:ok, _} = Actors.start(runtime, "target", Counter, self())
    target_gate = gate_pid(runtime, "target")
    :sys.suspend(target_gate)

    try do
      # The caller abandons the origin before the origin's own relay attempt expires.
      assert {:error, :delivery_unconfirmed} =
               call_within(runtime, "origin", :relay, "target", 30)

      assert_receive {:rejected, %{target: {:send, "target"}, reason: :delivery_unconfirmed}},
                     1_000
    after
      :sys.resume(target_gate)
    end

    await_until(fn ->
      {:message_queue_len, 0} == Process.info(target_gate, :message_queue_len) and
        :sys.get_state(target_gate).pending == %{}
    end)

    assert {:ok, %{data: %{count: 0}}} = snapshot_within(runtime, "target", 1_000)
  end

  test "a caller dying before admission in a stuck gate does not apply its signal later", %{} do
    runtime = new_runtime(timeout: 5_000)
    {:ok, _actor} = Actors.start(runtime, "receiver", Counter, self())
    gate = gate_pid(runtime, "receiver")
    :sys.suspend(gate)

    try do
      {caller, ref} =
        spawn_monitor(fn -> Actors.dispatch(runtime, "receiver", :increment, nil) end)

      await_until(fn -> {:message_queue_len, 1} == Process.info(gate, :message_queue_len) end)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^caller, :killed}, 1_000
    after
      :sys.resume(gate)
    end

    await_until(fn ->
      {:message_queue_len, 0} == Process.info(gate, :message_queue_len) and
        :sys.get_state(gate).pending == %{}
    end)

    assert {:ok, %{data: %{count: 0}}} = Actors.snapshot(runtime, "receiver")
    assert {:ok, %{count: 1}} = Actors.call(runtime, "receiver", :increment, nil)
  end

  test "concurrent lookups share a checkpoint load failure" do
    observer = self()

    # B2/F06: the store is part of the started runtime, not of the caller's struct.
    runtime =
      new_runtime(
        checkpoint_store: %{
          load: fn _ ->
            send(observer, {:loading, self()})

            receive do
              :fail -> {:error, :storage_unavailable}
            end
          end
        }
      )

    authority = ownership_pid(runtime)
    :erlang.trace(authority, true, [:receive])

    first = Task.async(fn -> Actors.get_or_start(runtime, "one", Counter, observer) end)
    assert_receive {:loading, loader}, 1_000
    second = Task.async(fn -> Actors.get_or_start(runtime, "one", Counter, observer) end)

    from = second.pid

    assert_receive {:trace, ^authority, :receive,
                    {:"$gen_call", {^from, _}, {:activate, _, "one", Counter, ^observer}}},
                   1_000

    send(loader, :fail)
    assert {:error, :storage_unavailable} = Task.await(first)
    assert {:error, :storage_unavailable} = Task.await(second)
    assert Actors.whereis(runtime, "one") == nil
    refute_received {:loading, _}
    :erlang.trace(authority, false, [:all])
  end

  test "an abandoned queued signal holds its slot until dequeued and does not apply the transition",
       %{runtime: runtime} do
    {:ok, actor} = Actors.start(runtime, "one", Counter, self())
    gate = gate_pid(runtime, "one")
    :erlang.trace(gate, true, [:send])
    :erlang.trace(actor, true, [:send])
    :sys.suspend(actor)

    try do
      {caller, receipt} =
        spawn_monitor(fn -> Actors.dispatch(runtime, "one", :increment, nil) end)

      assert_receive {:trace, ^gate, :send,
                      {:ingress, token, ^gate, ^caller, _, :dispatch, :increment, nil}, ^actor},
                     1_000

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^receipt, :process, ^caller, :killed}, 1_000

      # Slot remains occupied while the queued message is still in actor's mailbox.
      assert {:error, :busy} = Actors.dispatch(runtime, "one", :increment, nil)
      assert {:message_queue_len, 1} = Process.info(actor, :message_queue_len)

      :sys.resume(actor)

      assert_receive {:trace, ^actor, :send, {:ingress_done, ^token, {:error, :timeout}}, ^gate},
                     1_000
    after
      :erlang.trace(gate, false, [:all])
      :erlang.trace(actor, false, [:all])
      :sys.resume(actor)
    end

    await_until(fn -> :sys.get_state(gate).pending == %{} end)
    assert {:ok, %{data: %{count: 0}}} = Actors.snapshot(runtime, "one")
    assert {:ok, %{count: 1}} = Actors.call(runtime, "one", :increment, nil)
  end

  test "relayed directives preserve FIFO ordering and report rejection", %{} do
    runtime = new_runtime(max_pending: 8)
    {:ok, _} = Actors.start(runtime, "sender", Counter, self())
    {:ok, _} = Actors.start(runtime, "receiver", Counter, self())

    values = [1, 2, 3, 4, 5, 6]
    assert {:ok, _} = Actors.call(runtime, "sender", :relay_batch, {"receiver", values})

    await_until(fn ->
      {:ok, %{data: %{log: log}}} = Actors.snapshot(runtime, "receiver")
      length(log) == length(values)
    end)

    assert {:ok, %{data: %{log: ^values}}} = Actors.snapshot(runtime, "receiver")
  end

  test "admitted relays survive sender hibernation and report the consumption outcome", %{
    runtime: runtime
  } do
    id = "target-after-sender-exit"
    observe(:signal, id)
    {:ok, actor} = Actors.start(runtime, id, Counter, self())
    {:ok, _} = Actors.start(runtime, "sender", Counter, self())
    :sys.suspend(actor)

    try do
      assert {:ok, _} = Actors.call(runtime, "sender", :relay, id)
      assert :ok = Actors.hibernate(runtime, "sender", fn _ -> :ok end)
    after
      :sys.resume(actor)
    end

    assert {:ok, %{data: %{count: 1}}} = Actors.snapshot(runtime, id)
    assert_receive {:signal, :accepted}
  end

  test "a live sender receives the timeout of an admitted relay" do
    runtime = new_runtime(timeout: 100)
    id = "expired-relay"
    observe(:signal, id)
    {:ok, actor} = Actors.start(runtime, id, Counter, self())
    {:ok, _} = Actors.start(runtime, "sender", Counter, self())
    :sys.suspend(actor)

    try do
      assert {:ok, _} = Actors.call(runtime, "sender", :relay, id)

      assert {:messages, [{:ingress, _, _, _, deadline, :relay, _, _}]} =
               Process.info(actor, :messages)

      await_until(fn -> ExAgent.CallTimeout.remaining(deadline) == 0 end)
    after
      :sys.resume(actor)
    end

    assert_receive {:signal, :timeout}
    assert_receive {:rejected, %{target: {:send, ^id}, reason: :timeout}}
    assert {:ok, %{data: %{count: 0}}} = Actors.snapshot(runtime, id)
  end

  test "target death settles every admitted relay before its gate exits" do
    runtime = new_runtime(max_pending: 2)
    {:ok, target} = Actors.start(runtime, "target", Counter, self())
    gate = gate_pid(runtime, "target")
    down = Process.monitor(gate)
    {:ok, _} = Actors.start(runtime, "sender", Counter, self())
    :sys.suspend(target)
    assert {:ok, _} = Actors.call(runtime, "sender", :relay_batch, {"target", [1, 2]})
    Process.exit(target, :kill)
    assert_receive {:DOWN, ^down, :process, ^gate, _}
    assert_receive {:rejected, %{target: {:send, "target"}, reason: :delivery_unconfirmed}}
    assert_receive {:rejected, %{target: {:send, "target"}, reason: :delivery_unconfirmed}}
  end

  test "a job completes at its key after crash recovery and blocks hibernation while pending", %{
    runtime: runtime
  } do
    {:ok, actor} = Actors.start(runtime, "one", Counter, self())
    assert :ok = Actors.dispatch(runtime, "one", :work, :review)
    assert_receive {:working, worker}, 1_000
    assert {:error, :jobs_pending} = Actors.hibernate(runtime, "one", fn _ -> :ok end)

    assert {:ok, %{count: 1}} = Actors.call(runtime, "one", :increment, nil)
    {:ok, _} = Actors.start(runtime, "other", Counter, self())
    assert :ok = Actors.dispatch(runtime, "other", :work, :busy)
    assert_receive {:rejected, %{target: {:job, :busy}, reason: :busy}}, 1_000

    monitor = Process.monitor(actor)
    Process.exit(actor, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^actor, :killed}, 1_000
    assert {:ok, replacement} = Actors.get_or_start(runtime, "one", Counter, self())
    assert replacement != actor
    assert {:error, :jobs_pending} = Actors.hibernate(runtime, "one", fn _ -> :ok end)
    send(worker, :complete)
    assert_receive {:finished, %{tag: :review, job: %{result: "done"}}}, 1_000
    assert :ok = Actors.hibernate(runtime, "one", fn _ -> :ok end)
  end

  test "explicit stop retires logical identity so a new actor reusing the key never inherits old jobs",
       %{} do
    runtime = new_runtime(jobs_opts: [max_running: 2], max_pending: 1)
    {:ok, original} = Actors.start(runtime, "one", Counter, self())
    assert :ok = Actors.dispatch(runtime, "one", :work, {:old_tag, id: "old-job", result: "old"})
    assert_receive {:working, :old_tag, old_worker}, 1_000

    original_gate = gate_pid(runtime, "one")
    gate_mon = Process.monitor(original_gate)
    assert :ok = Actors.stop(runtime, "one")
    assert_receive {:DOWN, ^gate_mon, :process, ^original_gate, :normal}, 1_000

    {:ok, fresh} = Actors.start(runtime, "one", Counter, self())
    assert fresh != original

    # Fresh actor is not blocked by old actor's in-flight job quota.
    assert :ok = Actors.dispatch(runtime, "one", :work, {:new_tag, id: "new-job", result: "new"})
    assert_receive {:working, :new_tag, new_worker}, 1_000

    refute Process.alive?(old_worker)

    {:ok, %{status: :cancelled, diagnostic: %{type: "actor_stopped"}}} =
      Jobs.wait(runtime.jobs, "old-job", 1_000)

    refute_receive {:finished, %{tag: :old_tag}}, 100
    refute_receive {:failed, %{tag: :old_tag}}, 50

    send(new_worker, :complete)
    assert_receive {:finished, %{tag: :new_tag, job: %{id: "new-job", result: "new"}}}, 1_000

    # A fresh actor can hibernate immediately after the previous owner's stop.
    assert :ok = Actors.dispatch(runtime, "one", :work, {:still_running, id: "still-running"})
    assert_receive {:working, :still_running, lingering_worker}, 1_000
    assert :ok = Actors.stop(runtime, "one")

    {:ok, fresh_two} = Actors.get_or_start(runtime, "one", Counter, self())
    assert fresh_two != fresh
    assert :ok = Actors.hibernate(runtime, "one", fn %{version: 1} -> :ok end)
    refute Process.alive?(lingering_worker)
    {:ok, %{status: :cancelled}} = Jobs.wait(runtime.jobs, "still-running", 1_000)
    refute_receive {:finished, %{tag: :still_running}}, 100
  end

  test "stopping a child retires its logical identity before a new child reuses the key", %{} do
    runtime = new_runtime(jobs_opts: [max_running: 2], max_pending: 2)
    {:ok, _} = Actors.start(runtime, "parent", Counter, self())
    assert {:ok, _} = Actors.call(runtime, "parent", :spawn_child, {:worker, "child"})
    await_until(fn -> is_pid(Actors.whereis(runtime, "child")) end)

    assert :ok = Actors.dispatch(runtime, "child", :work, {:old_child_job, id: "child-job-1"})
    assert_receive {:working, :old_child_job, old_worker}, 1_000

    assert {:ok, _} = Actors.call(runtime, "parent", :stop_child, :worker)
    await_until(fn -> Actors.whereis(runtime, "child") == nil end)

    assert {:ok, _} = Actors.call(runtime, "parent", :spawn_child, {:worker, "child"})
    await_until(fn -> is_pid(Actors.whereis(runtime, "child")) end)

    send(old_worker, :complete)
    {:ok, _} = Jobs.wait(runtime.jobs, "child-job-1", 1_000)
    refute_receive {:finished, %{tag: :old_child_job}}, 100
  end

  test "job completion stays bound to the admitted execution across FIFO eviction and ID reuse",
       %{} do
    runtime = new_runtime(jobs_opts: [max_running: 1, max_finished: 1], max_pending: 1)
    {:ok, actor} = Actors.start(runtime, "receiver", Counter, self())

    for {id, reuse?} <- [{"evicted", false}, {"reused", true}] do
      assert :ok =
               Actors.dispatch(
                 runtime,
                 "receiver",
                 :work,
                 {:original_tag, id: id, result: "original"}
               )

      assert_receive {:working, :original_tag, worker}, 1_000
      :sys.suspend(actor)

      try do
        send(worker, :complete)
        assert {:ok, %{result: "original"}} = Jobs.wait(runtime.jobs, id, 2_000)

        {:ok, filler} = Jobs.start(runtime.jobs, "evict", fn -> {:ok, "evict"} end)
        assert {:ok, %{result: "evict"}} = Jobs.wait(runtime.jobs, filler.id, 2_000)
        assert {:error, :not_found} = Jobs.status(runtime.jobs, id)

        if reuse? do
          {:ok, _} =
            Jobs.start(runtime.jobs, "unrelated job", fn -> {:ok, "replacement"} end, id: id)

          assert {:ok, %{result: "replacement"}} = Jobs.wait(runtime.jobs, id, 2_000)
        end
      after
        :sys.resume(actor)
      end

      assert_receive {:finished, %{tag: :original_tag, job: %{id: ^id, result: "original"}}},
                     1_000

      refute_receive {:finished, %{job: %{result: "replacement"}}}, 100
    end

    await_until(fn -> :sys.get_state(runtime.jobs).exec_watchers == %{} end)
  end

  test "suspending work supervisor before job admission never starts an unwatched job", %{} do
    runtime = new_runtime(jobs_opts: [max_running: 1, max_finished: 1], max_pending: 1)
    {:ok, _actor} = Actors.start(runtime, "receiver", Counter, self())
    [{work_supervisor, _}] = Registry.lookup(runtime.registry, :work)
    :sys.suspend(work_supervisor)

    dispatch =
      try do
        task =
          Task.async(fn ->
            Actors.call(
              runtime,
              "receiver",
              :work,
              {:original_tag, id: "gated", result: "original"}
            )
          end)

        refute_receive {:working, :original_tag, _}, 50
        assert {:error, :not_found} = Jobs.status(runtime.jobs, "gated")
        task
      after
        :sys.resume(work_supervisor)
      end

    assert_receive {:working, :original_tag, worker}, 1_000
    assert {:ok, _} = Task.await(dispatch)
    send(worker, :complete)

    assert_receive {:finished, %{tag: :original_tag, job: %{id: "gated", result: "original"}}},
                   1_000
  end

  test "hibernation rejects pending mailbox job delivery even after FIFO eviction from Jobs",
       %{} do
    runtime =
      new_runtime(jobs_opts: [max_running: 1, max_finished: 1], max_pending: 1, timeout: 80)

    observer = self()
    {:ok, actor} = Actors.start(runtime, "receiver", Counter, observer)
    observe(:job_stop, "receiver")

    assert :ok =
             Actors.dispatch(
               runtime,
               "receiver",
               :work,
               {:work, id: "original-job", result: "original"}
             )

    assert_receive {:working, :work, worker}, 1_000
    :sys.suspend(actor)

    hibernation =
      try do
        save = fn checkpoint ->
          send(observer, {:saved, checkpoint})
          :ok
        end

        task = Task.async(fn -> hibernate_within(runtime, "receiver", save, 3_000) end)

        await_request(actor, :hibernate)
        send(worker, :complete)
        await_request(actor, :actor_job)

        {:ok, filler} = Jobs.start(runtime.jobs, "evict", fn -> {:ok, "evict"} end)
        assert {:ok, %{result: "evict"}} = Jobs.wait(runtime.jobs, filler.id, 2_000)
        assert {:error, :not_found} = Jobs.status(runtime.jobs, "original-job")
        # The result is queued. Crossing the runtime timeout cannot settle it.
        refute_receive {:job_stop, _}, 2 * runtime.timeout
        task
      after
        :sys.resume(actor)
      end

    assert {:error, :jobs_pending} = Task.await(hibernation)
    refute_receive {:saved, _}, 50

    assert_receive {:finished, %{tag: :work, job: %{id: "original-job", result: "original"}}},
                   1_000

    assert :ok =
             Actors.hibernate(runtime, "receiver", fn checkpoint ->
               send(observer, {:saved, checkpoint})
               :ok
             end)

    assert_receive {:saved, %{version: 1, data: %{applied_jobs: 1}, calendar: []}}, 1_000
    assert_receive {:job_stop, :succeeded}
    refute_received {:job_stop, _}
  end

  test "an expired queued hibernation never starts the writer", %{runtime: runtime} do
    {:ok, actor} = Actors.start(runtime, "one", Counter, self())
    observer = self()
    :sys.suspend(actor)

    try do
      assert {:error, :delivery_unconfirmed} =
               hibernate_within(
                 runtime,
                 "one",
                 fn _ ->
                   send(observer, :unexpected_save)
                   :ok
                 end,
                 30
               )
    after
      :sys.resume(actor)
    end

    assert {:ok, %{count: 1}} = Actors.call(runtime, "one", :increment, nil)
    refute_received :unexpected_save
  end

  test "closing stays visible after retirement until the terminating actor exits", %{
    runtime: runtime
  } do
    id = "closing"
    {:ok, actor} = Actors.start(runtime, id, Counter, self())
    down = Process.monitor(actor)
    owner = ownership_pid(runtime)
    observer = self()

    saving =
      Task.async(fn ->
        Actors.hibernate(runtime, id, fn _ ->
          send(observer, :saving)
          receive do: (:finish_save -> :ok)
        end)
      end)

    assert_receive :saving
    assert {:error, :hibernating} = Actors.get_or_start(runtime, id, Counter, observer)
    :sys.suspend(owner)

    try do
      send(actor, :finish_save)

      await_until(fn ->
        {:messages, ms} = Process.info(owner, :messages)
        Enum.any?(ms, &match?({:"$gen_call", _, {:retire, _, ^actor}}, &1))
      end)

      # Hold the real terminate/2 in its call to retire, even after the authority replies.
      :erlang.suspend_process(actor)

      try do
        :sys.resume(owner)
        assert {:error, :hibernating} = Actors.get_or_start(runtime, id, Counter, observer)
        assert {:error, :hibernating} = Actors.dispatch(runtime, id, :increment, nil)
      after
        :erlang.resume_process(actor)
      end
    after
      :sys.resume(owner)
    end

    assert :ok = Task.await(saving)
    assert_receive {:DOWN, ^down, :process, ^actor, :normal}
    assert {:ok, fresh} = Actors.get_or_start(runtime, id, Counter, observer)
    assert fresh != actor
  end

  test "unexpected messages including a late watcher handshake leave the actor available", %{
    runtime: runtime
  } do
    {:ok, actor} = Actors.start(runtime, "one", Counter, self())
    send(actor, {:watcher_ready, make_ref()})
    send(actor, :unexpected)
    assert {:ok, %{data: %{count: 0}}} = Actors.snapshot(runtime, "one")
  end

  test "invalid job options reject the directive before reserving or starting work", %{
    runtime: runtime
  } do
    {:ok, _} = Actors.start(runtime, "one", Counter, self())
    directive = {:job, :bad, "work", fn -> :ok end, [id: "invalid id"]}
    assert :ok = Actors.dispatch(runtime, "one", :directive, directive)
    assert_receive {:rejected, %{target: {:job, :bad}, reason: :invalid_job}}
    assert :ok = Actors.hibernate(runtime, "one", fn _ -> :ok end)
  end

  test "delivers cancelled, failed, and timed-out terminal job states and releases reservations",
       %{} do
    runtime = new_runtime(jobs_opts: [max_running: 1, max_finished: 4], max_pending: 1)
    {:ok, _actor} = Actors.start(runtime, "one", Counter, self())

    # 1) Cancelled job
    assert :ok = Actors.dispatch(runtime, "one", :work, {:cancel_tag, id: "cancel-me"})
    assert_receive {:working, :cancel_tag, _worker}, 1_000
    assert {:ok, %{status: :cancelled}} = Jobs.cancel(runtime.jobs, "cancel-me")

    assert_receive {:failed, %{tag: :cancel_tag, job: %{id: "cancel-me", status: :cancelled}}},
                   1_000

    # 2) Failed job (returning error) + chaining on failure with single slot
    assert :ok =
             Actors.dispatch(
               runtime,
               "one",
               :work,
               {:chain_from_failure, id: "fail-me", fun: fn -> {:error, "boom"} end}
             )

    assert_receive {:failed, %{tag: :chain_from_failure, job: %{id: "fail-me", status: :failed}}},
                   1_000

    assert_receive {:finished, %{tag: :recovered, job: %{result: "recovered"}}}, 1_000

    # 3) Timeout job
    assert :ok =
             Actors.dispatch(
               runtime,
               "one",
               :work,
               {:timeout_tag,
                id: "timeout-me",
                timeout: 20,
                fun: fn ->
                  receive do: (:never -> {:ok, "never"})
                end}
             )

    assert_receive {:failed, %{tag: :timeout_tag, job: %{id: "timeout-me", status: :timeout}}},
                   1_000

    # All reservations cleanly released: hibernation succeeds.
    assert :ok = Actors.hibernate(runtime, "one", fn %{version: 1} -> :ok end)
  end

  @tag :capture_log
  test "Jobs store crash and restart never delivers a foreign job and reports unconfirmed outcome",
       %{} do
    runtime = new_runtime(skip_jobs: true, max_pending: 1)

    old_jobs =
      start_supervised!(
        Supervisor.child_spec({Jobs, name: runtime.jobs, max_running: 1},
          id: runtime.jobs,
          restart: :permanent
        )
      )

    {:ok, actor} = Actors.start(runtime, "one", Counter, self())
    assert :ok = Actors.dispatch(runtime, "one", :work, {:lost_tag, id: "same-id"})
    assert_receive {:working, :lost_tag, _worker}, 1_000

    :sys.suspend(actor)

    hibernation =
      try do
        Process.exit(old_jobs, :kill)
        await_request(actor, :actor_job_lost)
        task = Task.async(fn -> Actors.hibernate(runtime, "one", fn %{version: 1} -> :ok end) end)
        await_request(actor, :hibernate)
        task
      after
        :sys.resume(actor)
      end

    await_until(fn ->
      pid = GenServer.whereis(runtime.jobs)
      is_pid(pid) and pid != old_jobs
    end)

    # Start an unrelated job with the same ID on the restarted store.
    {:ok, _} = Jobs.start(runtime.jobs, "foreign", fn -> {:ok, "foreign"} end, id: "same-id")
    assert {:ok, %{result: "foreign"}} = Jobs.wait(runtime.jobs, "same-id", 1_000)

    assert_receive {:rejected,
                    %{target: {:job, :lost_tag}, reason: {:result_unconfirmed, "same-id"}}},
                   1_000

    refute_receive {:finished, _}, 100
    refute_receive {:failed, _}, 50

    # Even a save already queued behind the lost job observes its failure handler.
    assert :ok = Task.await(hibernation)
  end

  test "uncertain admission keeps reservation to block replay and hibernation, then delivers late result",
       %{} do
    runtime = new_runtime(jobs_opts: [max_running: 2], max_pending: 2, timeout: 100)
    {:ok, _actor} = Actors.start(runtime, "one", Counter, self())
    jobs_pid = GenServer.whereis(runtime.jobs)

    :sys.suspend(jobs_pid)

    try do
      # The caller expires first; Jobs admission then reaches its separate deadline.
      assert {:error, :delivery_unconfirmed} =
               call_within(
                 runtime,
                 "one",
                 :work,
                 {:uncertain_tag, id: "uncertain-1", fun: fn -> {:ok, "late-ok"} end},
                 40
               )

      assert_receive {:rejected,
                      %{
                        target: {:job, :uncertain_tag},
                        reason: {:delivery_unconfirmed, "uncertain-1"}
                      }},
                     1_000

      # Replay with same job ID is blocked by Ownership reservation, and hibernation is rejected.
      assert {:ok, _} =
               call_within(
                 runtime,
                 "one",
                 :work,
                 {:replay_tag, id: "uncertain-1", fun: fn -> {:ok, "replay"} end},
                 1_000
               )

      assert_receive {:rejected, %{target: {:job, :replay_tag}, reason: :job_id_in_use}}, 1_000

      assert {:error, :jobs_pending} =
               hibernate_within(runtime, "one", fn _ -> :ok end, 1_000)
    after
      :sys.resume(jobs_pid)
    end

    # When Jobs resumes, the originally queued admission runs and delivers its real result.
    assert_receive {:finished,
                    %{tag: :uncertain_tag, job: %{id: "uncertain-1", result: "late-ok"}}},
                   1_000

    assert :ok = hibernate_within(runtime, "one", fn %{version: 1} -> :ok end, 1_000)
  end

  test "uncertain admission that Jobs later rejects releases reservation cleanly", %{} do
    runtime = new_runtime(jobs_opts: [max_running: 1], max_pending: 2, timeout: 100)
    {:ok, _actor} = Actors.start(runtime, "one", Counter, self())
    observer = self()

    {:ok, blocker} =
      Jobs.start(runtime.jobs, "blocker", fn ->
        send(observer, {:blocker, self()})

        receive do
          :done -> {:ok, "blocked"}
        end
      end)

    assert_receive {:blocker, blocker_pid}, 1_000
    jobs_pid = GenServer.whereis(runtime.jobs)
    :sys.suspend(jobs_pid)

    try do
      assert {:error, :delivery_unconfirmed} =
               call_within(
                 runtime,
                 "one",
                 :work,
                 {:late_reject, id: "late-busy", fun: fn -> {:ok, "never"} end},
                 40
               )

      assert_receive {:rejected,
                      %{
                        target: {:job, :late_reject},
                        reason: {:delivery_unconfirmed, "late-busy"}
                      }},
                     1_000
    after
      :sys.resume(jobs_pid)
    end

    # Jobs rejects the late start_watched with :busy and notifies the watcher to release reservation.
    await_until(fn ->
      :sys.get_state(ownership_pid(runtime)).job_watchers == %{}
    end)

    assert :ok = hibernate_within(runtime, "one", fn %{version: 1} -> :ok end, 1_000)
    send(blocker_pid, :done)
    assert {:ok, %{result: "blocked"}} = Jobs.wait(runtime.jobs, blocker.id, 1_000)
  end

  test "normal Jobs 3.1 notify and cancel contracts coexist with Actors on the same Jobs store",
       %{} do
    runtime = new_runtime(jobs_opts: [max_running: 2, max_finished: 2], max_pending: 1)
    observer = self()
    {:ok, _} = Actors.start(runtime, "one", Counter, observer)

    # Normal Jobs.start with :notify callback
    {:ok, notified_job} =
      Jobs.start(
        runtime.jobs,
        "regular",
        fn -> {:ok, "regular-ok"} end,
        notify: fn job -> send(observer, {:regular_notify, job.id, job.status, job.result}) end
      )

    # Actor job on the same Jobs store
    assert :ok = Actors.dispatch(runtime, "one", :work, {:actor_tag, id: "actor-coexist"})
    assert_receive {:working, :actor_tag, worker}, 1_000
    send(worker, :complete)

    assert_receive {:regular_notify, id, :succeeded, "regular-ok"}, 1_000
    assert id == notified_job.id

    assert_receive {:finished, %{tag: :actor_tag, job: %{id: "actor-coexist", result: "done"}}},
                   1_000

    # Normal Jobs.cancel still skips user :notify callback
    {:ok, cancelled_job} =
      Jobs.start(
        runtime.jobs,
        "regular-cancel",
        fn ->
          send(observer, {:cancel_ready, self()})
          receive do: (:never -> {:ok, "never"})
        end,
        notify: fn job -> send(observer, {:unexpected_notify, job.id}) end
      )

    assert_receive {:cancel_ready, _}, 1_000
    assert {:ok, %{status: :cancelled}} = Jobs.cancel(runtime.jobs, cancelled_job.id)
    refute_receive {:unexpected_notify, _}, 100
  end

  test "cleanup releases gate processes and internal Ownership/Jobs state after stop and crash",
       %{} do
    runtime = new_runtime(jobs_opts: [max_running: 2], max_pending: 2)
    authority = ownership_pid(runtime)

    {:ok, actor1} = Actors.start(runtime, "a1", Counter, self())
    gate1 = gate_pid(runtime, "a1")
    mon1 = Process.monitor(gate1)
    assert :ok = Actors.stop(runtime, "a1")
    assert_receive {:DOWN, ^mon1, :process, ^gate1, :normal}, 1_000
    refute Process.alive?(actor1)

    {:ok, actor2} = Actors.start(runtime, "a2", Counter, self())
    gate2 = gate_pid(runtime, "a2")
    mon2 = Process.monitor(gate2)
    Process.exit(actor2, :kill)
    assert_receive {:DOWN, ^mon2, :process, ^gate2, _}, 1_000

    await_until(fn ->
      state = :sys.get_state(authority)

      state.actors == %{} and state.owners == %{} and state.incarnations == %{} and
        state.job_watchers == %{} and state.flights == %{} and state.refs == %{} and
        :ets.info(state.closing_table, :size) == 0
    end)

    assert :sys.get_state(runtime.jobs).exec_watchers == %{}
  end

  test "an unexpected watcher crash releases its Ownership reservation and Jobs exec_watcher entry",
       %{} do
    runtime = new_runtime(jobs_opts: [max_running: 1], max_pending: 1)
    authority = ownership_pid(runtime)
    {:ok, _actor} = Actors.start(runtime, "one", Counter, self())

    assert :ok = Actors.dispatch(runtime, "one", :work, {:watched, id: "kill-watcher"})
    assert_receive {:working, :watched, worker}, 1_000

    [watcher] =
      :sys.get_state(authority).incarnations[{nil, "one"}].jobs
      |> Map.values()
      |> Enum.map(& &1.watcher)

    mon = Process.monitor(watcher)
    Process.exit(watcher, :kill)
    assert_receive {:DOWN, ^mon, :process, ^watcher, :killed}, 1_000

    await_until(fn ->
      auth = :sys.get_state(authority)
      jobs_state = :sys.get_state(runtime.jobs)
      auth.job_watchers == %{} and jobs_state.exec_watchers == %{}
    end)

    assert :ok = Actors.hibernate(runtime, "one", fn %{version: 1} -> :ok end)
    refute Process.alive?(worker)
    assert {:ok, %{status: :cancelled}} = Jobs.wait(runtime.jobs, "kill-watcher", 1_000)
  end

  test "a rejected relay reports the target hibernating", %{runtime: runtime} do
    {:ok, target} = Actors.start(runtime, "target", Counter, self())
    {:ok, _} = Actors.start(runtime, "origin", Counter, self())
    observer = self()

    hibernating =
      Task.async(fn ->
        Actors.hibernate(runtime, "target", fn _ ->
          send(observer, :saving)

          receive do
            :saved -> :ok
          end
        end)
      end)

    assert_receive :saving, 1_000
    assert :ok = Actors.dispatch(runtime, "origin", :relay, "target")
    assert_receive {:rejected, %{target: {:send, "target"}, reason: :hibernating}}, 1_000
    send(target, :saved)
    assert :ok = Task.await(hibernating)
  end

  test "a job result can launch the next job with one running slot", %{runtime: runtime} do
    {:ok, _} = Actors.start(runtime, "one", Counter, self())
    assert :ok = Actors.dispatch(runtime, "one", :work, :first)
    assert_receive {:working, worker}, 1_000
    send(worker, :complete)

    assert_receive {:finished, %{tag: :first}}, 1_000
    assert_receive {:finished, %{tag: :second, job: %{result: "next"}}}, 1_000
  end
end
