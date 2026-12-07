defmodule ExAgent.ActorsLifecycleTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Coordination.Actors, Jobs}

  defmodule Counter do
    @behaviour ExAgent.Coordination.Actor

    @impl true
    def init(observer) do
      send(observer, {:init, self()})
      %{observer: observer, count: 0}
    end

    @impl true
    def handle_signal(:started, _, state) do
      send(state.observer, {:started, self()})
      {state, []}
    end

    def handle_signal(:crash, _, state) do
      send(state.observer, {:crashing, self()})
      exit(:crash)
    end

    def handle_signal(:increment, _, state), do: {%{state | count: state.count + 1}, []}
    def handle_signal(:directive, directive, state), do: {state, [directive]}
    def handle_signal(:job_finished, _, state), do: {%{state | count: state.count + 1}, []}
    def handle_signal(_, _, state), do: {state, []}
  end

  setup do
    observer = self()
    table = :ets.new(:checkpoints, [:public])

    runtime = %Actors{
      registry: __MODULE__.Registry,
      supervisor: __MODULE__.Supervisor,
      jobs: __MODULE__.Jobs,
      next_fire: fn _, _ -> {:ok, 60_000} end,
      checkpoint_store: %{
        load: fn key ->
          send(observer, {:load, key})

          case :ets.lookup(table, :before_load) do
            [{_, hook}] -> hook.()
            [] -> :ok
          end

          case :ets.lookup(table, key) do
            [{_, checkpoint}] -> {:ok, checkpoint}
            [] -> :not_found
          end
        end,
        save: fn key, checkpoint ->
          send(observer, {:save, key, self(), checkpoint})

          result =
            case :ets.lookup(table, :before_save) do
              [{_, hook}] -> hook.()
              [] -> :ok
            end

          if result == :ok, do: :ets.insert(table, {key, checkpoint})
          result
        end
      }
    }

    start_supervised!({Jobs, name: runtime.jobs})
    %{runtime: runtime, table: table}
  end

  defp start_runtime(runtime), do: start_supervised!({Actors, runtime})
  defp get(runtime, key, opts), do: Actors.get_or_start(runtime, key, Counter, self(), opts)
  defp until(fun, retries \\ 500)
  defp until(_, 0), do: flunk("condition was never reached")

  defp until(fun, retries) do
    case fun.() do
      value when value in [false, nil] ->
        Process.sleep(2)
        until(fun, retries - 1)

      value ->
        value
    end
  end

  defp replacement(runtime, key, old) do
    until(fn ->
      pid = Actors.whereis(runtime, key)
      if is_pid(pid) and pid != old and match?({:ok, _}, Actors.snapshot(runtime, key)), do: pid
    end)
  end

  defp client, do: spawn(fn -> receive do: (:stop -> :ok) end)

  test "N restarts restore the checkpoint, crash N+1 cools down only that key", %{runtime: rt} do
    start_runtime(rt)
    opts = [restart: :transient, max_restarts: 2, max_seconds: 1]
    {:ok, seed} = get(rt, :a, [])
    {:ok, %{count: 1}} = Actors.call(rt, :a, :increment, nil)
    mon = Process.monitor(seed)
    :ok = Actors.hibernate(rt, :a)
    assert_receive {:DOWN, ^mon, _, _, :normal}
    {:ok, first} = get(rt, :a, opts)
    {:ok, other} = get(rt, :b, opts)
    assert {:ok, %{count: 2}} = Actors.call(rt, :a, :increment, nil)
    assert {:error, :delivery_unconfirmed} = Actors.call(rt, :a, :crash, nil)
    assert_receive {:crashing, ^first}
    second = replacement(rt, :a, first)
    assert {:ok, %{data: %{count: 1}}} = Actors.snapshot(rt, :a)
    Process.exit(second, :kill)
    third = replacement(rt, :a, second)
    assert {:ok, %{data: %{count: 1}}} = Actors.snapshot(rt, :a)
    Process.exit(third, :kill)
    until(fn -> Actors.whereis(rt, :a) == nil end)
    assert until(fn -> get(rt, :a, opts) == {:error, :restart_limit} end)
    assert Actors.whereis(rt, :b) == other
    assert {:ok, %{count: 1}} = Actors.call(rt, :b, :increment, nil)
    assert_receive {:load, {nil, :a}}
    assert_receive {:load, {nil, :a}}
    assert_receive {:load, {nil, :a}}
    assert_receive {:load, {nil, :a}}
    refute_received {:load, {nil, :a}}
    refute_received {:crashing, _}
    authority = GenServer.whereis({:via, Registry, {rt.registry, :ownership}})
    until(fn -> :sys.get_state(authority).restart_limits == %{} end, 1500)
    assert {:ok, _} = get(rt, :a, opts)
  end

  test "recovery from input skips started and explicit stop cancels a recovery load", %{
    runtime: rt,
    table: table
  } do
    start_runtime(rt)
    opts = [restart: :transient]
    {:ok, first} = get(rt, :a, opts)
    assert_receive {:started, ^first}
    Process.exit(first, :kill)
    second = replacement(rt, :a, first)
    assert_receive {:init, ^second}
    refute_received {:started, ^second}
    owner = self()

    :ets.insert(
      table,
      {:before_load,
       fn ->
         send(owner, {:loading, self()})
         receive do: (:release -> :ok)
       end}
    )

    Process.exit(second, :kill)
    assert_receive {:loading, loader}, 1000
    assert :ok = Actors.stop(rt, :a)
    refute Process.alive?(loader)
    assert Actors.whereis(rt, :a) == nil
    :ets.delete(table, :before_load)
    assert {:ok, _} = get(rt, :a, [])
  end

  test "failed idle save retains PID and latest state until a confirmed retry", %{
    runtime: rt,
    table: table
  } do
    start_runtime(rt)
    :ets.insert(table, {:before_save, fn -> {:error, :jobs_pending} end})
    opts = [idle_timeout: 15, restart: :transient]
    {:ok, actor, handle} = get(rt, :a, [attach: self()] ++ opts)
    {:ok, %{count: 1}} = Actors.call(rt, :a, :increment, nil)
    :ok = Actors.detach(rt, handle)
    mon = Process.monitor(actor)
    assert_receive {:save, {nil, :a}, ^actor, %{data: %{count: 1}}}, 1000
    assert {:ok, %{data: %{count: 1}}} = Actors.snapshot(rt, :a)
    refute_receive {:DOWN, ^mon, _, _, _}, 25
    assert actor == Actors.whereis(rt, :a)
    :ets.delete(table, :before_save)
    assert_receive {:save, {nil, :a}, ^actor, %{data: %{count: 1}}}, 1000
    assert_receive {:DOWN, ^mon, _, _, :normal}, 1000
    assert {:ok, new, _} = get(rt, :a, [attach: self()] ++ opts)
    assert new != actor
    assert {:ok, %{data: %{count: 1}}} = Actors.snapshot(rt, :a)
  end

  test "atomic cold attach, duplicate clients, DOWN cleanup and stale timers", %{runtime: rt} do
    start_runtime(rt)
    opts = [idle_timeout: 1]
    {:ok, actor, mine} = get(rt, :a, [attach: self()] ++ opts)
    assert {:ok, ^actor, ^mine} = get(rt, :a, [attach: self()] ++ opts)
    baseline = Process.info(actor, :monitors)

    for _ <- 1..10 do
      other = client()
      assert {:ok, handle} = Actors.attach(rt, :a, other)
      assert {:ok, ^handle} = Actors.attach(rt, :a, other)
      assert {:monitors, monitors} = Process.info(actor, :monitors)
      assert Enum.count(monitors, &(&1 == {:process, other})) == 1
      send(other, :stop)
      until(fn -> map_size(:sys.get_state(actor).clients) == 1 end)
      assert Process.info(actor, :monitors) == baseline
      assert :sys.get_state(actor).idle_timer == nil
      assert :ok = Actors.detach(rt, handle)
    end

    assert {:error, :actor_is_attached} = Actors.hibernate(rt, :a)
    :ok = Actors.detach(rt, mine)
    mon = Process.monitor(actor)
    assert_receive {:DOWN, ^mon, _, _, _}, 1000
    {:ok, new, new_handle} = get(rt, :a, [attach: self()] ++ opts)
    :ok = Actors.detach(rt, mine)
    assert :sys.get_state(new).clients != %{}
    :ok = Actors.detach(rt, new_handle)
  end

  test "business signals renew the deadline, inspection and obsolete timer refs do not", %{
    runtime: rt
  } do
    start_runtime(rt)
    opts = [idle_timeout: 200]
    {:ok, actor} = get(rt, :a, opts)
    old_timer = :sys.get_state(actor).idle_timer
    {:ok, _} = Actors.call(rt, :a, :increment, nil)
    timer = :sys.get_state(actor).idle_timer
    assert timer != old_timer
    send(actor, {:timeout, old_timer, :actor_idle})
    assert {:ok, _} = Actors.snapshot(rt, :a)
    assert :sys.get_state(actor).idle_timer == timer
    :ok = Actors.stop(rt, :a)
    {:ok, new} = get(rt, :a, opts)
    send(new, {:timeout, timer, :actor_idle})
    assert {:ok, _} = Actors.snapshot(rt, :a)
    refute_received {:save, _, _, _}
  end

  test "a pending job holds off queued idle until its result has run exactly once", %{runtime: rt} do
    start_runtime(rt)
    observer = self()
    {:ok, actor, handle} = get(rt, :a, idle_timeout: 15, attach: self())

    job = fn ->
      send(observer, {:working, self()})
      receive do: (:complete -> :ok)
    end

    {:ok, _} = Actors.call(rt, :a, :directive, {:job, :work, "job", job, []})
    assert_receive {:working, worker}
    :ok = Actors.detach(rt, handle)
    mon = Process.monitor(actor)
    :sys.suspend(actor)

    try do
      until(fn ->
        Enum.any?(
          elem(Process.info(actor, :messages), 1),
          &match?({:timeout, _, :actor_idle}, &1)
        )
      end)

      send(worker, :complete)

      until(fn ->
        Enum.any?(
          elem(Process.info(actor, :messages), 1),
          &match?({:"$gen_call", _, {:actor_job, _, _, _, _}}, &1)
        )
      end)
    after
      :sys.resume(actor)
    end

    assert_receive {:save, {nil, :a}, ^actor, %{data: %{count: 1}}}, 1000
    assert_receive {:DOWN, ^mon, _, _, :normal}, 1000
    refute_received {:save, {nil, :a}, _, _}
  end

  test "owned resources and volatile timers hold idle, a lone cron is checkpointed", %{
    runtime: rt
  } do
    start_runtime(rt)
    {:ok, actor, handle} = get(rt, :a, idle_timeout: 10, attach: self())

    {:ok, _} =
      Actors.call(rt, :a, :directive, {:spawn, :child, :b, Counter, self(), :stop, :temporary})

    :ok = Actors.detach(rt, handle)
    assert :sys.get_state(actor).idle_timer == nil
    {:ok, _} = Actors.call(rt, :a, :directive, {:schedule, :one, 60_000, {:increment, nil}})
    {:ok, _} = Actors.call(rt, :a, :directive, {:stop_child, :child})
    assert :sys.get_state(actor).idle_timer == nil
    cron = {:cron, :calendar, "*", "UTC", {:increment, nil}}
    {:ok, _} = Actors.call(rt, :a, :directive, cron)
    {:ok, _} = Actors.call(rt, :a, :directive, {:cancel_timer, :one})
    assert_receive {:save, {nil, :a}, ^actor, %{calendar: [^cron]}}, 1000
  end

  test "live and starting lifecycle conflicts precede any second load", %{
    runtime: rt,
    table: table
  } do
    start_runtime(rt)
    observer = self()

    :ets.insert(
      table,
      {:before_load,
       fn ->
         send(observer, {:loading, self()})
         receive do: (:go -> :ok)
       end}
    )

    task =
      Task.async(fn -> Actors.get_or_start(rt, :a, Counter, observer, restart: :transient) end)

    assert_receive {:loading, loader}
    assert {:error, {:conflict, :lifecycle}} = get(rt, :a, idle_timeout: 1)
    send(loader, :go)
    assert {:ok, _} = Task.await(task)
    assert {:error, {:conflict, :lifecycle}} = get(rt, :a, restart: :transient, max_restarts: 0)
    assert {:error, {:conflict, :lifecycle}} = Actors.get_or_start(rt, :a, Counter, self())

    for bad <- [
          [attach: nil],
          [idle_timeout: 0],
          [restart: :permanent],
          [max_seconds: 0],
          [max_restarts: -1],
          [extra: 1],
          [attach: self(), attach: self()],
          %{}
        ] do
      assert_raise ArgumentError, fn -> get(rt, :b, bad) end
    end

    refute_received {:load, {nil, :b}}

    :ets.delete(table, :before_load)
    long = Integer.pow(10, 25)
    opts = [idle_timeout: long, restart: :transient, max_restarts: 0, max_seconds: long]
    {:ok, actor} = get(rt, :long_window, opts)
    assert {:ok, _} = Actors.snapshot(rt, :long_window)
    Process.exit(actor, :kill)
    until(fn -> get(rt, :long_window, opts) == {:error, :restart_limit} end)
    assert {:ok, _} = Actors.snapshot(rt, :a)
    assert :ok = Actors.stop(rt, :long_window)
  end

  test "idle closure fences activation and ingress through the terminating PID's DOWN", %{
    runtime: rt,
    table: table
  } do
    start_runtime(rt)
    owner = GenServer.whereis({:via, Registry, {rt.registry, :ownership}})
    :ets.insert(table, {:before_save, fn -> receive do: (:write -> :ok) end})
    opts = [idle_timeout: 15, restart: :transient]
    {:ok, actor, handle} = get(rt, :a, [attach: self()] ++ opts)
    ref = Process.monitor(actor)
    :ok = Actors.detach(rt, handle)
    assert_receive {:save, {nil, :a}, ^actor, _}, 1000
    assert {:error, :hibernating} = get(rt, :a, [attach: self()] ++ opts)
    assert {:error, :hibernating} = Actors.attach(rt, :a, self())
    assert {:error, :hibernating} = Actors.call(rt, :a, :increment, nil)

    :sys.suspend(owner)

    try do
      send(actor, :write)

      until(fn ->
        Enum.any?(
          elem(Process.info(owner, :messages), 1),
          &match?({:"$gen_call", _, {:retire, _, ^actor}}, &1)
        )
      end)

      :erlang.suspend_process(actor)
    after
      :sys.resume(owner)
    end

    try do
      assert {:error, :hibernating} = get(rt, :a, opts)
      assert {:error, :hibernating} = Actors.dispatch(rt, :a, :increment, nil)
    after
      :erlang.resume_process(actor)
    end

    assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
    :ets.delete(table, :before_save)
    assert {:ok, pid, _} = get(rt, :a, [attach: self()] ++ opts)
    assert pid != actor
  end

  test "cold waiters share one load and attach before the first idle deadline", %{
    runtime: rt,
    table: table
  } do
    start_runtime(rt)
    observer = self()

    :ets.insert(
      table,
      {:before_load,
       fn ->
         send(observer, {:loading, self()})
         receive do: (:go -> :ok)
       end}
    )

    clients = for _ <- 1..8, do: client()

    tasks =
      for client <- clients do
        Task.async(fn ->
          Actors.get_or_start(rt, :a, Counter, observer, idle_timeout: 1, attach: client)
        end)
      end

    assert_receive {:loading, loader}, 1000
    authority = GenServer.whereis({:via, Registry, {rt.registry, :ownership}})
    until(fn -> length(:sys.get_state(authority).flights[{nil, :a}].waiters) == 8 end)
    send(loader, :go)
    results = Task.await_many(tasks)
    [{:ok, actor, _} | _] = results
    assert Enum.all?(results, &match?({:ok, ^actor, _}, &1))
    assert map_size(:sys.get_state(actor).clients) == 8
    assert_receive {:load, _}
    refute_received {:load, _}
    Enum.each(clients, &send(&1, :stop))
    assert_receive {:save, _, ^actor, _}, 1000
  end

  test "an unfinished execution precludes a shutdown checkpoint", %{runtime: rt} do
    start_runtime(rt)
    {:ok, actor} = get(rt, :a, restart: :transient)
    job = fn -> receive do: (:never -> :ok) end
    {:ok, _} = Actors.call(rt, :a, :directive, {:job, :work, "job", job, []})
    assert :ok = stop_supervised(rt.supervisor)
    refute_received {:save, _, ^actor, _}
  end

  test "shutdown checkpoints attached managed roots and bounds a blocked writer", %{
    runtime: rt,
    table: table
  } do
    rt = %{rt | timeout: 180}
    start_runtime(rt)
    {:ok, pid, _} = get(rt, :a, attach: self(), idle_timeout: 10_000)
    {:ok, _} = Actors.call(rt, :a, :increment, nil)
    {:ok, temporary} = get(rt, :b, [])
    :ok = stop_supervised(rt.supervisor)
    assert_receive {:save, {nil, :a}, ^pid, %{data: %{count: 1}}}
    refute_received {:save, {nil, :b}, ^temporary, _}
    start_runtime(rt)
    {:ok, pid} = get(rt, :a, restart: :transient)
    assert {:ok, %{data: %{count: 1}}} = Actors.snapshot(rt, :a)
    :ets.insert(table, {:before_save, fn -> receive do: (:never -> :ok) end})
    mon = Process.monitor(pid)
    started = System.monotonic_time(:millisecond)
    :ok = stop_supervised(rt.supervisor)
    assert System.monotonic_time(:millisecond) - started < 1000
    assert_receive {:save, {nil, :a}, ^pid, _}, 1000
    assert_receive {:DOWN, ^mon, _, _, :killed}, 1000
  end
end
