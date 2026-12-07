defmodule ExAgent.JobsQueueTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Jobs, RunContext, Tool}
  alias ExAgent.Coordination.Actors

  defmodule Owner do
    @behaviour ExAgent.Coordination.Actor
    def init(pid), do: pid
    def handle_signal(:work, directives, pid), do: {pid, directives}
    def handle_signal(_, _, pid), do: {pid, []}
  end

  defp jobs(opts), do: start_supervised!({Jobs, opts}, id: make_ref())

  defp block(owner, index) do
    fn ->
      send(owner, {:entered, index, self()})
      receive do: (:release -> "done")
    end
  end

  def forward(event, measurements, metadata, {store, reader}) do
    if self() == store, do: send(reader, {List.last(event), measurements, metadata})
  end

  defp observe(store) do
    events = for e <- [:enqueue, :dequeue, :queue_depth], do: [:exagent, :job, e]
    id = make_ref()
    :ok = :telemetry.attach_many(id, events, &__MODULE__.forward/4, {store, self()})
    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "64 admissions start FIFO with eight execution slots and 56 waiting slots" do
    store = jobs(max_running: 8, max_queued: 56)
    observe(store)
    owner = self()

    for i <- 1..64 do
      status = if i <= 8, do: :running, else: :queued
      assert {:ok, %{status: ^status}} = Jobs.start(store, "burst", block(owner, i), id: "j#{i}")
    end

    assert {:error, :busy} = Jobs.start(store, "overflow", block(owner, 65))
    assert {:ok, queued} = Jobs.list(store, status: :queued)
    assert length(queued) == 56
    assert_received {:queue_depth, %{depth: 56}, _}

    workers =
      for i <- 1..8 do
        assert_receive {:entered, ^i, pid}, 1000
        pid
      end

    # Free just one slot at a time: callback entry is now an independent FIFO oracle.
    remaining =
      Enum.reduce(9..64, workers, fn i, [free | rest] ->
        send(free, :release)
        assert_receive {:entered, next, pid}, 1000
        assert next == i
        assert {:ok, active} = Jobs.list(store, status: :running)
        assert length(active) == 8
        rest ++ [pid]
      end)

    Enum.each(remaining, &send(&1, :release))
    for i <- 1..64, do: assert({:ok, %{status: :succeeded}} = Jobs.wait(store, "j#{i}", 1000))
    refute_received {:entered, _, _}

    for i <- 9..64 do
      id = "j#{i}"
      assert_receive {:enqueue, %{depth: depth}, %{job_id: ^id}}
      assert depth == i - 8

      assert_receive {:dequeue, %{duration: duration, depth: depth},
                      %{job_id: ^id, reason: :running}}

      assert duration >= 0 and depth == 64 - i
    end

    assert_received {:queue_depth, %{depth: 0}, _}
  end

  test "zero queue and the default refuse saturated jobs without queue events" do
    for bad <- [-1, nil, 1.5, :infinity] do
      assert_raise ArgumentError, fn -> Jobs.start_link(max_queued: bad) end
    end

    for opts <- [[], [max_queued: 0]] do
      store = jobs([max_running: 1] ++ opts)
      observe(store)
      assert {:ok, %{status: :running}} = Jobs.start(store, "one", block(self(), 1))
      assert {:error, :busy} = Jobs.start(store, "two", block(self(), 2))
      for kind <- [:enqueue, :dequeue, :queue_depth], do: refute_received({^kind, _, _})
    end
  end

  test "a queued cancellation frees capacity and a queued wait observes the eventual result" do
    store = jobs(max_running: 1, max_queued: 1, max_finished: 1)
    {:ok, _} = Jobs.start(store, "first", block(self(), 1))
    assert_receive {:entered, 1, worker}
    {:ok, job} = Jobs.start(store, "second", block(self(), 2), id: "second")
    assert {:retained, :active_job} = Jobs.erase_job(store, job.id)
    assert {:error, :job_id_in_use} = Jobs.start(store, "dup", block(self(), 3), id: job.id)
    assert {:ok, %{status: :queued}} = Jobs.wait(store, job.id, 5)
    assert {:ok, %{status: :cancelled, error: "Cancelled."}} = Jobs.cancel(store, job.id)
    assert {:ok, next} = Jobs.start(store, "third", fn -> "finished" end)
    waiter = Task.async(fn -> Jobs.wait(store, next.id, 2000) end)

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(2)
             :sys.get_state(store).waiters[next.id] != nil
           end)

    send(worker, :release)
    assert {:ok, %{status: :succeeded, result: "finished"}} = Task.await(waiter)
    refute_received {:entered, 2, _}
    assert {:ok, [retained]} = Jobs.list(store)
    assert retained.id == next.id
  end

  test "queued jobs reserve notification slots through expiry and callback exit" do
    store = jobs(max_running: 1, max_queued: 4)
    observe(store)
    reader = self()
    {:ok, _} = Jobs.start(store, "busy", block(reader, 1))
    assert_receive {:entered, 1, worker}

    notify = fn job ->
      send(reader, {:notice, job, self()})
      receive do: (:release -> :ok)
    end

    {:ok, expired} = Jobs.start(store, "expires", block(reader, 2), timeout: 100, notify: notify)
    assert {:error, :busy} = Jobs.start(store, "no notice slot", block(reader, 3), notify: notify)

    assert {:ok, %{status: :timeout, error: "Timed out before execution."}} =
             Jobs.wait(store, expired.id, 2000)

    assert_receive {:notice, %{status: :timeout}, notifier}
    assert_received {:dequeue, _, %{reason: :timeout}}

    assert {:error, :busy} =
             Jobs.start(store, "callback active", block(reader, 4), notify: notify)

    assert {:ok, plain} = Jobs.start(store, "plain", fn -> "ok" end)
    send(worker, :release)
    assert {:ok, %{status: :succeeded}} = Jobs.wait(store, plain.id, 1000)
    send(notifier, :release)
    refute_received {:entered, 2, _}
  end

  test "dispatch checks the admission deadline even with the deadline message behind a completion" do
    store = jobs(max_running: 1, max_queued: 1)
    {:ok, _} = Jobs.start(store, "first", block(self(), 1))
    assert_receive {:entered, 1, worker}
    {:ok, late} = Jobs.start(store, "expires", block(self(), 2), timeout: 100)
    :sys.suspend(store)

    try do
      ref = Process.monitor(worker)
      send(worker, :release)
      assert_receive {:DOWN, ^ref, _, _, :normal}
      Process.sleep(120)
    after
      :sys.resume(store)
    end

    assert {:ok, %{status: :timeout}} = Jobs.wait(store, late.id, 1000)
    refute_received {:entered, 2, _}
  end

  test "background tool reports queued admission and only terminal jobs deliver notices" do
    store = jobs(max_running: 1, max_queued: 1)
    {:ok, _} = Jobs.start(store, "first", block(self(), 1))
    tool = Jobs.background(Tool.new(name: "second", call: fn _, _ -> "ok" end), jobs: store)
    assert %{"job_id" => id, "status" => "queued"} = tool.call.(%RunContext{}, %{})
    assert {:ok, job} = Jobs.status(store, id)
    assert Jobs.notification(job) =~ "queued"
    assert {:error, :job_running} = Jobs.notify_server(self(), job)
  end

  test "orderly retirement removes exact queued actor executions while the host slot stays occupied" do
    store = jobs(max_running: 1, max_queued: 4)
    rt = %Actors{registry: __MODULE__.Registry, supervisor: __MODULE__.Supervisor, jobs: store}
    start_supervised!({Actors, rt})
    {:ok, _} = Jobs.start(store, "host", block(self(), :host))
    assert_receive {:entered, :host, worker}
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    directives = for i <- 1..3, do: {:job, i, "send", block(self(), i), [id: "actor-#{i}"]}
    assert {:ok, _} = Actors.call(rt, :owner, :work, directives)
    assert {:ok, %{status: :queued}} = Jobs.status(store, "actor-1")
    {watcher, _, _} = :sys.get_state(store).exec_watchers["actor-1"]
    :erlang.suspend_process(watcher)

    try do
      assert :ok = Actors.stop(rt, :owner)

      for i <- 1..3 do
        assert {:ok,
                %{status: :cancelled, diagnostic: %{type: "actor_stopped", effect: :not_started}}} =
                 Jobs.wait(store, "actor-#{i}", 1000)
      end
    after
      :erlang.resume_process(watcher)
    end

    assert {:ok, host} = Jobs.start(store, "unrelated", fn -> "ok" end)
    send(worker, :release)
    assert {:ok, %{status: :succeeded}} = Jobs.wait(store, host.id, 1000)
    refute_received {:entered, _, _}
  end

  test "a dispatch after queued actor retirement certifies that the function never ran" do
    store = jobs(max_running: 1, max_queued: 1)
    rt = %Actors{registry: __MODULE__.Registry, supervisor: __MODULE__.Sup, jobs: store}
    start_supervised!({Actors, rt})
    {:ok, _} = Jobs.start(store, "host", block(self(), :host))
    assert_receive {:entered, :host, worker}
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    job = {:job, :j, "send", block(self(), :j), [id: "j-1"]}
    assert {:ok, _} = Actors.call(rt, :owner, :work, [job])
    assert {:ok, %{status: :queued}} = Jobs.status(store, "j-1")
    {watcher, _, _} = :sys.get_state(store).exec_watchers["j-1"]
    watcher_ref = Process.monitor(watcher)
    worker_ref = Process.monitor(worker)
    :sys.suspend(store)

    try do
      # The host slot frees itself. The store has not processed that yet.
      send(worker, :release)
      assert_receive {:DOWN, ^worker_ref, _, _, :normal}
      # The actor retires while "j-1" is still in the FIFO. Ownership sends
      # {:retire_queued_job, ...} to the store and then releases the watcher.
      assert :ok = Actors.stop(rt, :owner)
      assert_receive {:DOWN, ^watcher_ref, _, _, _}, 2_000
    after
      :sys.resume(store)
    end

    assert {:ok, %{status: :cancelled, diagnostic: diagnostic}} = Jobs.wait(store, "j-1", 2_000)
    # The host function never ran: the bind refused before outcome/2.
    refute_received {:entered, :j, _}
    assert diagnostic == %{type: "actor_stopped", effect: :not_started}
  end

  test "the depth gauge distinguishes a named store and a labeled anonymous store" do
    metric =
      Enum.find(ExAgent.Telemetry.metrics(), &(&1.event_name == [:exagent, :job, :queue_depth]))

    assert metric.tags == [:store_label]

    for {opts, label} <- [
          {[name: __MODULE__.Named], to_string(__MODULE__.Named)},
          {[store_label: "background"], "background"}
        ] do
      store = jobs(opts ++ [max_running: 1, max_queued: 2])
      observe(store)
      {:ok, _} = Jobs.start(store, "running", block(self(), 0))
      {:ok, job} = Jobs.start(store, "queued", block(self(), 1))
      assert_received {:queue_depth, %{depth: 1}, %{store: ^store, store_label: ^label}}
      {:ok, _} = Jobs.cancel(store, job.id)
      assert_received {:queue_depth, %{depth: 0}, %{store: ^store, store_label: ^label}}
    end
  end

  test "runtime inspection and OTP status report queue size and capacity" do
    store = jobs(max_running: 1, max_queued: 2)
    {:ok, _} = Jobs.start(store, "running", block(self(), 0))
    {:ok, job} = Jobs.start(store, "queued", block(self(), 1))
    assert {:ok, %{queued: 1, max_queued: 2}} = ExAgent.Runtime.info(store)

    assert %{state: %{queued: 1, max_queued: 2}} =
             Jobs.format_status(%{state: :sys.get_state(store)})

    {:ok, _} = Jobs.cancel(store, job.id)
    assert {:ok, %{queued: 0, max_queued: 2}} = ExAgent.Runtime.info(store)
  end

  test "a retired execution token and its expiry timer cannot remove a reused ID" do
    store = jobs(max_running: 1, max_queued: 2, max_finished: 1)
    rt = %Actors{registry: __MODULE__.Registry, supervisor: __MODULE__.Supervisor, jobs: store}
    start_supervised!({Actors, rt})
    {:ok, _} = Jobs.start(store, "host", block(self(), :hold))
    assert_receive {:entered, :hold, worker}
    {:ok, _} = Actors.start(rt, :owner, Owner, self())

    submit = fn fun ->
      Actors.call(rt, :owner, :work, [{:job, :work, "send", fun, [id: "reused"]}])
    end

    assert {:ok, _} = submit.(block(self(), :old))
    state = :sys.get_state(store)
    {_, _, old_token} = state.exec_watchers["reused"]
    old_timer = state.queued["reused"].timer
    assert :ok = Actors.stop(rt, :owner)
    assert {:ok, %{status: :cancelled}} = Jobs.wait(store, "reused", 2000)
    {:ok, evict} = Jobs.start(store, "evict", block(self(), :evict))
    {:ok, %{status: :cancelled}} = Jobs.cancel(store, evict.id)
    assert {:error, :not_found} = Jobs.status(store, "reused")
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    assert {:ok, _} = submit.(fn -> "fresh" end)
    send(store, {:retire_queued_job, "reused", old_token})
    send(store, {:timeout, old_timer, {:queued_job, "reused"}})
    assert {:ok, %{status: :queued}} = Jobs.status(store, "reused")
    send(worker, :release)
    assert {:ok, %{status: :succeeded, result: "fresh"}} = Jobs.wait(store, "reused", 1000)
    refute_received {:entered, _, _}
  end
end
