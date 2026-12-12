defmodule ExAgent.Coordination.BusTest do
  # The atom-count check observes the entire VM.
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.{Actors, Bus, Signal}

  defmodule Recorder do
    @behaviour ExAgent.Coordination.Actor
    @impl true
    def init(observer) do
      send(observer, {:activated, self()})
      observer
    end

    @impl true
    def handle_signal(type, %Signal{} = signal, observer) do
      send(observer, {:handled, self(), type, signal.id})
      {observer, []}
    end

    def handle_signal(_, _, observer), do: {observer, []}
  end

  setup do
    %{bus: start_supervised!({Bus, name: __MODULE__.Bus})}
  end

  defp runtime(opts \\ []) do
    runtime = struct!(Actors, [registry: __MODULE__.Registry, supervisor: __MODULE__.Sup] ++ opts)
    start_supervised!({Actors, runtime})
    runtime
  end

  test "a suspended first actor and a fast second actor share a finite publish deadline", %{
    bus: bus
  } do
    runtime = runtime(max_pending: 1)
    {:ok, slow} = Actors.start(runtime, :slow, Recorder, self())
    {:ok, fast} = Actors.start(runtime, :fast, Recorder, self())

    {:ok, slow_sub} =
      Bus.subscribe_actors(bus, "door.*", runtime: runtime, key: fn _ -> {:ok, :slow} end)

    {:ok, fast_sub} =
      Bus.subscribe_actors(bus, "door.*", runtime: runtime, key: fn _ -> {:ok, :fast} end)

    :sys.suspend(slow)

    try do
      signals = for i <- 1..5, do: Signal.new!("door.open", i)
      started = System.monotonic_time(:millisecond)
      {:ok, %{deliveries: deliveries}} = Bus.publish(bus, signals, timeout: 500)
      assert System.monotonic_time(:millisecond) - started < 650
      assert length(deliveries) == 10

      for {signal, [a, b]} <- Enum.zip(signals, Enum.chunk_every(deliveries, 2)) do
        assert a.subscription_id == slow_sub and a.status in [:busy, :unconfirmed]
        assert b.subscription_id == fast_sub and b.status == :accepted
        assert a.signal_id == signal.id and b.signal_id == signal.id
        assert_receive {:handled, ^fast, :signal, id} when id == signal.id
      end

      assert Process.info(slow, :message_queue_len) == {:message_queue_len, 1}
    after
      :sys.resume(slow)
    end

    {:ok, _} = Actors.snapshot(runtime, :slow)
    refute_received {:handled, ^slow, _, _}
  end

  test "cold concurrent publications activate one partitioned actor and account for every signal",
       %{bus: bus} do
    runtime = runtime()
    parent = self()

    {:ok, sub} =
      Bus.subscribe_actors(bus, "warehouse.**.motion",
        runtime: runtime,
        partition: :west,
        key: fn s -> {:ok, s.data.warehouse_id} end,
        activation:
          {:get_or_start, Recorder, fn _ -> parent end, [restart: :transient, attach: parent]},
        signal: :motion
      )

    n = 20

    tasks =
      for i <- 1..n do
        Task.async(fn ->
          receive do
            :go -> :ok
          end

          signal = Signal.new!("warehouse.west.camera.motion", %{warehouse_id: "w1", i: i})
          {signal.id, Bus.publish(bus, signal)}
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))

    actor =
      Enum.map(tasks, &Task.await/1)
      |> Enum.map(fn {id, result} ->
        assert {:ok,
                %{
                  deliveries: [
                    %{
                      signal_id: ^id,
                      subscription_id: ^sub,
                      target: {:actor, :west, "w1"},
                      status: :accepted
                    }
                  ]
                }} = result

        assert_receive {:handled, actor, :motion, ^id}
        actor
      end)
      |> Enum.uniq()

    assert [pid] = actor
    assert_receive {:activated, ^pid}
    refute_received {:activated, _}
    assert Actors.whereis(Actors.partition(runtime, :west), "w1") == pid
    assert Actors.whereis(runtime, "w1") == nil
  end

  test "1,000 dead PID subscriptions free their slots and monitors", %{bus: bus} do
    for _ <- 1..1000 do
      pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      {:ok, _} = Bus.subscribe(bus, "sensor.**", pid: pid)
      pid
    end
    |> then(fn pids ->
      assert length(elem(Process.info(bus, :monitors), 1)) == 1000
      Enum.each(pids, &send(&1, :stop))
    end)

    wait_until(fn -> Process.info(bus, :monitors) == {:monitors, []} end)
    signal = Signal.new!("sensor.one")
    wait_until(fn -> Bus.publish(bus, signal) == {:ok, %{deliveries: []}} end)
  end

  test "10,000 distinct published types leave the VM atom count unchanged", %{bus: bus} do
    {:ok, _} = Bus.subscribe(bus, "sensor.*", pid: self())

    publish = fn i ->
      signal = Signal.new!("sensor.n#{i}")
      assert {:ok, %{deliveries: [%{status: :accepted}]}} = Bus.publish(bus, signal)
      assert_receive {:signal, ^signal}
    end

    Enum.each(1..10, publish)
    before = :erlang.system_info(:atom_count)
    Enum.each(11..10010, publish)
    assert :erlang.system_info(:atom_count) == before
  end

  test "blocked destination and suspended bus owner do not delay an unrelated publisher", %{
    bus: bus
  } do
    runtime = runtime()
    owner = self()

    {:ok, _} =
      Bus.subscribe_actors(bus, "slow",
        runtime: runtime,
        key: fn _ ->
          send(owner, {:waiting, self()})

          receive do
            :release -> :skip
          end
        end
      )

    {:ok, _} = Bus.subscribe(bus, "fast", pid: self())
    :sys.suspend(bus)

    try do
      slow = Task.async(fn -> Bus.publish(bus, Signal.new!("slow"), timeout: 1_000) end)
      assert_receive {:waiting, worker}

      assert {:ok, %{deliveries: [%{status: :accepted}]}} =
               Bus.publish(bus, Signal.new!("fast"), timeout: 100)

      assert_receive {:signal, %Signal{type: "fast"}}
      assert Task.yield(slow, 0) == nil
      send(worker, :release)
      assert {:ok, %{deliveries: [%{status: :skipped}]}} = Task.await(slow)
    after
      :sys.resume(bus)
    end
  end

  test "bounded activation waits do not shorten the runtime of the new actor or replay the signal",
       %{bus: bus} do
    owner = self()

    store = %{
      load: fn _ ->
        send(owner, {:loading, self()})

        receive do
          :finish -> :not_found
        end
      end,
      save: fn _, _ -> :ok end
    }

    runtime = runtime(checkpoint_store: store)

    {:ok, sub} =
      Bus.subscribe_actors(bus, "go",
        runtime: runtime,
        key: fn _ -> {:ok, 1} end,
        activation: {:get_or_start, Recorder, fn _ -> owner end, []}
      )

    {:ok, fast} = Bus.subscribe(bus, "go", pid: self())
    publisher = Task.async(fn -> Bus.publish(bus, Signal.new!("go"), timeout: 300) end)
    assert_receive {:loading, loader}

    assert {:ok,
            %{
              deliveries: [
                %{subscription_id: ^sub, status: :unconfirmed},
                %{subscription_id: ^fast, status: :accepted}
              ]
            }} = Task.await(publisher, 500)

    send(loader, :finish)
    assert_receive {:activated, actor}, 1000
    assert Actors.whereis(runtime, 1) == actor
    assert {:ok, _} = Actors.snapshot(runtime, 1)
    refute_received {:handled, ^actor, _, _}
  end

  test "ordered filters, caller errors, local PID admission and idempotent removal", %{bus: bus} do
    runtime = runtime()
    {:ok, wildcard} = Bus.subscribe(bus, "order.*", pid: self(), max_message_queue_len: 1)
    {:ok, literal} = Bus.subscribe(bus, "order.paid", pid: self(), where: &(&1.data == 1))

    {:ok, priority} =
      Bus.subscribe_actors(bus, "**",
        runtime: runtime,
        priority: 1,
        key: fn _ -> {:error, :bad_key} end
      )

    {:ok, _} = Bus.subscribe(bus, "**", pid: self(), where: fn _ -> raise "invalid" end)

    {:ok, missing} =
      Bus.subscribe_actors(bus, "order.*", runtime: runtime, key: fn _ -> {:ok, 7} end)

    first = Signal.new!("order.paid", 1)
    assert {:ok, %{deliveries: deliveries}} = Bus.publish(__MODULE__.Bus, first)

    assert Enum.map(deliveries, &{&1.subscription_id, &1.status}) ==
             [
               {priority, {:error, :bad_key}},
               {literal, :accepted},
               {wildcard, :busy},
               {missing, :not_running}
             ]

    assert_receive {:signal, ^first}
    assert :ok = Bus.unsubscribe(bus, literal)
    assert :ok = Bus.unsubscribe(bus, literal)

    assert {:ok, %{deliveries: [%{}, %{subscription_id: ^wildcard, status: :accepted}, %{}]}} =
             Bus.publish(bus, first)
  end

  test "an incomplete envelope or invalid trace rejects the entire batch", %{bus: bus} do
    {:ok, _} = Bus.subscribe(bus, "**", pid: self())
    signal = Signal.new!("review.done", %{}, source: "/reviews")

    for bad <- [
          Map.delete(signal, :subject),
          Map.delete(signal, :data),
          Map.put(signal, :debug_data, "private"),
          %{signal | time: Map.delete(signal.time, :second)},
          %{signal | time: %{signal.time | month: 18}},
          %{signal | time: %{signal.time | std_offset: 60}},
          %{signal | metadata: %{traceparent: 42}}
        ] do
      assert_raise ArgumentError, fn -> Bus.publish(bus, [signal, bad]) end
      assert {:error, :invalid_attribute} = Signal.to_cloudevent(bad)
    end

    refute_received {:signal, _}
  end

  test "admission, option errors and bus death leave explicit results" do
    bus = start_supervised!({Bus, name: __MODULE__.Limited, max_subscriptions: 1})
    assert {:error, {:invalid_pattern, _}} = Bus.subscribe(bus, "a..b", pid: self())
    assert_raise ArgumentError, fn -> Bus.subscribe(bus, "a", pid: self(), priority: 101) end
    assert_raise ArgumentError, fn -> Bus.subscribe_actors(bus, "**", mode: :call) end
    assert {:ok, _} = Bus.subscribe(bus, "**", pid: self())
    assert {:error, :max_subscriptions} = Bus.subscribe(bus, "b", pid: self())
    s = Signal.new!("a")
    assert_raise ArgumentError, fn -> Bus.publish(bus, [s, :bad]) end
    assert_raise ArgumentError, fn -> Bus.publish(bus, [s, %{s | type: "a..b"}]) end
    assert_raise ArgumentError, fn -> Bus.publish(bus, s, timeout: :infinity) end
    refute_received {:signal, _}
    assert {:ok, %{deliveries: [%{status: {:error, :timeout}}]}} = Bus.publish(bus, s, timeout: 0)
    assert {:ok, %{deliveries: []}} = Bus.publish(bus, [])
    stop_supervised!(__MODULE__.Limited)
    assert {:error, :not_running} = Bus.publish(bus, s)
    assert {:error, :not_running} = Bus.publish(__MODULE__.Limited, s)
  end

  test "a closing actor, a lifecycle conflict and an unknown key remain distinguishable", %{
    bus: bus
  } do
    rt = runtime()
    observer = self()
    {:ok, actor} = Actors.get_or_start(rt, "one", Recorder, observer, [])

    for {pattern, activation} <- [
          {"live.*", :if_running},
          {"start.*", {:get_or_start, Recorder, fn _ -> observer end, [restart: :transient]}}
        ] do
      {:ok, _} =
        Bus.subscribe_actors(bus, pattern,
          runtime: rt,
          key: fn s -> {:ok, s.data} end,
          activation: activation
        )
    end

    assert {:ok, %{deliveries: [%{status: {:error, {:conflict, :lifecycle}}}]}} =
             Bus.publish(bus, Signal.new!("start.key", "one"))

    saving =
      Task.async(fn ->
        Actors.hibernate(rt, "one", fn _ ->
          send(observer, :saving)

          receive do
            :finish -> :ok
          end
        end)
      end)

    assert_receive :saving

    for pattern <- ["live.key", "start.key"] do
      assert {:ok, %{deliveries: [%{status: :hibernating}]}} =
               Bus.publish(bus, Signal.new!(pattern, "one"))
    end

    send(actor, :finish)
    assert :ok = Task.await(saving)

    assert {:ok, %{deliveries: [%{status: :not_running}]}} =
             Bus.publish(bus, Signal.new!("live.key", "missing"))
  end

  test "publisher executes actor dispatch and emits content-free telemetry", %{bus: bus} do
    rt = runtime()
    {:ok, _} = Actors.start(rt, 1, Recorder, self())
    {:ok, sub} = Bus.subscribe_actors(bus, "t", runtime: rt, key: fn _ -> {:ok, 1} end)
    handler = make_ref()

    events = [
      [:exagent, :actor, :signal],
      [:exagent, :coordination, :bus, :delivery],
      [:exagent, :coordination, :bus, :publish]
    ]

    :ok = :telemetry.attach_many(handler, events, &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)
    caller = self()

    assert {:ok, %{deliveries: [%{status: :accepted}]}} =
             Bus.publish(bus, Signal.new!("t", :private_content))

    assert_receive {:observed, ^caller, [:exagent, :actor, :signal], _, _}

    assert_receive {:observed, ^caller, [:exagent, :coordination, :bus, :delivery], %{count: 1},
                    meta}

    assert meta == %{subscription_id: sub, outcome: :accepted}

    assert_receive {:observed, ^caller, [:exagent, :coordination, :bus, :publish], counts,
                    pub_meta}

    assert counts.signals == 1 and counts.deliveries == 1 and counts.duration >= 0
    assert pub_meta == %{outcome: :published}
  end

  def observe(event, measurements, metadata, owner) do
    send(owner, {:observed, self(), event, measurements, metadata})
  end

  test "timeout in a guard accounts for the candidate and preserves later deliveries", %{bus: bus} do
    {:ok, sub} = Bus.subscribe(bus, "e", pid: self(), where: fn _ -> Process.sleep(:infinity) end)
    {:ok, fast} = Bus.subscribe(bus, "e", pid: self())
    {:ok, %{deliveries: [a, b]}} = Bus.publish(bus, Signal.new!("e"), timeout: 160)
    assert {a.subscription_id, a.status} == {sub, :unconfirmed}
    assert {b.subscription_id, b.status} == {fast, :accepted}
    assert_receive {:signal, _}
    refute_received {:signal, _}
  end

  defp wait_until(check, attempts \\ 1000)
  defp wait_until(_, 0), do: flunk("condition did not become true")

  defp wait_until(check, n) do
    unless check.() do
      Process.sleep(5)
      wait_until(check, n - 1)
    end
  end
end
