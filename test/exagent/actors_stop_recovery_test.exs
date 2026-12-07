defmodule ExAgent.ActorsStopRecoveryTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Coordination.Actors, Jobs}

  defmodule Handler do
    @behaviour ExAgent.Coordination.Actor
    @impl true
    def init(data), do: data

    @impl true
    def handle_signal(:batch, batch, data), do: {data, batch}

    def handle_signal(:directive_failed, error, %{limit: n} = data) do
      errors = data.errors + 1
      send(data.observer, {:failed, errors, error})
      {%{data | errors: errors}, if(errors == n, do: [{:stop, {:max_errors, n}}], else: [])}
    end

    def handle_signal(:recovered, %{from: :checkpoint}, %{arm: true} = data) do
      send(data.observer, {:recovered, self()})

      {data,
       [
         {:start_source, :feed, :feed, __MODULE__, %{data | arm: false, name: :feed}},
         {:spawn, :child, :child, __MODULE__, %{data | arm: false, name: :child}, :stop,
          :temporary},
         {:repeat, :pulse, 15, {:pulse, nil}},
         {:schedule, :once, 10, {:once, nil}},
         cron()
       ]}
    end

    def handle_signal(:quiesce, _, data) do
      {data,
       [
         {:stop_source, :feed},
         {:stop_child, :child},
         {:cancel_timer, :pulse},
         {:cancel_timer, :once}
       ]}
    end

    def handle_signal(type, payload, data) when type in [:pulse, :once, :received] do
      send(data.observer, {type, self(), payload})
      {data, []}
    end

    def handle_signal(:hook, hook, data), do: {Map.put(data, :hook, hook), []}
    def handle_signal(_, _, data), do: {data, []}

    def cron, do: {:cron, :daily, "*", "UTC", {:received, :cron}}

    @impl true
    def terminate(reason, data) do
      send(data.observer, {:terminate, data.name, reason, data, self()})

      case data[:hook] do
        :hold -> receive do: (:release -> :ok)
        :hang -> receive do: (:never -> :ok)
        :raise -> raise "private exception"
        _ -> :ok
      end
    end
  end

  defp runtime(opts \\ []) do
    observer = self()
    table = :ets.new(:checkpoints, [:public])

    store = %{
      load: fn key ->
        case :ets.lookup(table, key) do
          [{_, checkpoint}] -> {:ok, checkpoint}
          [] -> :not_found
        end
      end,
      save: fn key, checkpoint ->
        :ets.insert(table, {key, checkpoint})
        send(observer, {:saved, key, checkpoint})
        :ok
      end
    }

    rt =
      struct!(
        %Actors{
          registry: __MODULE__.Registry,
          supervisor: __MODULE__.Supervisor,
          jobs: __MODULE__.Jobs,
          checkpoint_store: store,
          next_fire: fn _, _ -> {:ok, 60_000} end
        },
        opts
      )

    start_supervised!({Jobs, name: rt.jobs})
    start_supervised!({Actors, rt})
    rt
  end

  defp data(name), do: %{name: name, observer: self()}

  defp observe(events) do
    id = make_ref()

    :ok =
      :telemetry.attach_many(
        id,
        Enum.map(events, &[:exagent, :actor, &1]),
        &__MODULE__.record/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  def record([:exagent, :actor, event], _, meta, observer),
    do: send(observer, {:event, event, meta})

  test "send before stop survives the sender, retires a pending job and redacts its reason" do
    observe([:stop, :job_stop])
    rt = runtime()
    observer = self()
    {:ok, actor} = Actors.get_or_start(rt, :a, Handler, data(:a), restart: :transient)
    {:ok, target} = Actors.start(rt, :target, Handler, data(:target))

    job = fn ->
      send(observer, {:working, self()})
      receive do: (:finish -> :ok)
    end

    {:ok, _} = Actors.call(rt, :a, :batch, [{:job, :work, "work", job, []}])
    assert_receive {:working, worker}
    ref = Process.monitor(actor)
    reason = {:done, "private reason"}
    {:ok, _} = Actors.call(rt, :a, :batch, [{:send, :target, {:received, :x}}, {:stop, reason}])
    assert_receive {:received, ^target, :x}
    assert_receive {:DOWN, ^ref, :process, ^actor, :normal}
    assert is_nil(Actors.whereis(rt, :a))
    send(worker, :finish)
    assert_receive {:event, :job_stop, %{actor_id: :a, outcome: :actor_stopped}}, 1000
    assert_receive {:event, :stop, meta}
    assert meta == %{actor_id: :a, partition: nil, reason_class: :tuple}
    assert_receive {:terminate, :a, ^reason, _, _}
    refute_received {:terminate, :a, _, _, _}
  end

  test "a stop counts towards the whole batch and the error recipe stops at n actual failures" do
    rt = runtime(max_directives_per_signal: 1)
    {:ok, actor} = Actors.start(rt, :a, Handler, Map.merge(data(:a), %{limit: 2, errors: 0}))
    ref = Process.monitor(actor)
    {:ok, _} = Actors.call(rt, :a, :batch, [{:stop, :done}, {:schedule, :t, 1, {:once, nil}}])
    assert_receive {:failed, 1, %{reason: {:capacity, :directives, 2}}}
    assert {:ok, %{data: %{errors: 1}, timers: []}} = Actors.snapshot(rt, :a)
    {:ok, _} = Actors.call(rt, :a, :batch, [{:send, :missing, {:noop, nil}}])
    assert_receive {:failed, 2, %{reason: :not_found}}
    assert_receive {:terminate, :a, {:max_errors, 2}, %{errors: 2}, _}
    assert_receive {:DOWN, ^ref, _, _, :normal}
  end

  test "the first stop takes effect at the end even when other directives follow it" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :a, Handler, data(:a))
    {:ok, target} = Actors.start(rt, :target, Handler, data(:target))

    {:ok, _} =
      Actors.call(rt, :a, :batch, [
        {:stop, :first},
        {:send, :target, {:received, :last}},
        {:stop, :second}
      ])

    assert_receive {:received, ^target, :last}
    assert_receive {:terminate, :a, :first, _, _}
    refute_received {:terminate, :a, _, _, _}
  end

  test "checkpoint recovery re-arms volatile resources after thaw, crash and idle" do
    # Both the restored and the replacement entry fall due soon. Their next
    # occurrence is far away, so a duplicate delivery cannot be a new fire.
    rt =
      runtime(
        next_fire: fn _, _ ->
          arms = Process.get(:cron_arms, 0)
          Process.put(:cron_arms, arms + 1)
          {:ok, if(arms < 2, do: 10, else: 60_000)}
        end
      )

    seed = Map.put(data(:root), :arm, true)
    cp = %{version: 1, calendar: [Handler.cron()], data: seed}
    {:ok, thawed} = Actors.thaw(rt, :root, Handler, cp)
    assert_armed(rt, thawed)
    {:ok, _} = Actors.call(rt, :root, :quiesce, nil)
    assert :ok = Actors.hibernate(rt, :root)
    assert_receive {:saved, {nil, :root}, ^cp}
    assert_receive {:terminate, :root, :normal, ^seed, _}
    opts = [restart: :transient, idle_timeout: 30]
    {:ok, first} = Actors.get_or_start(rt, :root, Handler, nil, opts)
    assert_armed(rt, first)
    {:ok, _} = Actors.call(rt, :feed, :hook, :hold)
    Process.exit(first, :kill)
    assert_receive {:recovered, second}, 1000
    assert_receive {:terminate, :feed, :normal, %{hook: :hold}, retiring}, 1000
    # Let the replacement attempt to start the same ID while the source still owns it.
    old_feed = Actors.whereis(rt, :feed)
    await_monitor(second, old_feed, 100)
    send(retiring, :release)
    assert second != first
    assert_resources(rt, second)
    {:ok, _} = Actors.call(rt, :root, :quiesce, nil)
    ref = Process.monitor(second)
    assert_receive {:saved, {nil, :root}, ^cp}, 1000
    assert_receive {:terminate, :root, :normal, ^seed, _}
    assert_receive {:DOWN, ^ref, _, _, :normal}
    {:ok, third} = Actors.get_or_start(rt, :root, Handler, nil, opts)
    assert_armed(rt, third)
    refute_received {:recovered, _}
  end

  defp await_monitor(_, _, 0), do: flunk("replacement never waited for the retiring source")

  defp await_monitor(owner, resource, attempts) do
    {:monitors, monitors} = Process.info(owner, :monitors)

    unless {:process, resource} in monitors do
      Process.sleep(5)
      await_monitor(owner, resource, attempts - 1)
    end
  end

  defp assert_armed(rt, pid) do
    assert_receive {:recovered, ^pid}, 1000
    assert_resources(rt, pid)
  end

  defp assert_resources(rt, pid) do
    assert_receive {:once, ^pid, nil}, 1000
    assert_receive {:pulse, ^pid, nil}, 1000
    assert_receive {:pulse, ^pid, nil}, 1000
    assert_receive {:received, ^pid, :cron}, 1000
    refute_receive {:received, ^pid, :cron}, 25

    assert {:ok,
            %{resources: %{{:source, :feed} => feed, {:child, :child} => child}, timers: timers}} =
             Actors.snapshot(rt, :root)

    assert Enum.sort(timers) == [:daily, :pulse]
    assert Process.alive?(feed.pid) and Process.alive?(child.pid)
  end

  test "source replacement calls the old hook once and kill bypasses the new hook" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :root, Handler, data(:root))

    for name <- [:old, :new] do
      {:ok, _} =
        Actors.call(rt, :root, :batch, [{:start_source, :feed, :feed, Handler, data(name)}])
    end

    assert_receive {:terminate, :old, :shutdown, _, _}
    new = Actors.whereis(rt, :feed)
    ref = Process.monitor(new)
    Process.exit(new, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    refute_received {:terminate, :old, _, _, _}
    refute_received {:terminate, :new, _, _, _}
  end

  test "hibernate, idle and shutdown checkpoint before cleanup and use the same final data" do
    rt = runtime()

    for {id, opts} <- [explicit: [], idle: [idle_timeout: 30], shutdown: [restart: :transient]] do
      final = data(id)
      {:ok, actor} = Actors.get_or_start(rt, id, Handler, final, opts)
      ref = Process.monitor(actor)

      case id do
        :explicit -> assert :ok = Actors.hibernate(rt, id)
        :idle -> :ok
        :shutdown -> assert :ok = stop_supervised(rt.supervisor)
      end

      # Receive the next message without selective matching to assert actual order.
      assert_receive first, 1000
      assert {:saved, {nil, ^id}, %{data: ^final}} = first
      assert_receive second, 1000
      assert {:terminate, ^id, _, ^final, _} = second
      assert_receive {:DOWN, ^ref, _, _, _}
      refute_received {:terminate, ^id, _, _, _}
    end
  end

  test "a hanging and a raising terminate are bounded and reported on explicit stop" do
    observe([:terminate])
    rt = runtime(timeout: 160)

    for {hook, outcome} <- [hang: :timeout, raise: :error] do
      {:ok, actor} =
        Actors.get_or_start(rt, hook, Handler, Map.put(data(hook), :hook, hook),
          restart: :transient
        )

      started = System.monotonic_time(:millisecond)
      assert :ok = Actors.stop(rt, hook)
      elapsed = System.monotonic_time(:millisecond) - started
      assert elapsed < 320
      assert_receive {:terminate, ^hook, :normal, _, worker}
      assert_receive {:event, :terminate, %{actor_id: ^hook, outcome: ^outcome}}
      refute Process.alive?(actor) or Process.alive?(worker)
    end
  end

  test "supervisor shutdown bounds checkpoint and cleanup together and reaps a hung callback" do
    observe([:terminate])
    rt = runtime(timeout: 240)

    {:ok, actor} =
      Actors.get_or_start(rt, :a, Handler, Map.put(data(:a), :hook, :hang), restart: :transient)

    stop = Task.async(fn -> Supervisor.stop(Process.whereis(rt.supervisor)) end)
    assert_receive {:saved, {nil, :a}, _}, 1000
    assert_receive {:terminate, :a, :shutdown, _, worker}, 1000
    ref = Process.monitor(worker)
    assert :ok = Task.await(stop, 450)
    assert_receive {:DOWN, ^ref, _, _, :killed}, 250
    assert_receive {:event, :terminate, %{actor_id: :a, outcome: outcome}}, 250
    assert outcome in [:timeout, :interrupted]
    refute Process.alive?(actor)
  end

  test "inventory pages enumerate only live actor registrations in the addressed partition" do
    rt = Actors.partition(runtime(), {:_, :"$1"})
    other = Actors.partition(rt, :other)
    {:ok, _} = Actors.start(other, 0, Handler, data(:other))

    actors =
      for i <- 1..1000, into: %{} do
        {:ok, pid} = Actors.start(rt, i, Handler, data(i))
        {i, pid}
      end

    for i <- 2..1000//2, do: assert(:ok == Actors.stop(rt, i))
    assert Actors.count(rt) == 500
    assert Actors.count(other) == 1
    entries = pages(rt, nil, [])
    assert length(entries) == 500

    assert Map.new(entries, fn {i, pid, Handler} -> {i, pid} end) ==
             Map.reject(actors, fn {i, _} -> rem(i, 2) == 0 end)

    for limit <- [0, 1001, :all],
        do: assert_raise(ArgumentError, fn -> Actors.list(rt, limit: limit) end)
  end

  test "a graceful stop leaves the inventory before stop/2 returns" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :kept, Handler, data(:kept))
    {:ok, actor} = Actors.start(rt, :gone, Handler, data(:gone))

    # Hold the Registry's exit cleanup: the count must not depend on it.
    partitions = for {_, pid, _, _} <- Supervisor.which_children(rt.registry), do: pid
    Enum.each(partitions, &:sys.suspend/1)

    try do
      assert :ok = Actors.stop(rt, :gone)
      refute Process.alive?(actor)
      assert Actors.count(rt) == 1
      assert [{:kept, _, Handler}] = Actors.list(rt).items
    after
      Enum.each(partitions, &:sys.resume/1)
    end
  end

  defp pages(rt, cursor, seen) do
    %{items: items, cursor: next} = Actors.list(rt, limit: 37, after: cursor)
    assert length(items) <= 37
    if next, do: pages(rt, next, items ++ seen), else: items ++ seen
  end
end
