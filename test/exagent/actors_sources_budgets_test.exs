defmodule ExAgent.ActorsSourcesBudgetsTest do
  use ExUnit.Case, async: true

  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.Ownership

  @moduletag :capture_log

  defmodule Owner do
    @behaviour ExAgent.Coordination.Actor

    @impl true
    def init(observer), do: %{observer: observer, count: 0, blob: nil}

    @impl true
    def handle_signal(:apply, {changes, directives}, state),
      do: {Map.merge(state, changes), directives}

    def handle_signal(type, payload, state)
        when type in [:sample, :resource_started, :resource_exited, :directive_failed] do
      send(state.observer, {type, payload})
      {state, []}
    end

    def handle_signal(_, _, state), do: {state, []}
  end

  defmodule Source do
    @behaviour ExAgent.Coordination.Actor

    @impl true
    def init(%{crash: true}), do: raise(ArgumentError, "source configuration rejected")
    def init(config), do: config

    @impl true
    def validate(%{valid: false}), do: {:error, :invalid_config}
    def validate(_config), do: :ok

    @impl true
    def handle_signal(:emit, n, config),
      do: {config, [{:parent, {:sample, %{gen: config.gen, n: n}}}]}

    def handle_signal(_, _, config), do: {config, []}
  end

  defmodule PlainSource do
    @behaviour ExAgent.Coordination.Actor

    @impl true
    def init(%{crash: true}), do: raise(ArgumentError, "source configuration rejected")
    def init(config), do: config

    @impl true
    def handle_signal(:emit, n, config),
      do: {config, [{:parent, {:sample, %{gen: config.gen, n: n}}}]}

    def handle_signal(_, _, config), do: {config, []}
  end

  defp new_runtime(fields \\ []) do
    suffix = System.unique_integer([:positive])

    runtime =
      struct!(
        %Actors{
          registry: Module.concat(__MODULE__, :"Registry_#{suffix}"),
          supervisor: Module.concat(__MODULE__, :"Supervisor_#{suffix}"),
          partition: {__MODULE__, suffix},
          next_fire: fn _, _ -> {:ok, 60_000} end
        },
        fields
      )

    start_supervised!(Supervisor.child_spec({Actors, runtime}, id: runtime.supervisor))
    runtime
  end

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

  defp observe(event, partition) do
    handler = make_ref()
    topic = [:exagent, :actor, event]
    :ok = :telemetry.attach(handler, topic, &__MODULE__.on_event/4, {self(), partition})
    on_exit(fn -> :telemetry.detach(handler) end)
  end

  def on_event([:exagent, :actor, event], _, %{partition: partition} = meta, {pid, partition}),
    do: send(pid, {:telemetry, event, meta})

  def on_event(_, _, _, _), do: :ok

  defp store(observer, table) do
    %{
      load: fn key ->
        case :ets.lookup(table, key) do
          [{_, checkpoint}] -> {:ok, checkpoint}
          [] -> :not_found
        end
      end,
      save: fn key, checkpoint ->
        send(observer, {:saved, key})
        :ets.insert(table, {key, checkpoint})
        :ok
      end
    }
  end

  defp ownership_state(runtime) do
    {:via, Registry, {runtime.registry, :ownership}} |> GenServer.whereis() |> :sys.get_state()
  end

  defp blob, do: :binary.copy("x", 4096)

  defp apply_directives(runtime, id, directives, changes \\ %{}),
    do: Actors.call(runtime, id, :apply, {changes, directives})

  defp start_owner(runtime, id \\ "owner") do
    {:ok, pid} = Actors.start(runtime, id, Owner, self())
    pid
  end

  defp start_feed(runtime, id, module, config) do
    assert {:ok, _} =
             apply_directives(runtime, "owner", [{:start_source, :feed, id, module, config}])

    assert_receive {:resource_started, %{kind: :source, tag: :feed, id: ^id, pid: pid}}
    pid
  end

  defp source_pid(runtime) do
    {:ok, %{resources: resources}} = Actors.snapshot(runtime, "owner")
    resources |> Map.get({:source, :feed}, %{}) |> Map.get(:pid)
  end

  defp queue_len(pid), do: pid |> Process.info(:message_queue_len) |> elem(1)

  # The owner handles `directives` first. The source emits while the owner is
  # suspended, so its relay is already queued when the owner retires that source.
  defp emit_behind(runtime, owner, emitter, directives) do
    :sys.suspend(owner)
    task = Task.async(fn -> apply_directives(runtime, "owner", directives) end)
    until(fn -> queue_len(owner) == 1 end)
    assert :ok = Actors.dispatch(runtime, emitter, :emit, :late)
    until(fn -> queue_len(owner) == 2 end)
    :sys.resume(owner)
    assert {:ok, _} = Task.await(task)
  end

  describe "R4 source replacement" do
    test "an invalid replacement under the same ID keeps the delivering source" do
      runtime = new_runtime()
      start_owner(runtime)
      old = start_feed(runtime, "feed", Source, %{gen: 1})

      directive = {:start_source, :feed, "feed", Source, %{gen: 2, valid: false}}
      assert {:ok, _} = apply_directives(runtime, "owner", [directive])

      assert_receive {:directive_failed, %{target: {:source, :feed}, reason: :invalid_config}}
      assert Process.alive?(old)
      assert source_pid(runtime) == old
      assert :ok = Actors.dispatch(runtime, "feed", :emit, 1)
      assert_receive {:sample, %{gen: 1, n: 1}}
      refute_received {:resource_exited, _}
    end

    test "a replacement under a new ID that fails to start keeps the old source" do
      runtime = new_runtime()
      start_owner(runtime)
      old = start_feed(runtime, "feed-1", PlainSource, %{gen: 1})

      directive = {:start_source, :feed, "feed-2", PlainSource, %{gen: 2, crash: true}}
      assert {:ok, _} = apply_directives(runtime, "owner", [directive])

      assert_receive {:directive_failed, %{target: {:source, :feed}}}
      assert Process.alive?(old)
      assert source_pid(runtime) == old
      assert Actors.whereis(runtime, "feed-2") == nil
      assert :ok = Actors.dispatch(runtime, "feed-1", :emit, 1)
      assert_receive {:sample, %{gen: 1, n: 1}}

      # The failed start released its claim on the new ID.
      assert {:ok, _} = Actors.start(runtime, "feed-2", PlainSource, %{gen: 3})
    end

    test "validation passes but start fails under the same ID: the tag is empty and reported" do
      runtime = new_runtime()
      start_owner(runtime)
      old = start_feed(runtime, "feed", Source, %{gen: 1})

      directive = {:start_source, :feed, "feed", Source, %{gen: 2, crash: true}}
      assert {:ok, _} = apply_directives(runtime, "owner", [directive])

      assert_receive {:directive_failed, %{target: {:source, :feed}}}
      refute Process.alive?(old)
      assert source_pid(runtime) == nil
    end

    for {label, module, new_id} <- [
          {"the same ID", Source, "feed-1"},
          {"a new ID", PlainSource, "feed-2"}
        ] do
      test "a valid replacement under #{label} leaves one live source for the tag" do
        runtime = new_runtime()
        start_owner(runtime)
        old = start_feed(runtime, "feed-1", unquote(module), %{gen: 1})
        new_id = unquote(new_id)

        directive = {:start_source, :feed, new_id, unquote(module), %{gen: 2}}
        assert {:ok, _} = apply_directives(runtime, "owner", [directive])

        refute Process.alive?(old)
        assert_receive {:resource_started, %{tag: :feed, id: ^new_id, pid: new}}
        assert source_pid(runtime) == new
        assert Process.alive?(new)

        sources =
          for {_, pid, _, _} <- DynamicSupervisor.which_children(runtime.supervisor),
              pid in [old, new],
              do: pid

        assert sources == [new]
        assert :ok = Actors.dispatch(runtime, new_id, :emit, 1)
        assert_receive {:sample, %{gen: 2, n: 1}}
        refute_received {:directive_failed, _}
      end

      test "relays admitted from a source replaced under #{label} are not applied" do
        runtime = new_runtime()
        owner = start_owner(runtime)
        old = start_feed(runtime, "feed-1", unquote(module), %{gen: 1})
        new_id = unquote(new_id)

        directive = {:start_source, :feed, new_id, unquote(module), %{gen: 2}}
        emit_behind(runtime, owner, "feed-1", [directive])

        refute Process.alive?(old)
        assert_receive {:resource_started, %{tag: :feed, id: ^new_id}}
        refute_receive {:sample, %{gen: 1}}, 100

        assert :ok = Actors.dispatch(runtime, new_id, :emit, :fresh)
        assert_receive {:sample, %{gen: 2, n: :fresh}}
      end
    end

    test "relays admitted from a stopped source are not applied" do
      runtime = new_runtime()
      owner = start_owner(runtime)
      old = start_feed(runtime, "feed", Source, %{gen: 1})
      observe(:signal, runtime.partition)

      emit_behind(runtime, owner, "feed", [{:stop_source, :feed}])

      refute Process.alive?(old)
      refute_receive {:sample, %{gen: 1}}, 100
      assert_received {:telemetry, :signal, %{actor_id: "owner", outcome: :source_retired}}
      assert {:ok, %{count: 0}} = Actors.call(runtime, "owner", :ping, nil)
    end
  end

  describe "R7 budgets" do
    test "a batch over max_directives_per_signal applies nothing and keeps the previous data" do
      runtime = new_runtime(max_directives_per_signal: 2)
      start_owner(runtime)
      observe(:directive_failed, runtime.partition)

      batch = [
        {:schedule, :a, 60_000, {:tick, nil}},
        {:schedule, :b, 60_000, {:tick, nil}},
        {:start_source, :feed, "feed", Source, %{gen: 1}}
      ]

      assert {:ok, %{count: 0}} = apply_directives(runtime, "owner", batch, %{count: 1})
      assert_receive {:directive_failed, %{target: :batch, reason: {:capacity, :directives, 3}}}
      assert_received {:telemetry, :directive_failed, %{actor_id: "owner", kind: :batch}}

      assert {:ok, %{data: %{count: 0}, timers: [], resources: resources}} =
               Actors.snapshot(runtime, "owner")

      assert resources == %{}
      assert Actors.whereis(runtime, "feed") == nil
      refute_received {:resource_started, _}

      # A batch at the limit applies in full.
      directives = Enum.take(batch, 2)
      assert {:ok, %{count: 1}} = apply_directives(runtime, "owner", directives, %{count: 1})
      assert {:ok, %{timers: timers}} = Actors.snapshot(runtime, "owner")
      assert Enum.sort(timers) == [:a, :b]
      refute_received {:directive_failed, _}
    end

    test "max_resources bounds the peak of tracked children and sources in a batch" do
      runtime = new_runtime(max_resources: 1)
      start_owner(runtime)
      source = start_feed(runtime, "feed", Source, %{gen: 1})
      spawn = {:spawn, :child, "child", Owner, self(), :stop, :temporary}

      assert {:ok, %{count: 0}} = apply_directives(runtime, "owner", [spawn], %{count: 1})
      assert_receive {:directive_failed, %{target: :batch, reason: {:capacity, :resources, 2}}}
      assert Actors.whereis(runtime, "child") == nil
      assert source_pid(runtime) == source

      # Replacing a source under its tag keeps one tracked entry.
      replace = {:start_source, :feed, "feed", Source, %{gen: 2}}
      assert {:ok, _} = apply_directives(runtime, "owner", [replace])
      assert_receive {:resource_started, %{kind: :source, tag: :feed}}

      # Stopping first keeps the peak within the limit.
      directives = [{:stop_source, :feed}, spawn]
      assert {:ok, %{count: 1}} = apply_directives(runtime, "owner", directives, %{count: 1})
      assert_receive {:resource_started, %{kind: :child, tag: :child}}
      refute_received {:directive_failed, _}
    end

    test "restoring a checkpoint over max_state_bytes fails before arming its calendar" do
      observer = self()

      next_fire = fn _, _ ->
        send(observer, :calendar_armed)
        {:ok, 60_000}
      end

      table = :ets.new(:checkpoints, [:public])
      store = store(observer, table)
      runtime = new_runtime(max_state_bytes: 1024, next_fire: next_fire, checkpoint_store: store)
      key = {runtime.partition, "big"}
      tick = {:cron, :daily, "0 0 * * *", "Etc/UTC", {:tick, nil}}
      data = %{observer: observer, count: 7, blob: blob()}
      big = %{version: 1, data: data, calendar: [tick]}
      :ets.insert(table, {key, big})
      bytes = :erlang.external_size(big)
      assert bytes > 1024

      assert {:error, {:capacity, :state_bytes, ^bytes}} =
               Actors.get_or_start(runtime, "big", Owner, observer)

      assert {:error, {:capacity, :state_bytes, ^bytes}} =
               Actors.thaw(runtime, "big", Owner, big)

      refute_received :calendar_armed
      assert Actors.whereis(runtime, "big") == nil
      assert Registry.lookup(runtime.registry, {:actor, runtime.partition, "big"}) == []
      assert DynamicSupervisor.count_children(runtime.supervisor).active == 0
      ownership = ownership_state(runtime)
      assert ownership.actors == %{}
      refute is_map_key(ownership.incarnations, key)
      assert ownership.flights == %{}

      # Nothing partial remains: a checkpoint within the budget restores the key.
      :ets.insert(table, {key, %{big | data: %{data | blob: nil}}})
      assert {:ok, pid} = Actors.get_or_start(runtime, "big", Owner, observer)
      assert_receive :calendar_armed
      assert {:ok, %{data: %{count: 7}, timers: [:daily]}} = Actors.snapshot(runtime, "big")
      assert Actors.whereis(runtime, "big") == pid
    end

    test "an oversized save writes nothing and keeps the actor running" do
      table = :ets.new(:checkpoints, [:public])
      runtime = new_runtime(max_state_bytes: 1024, checkpoint_store: store(self(), table))
      observe(:checkpoint, runtime.partition)
      pid = start_owner(runtime)

      assert {:ok, _} = apply_directives(runtime, "owner", [], %{blob: blob()})
      assert {:error, {:capacity, :state_bytes, bytes}} = Actors.hibernate(runtime, "owner")
      assert bytes > 1024
      assert_received {:telemetry, :checkpoint, %{trigger: :explicit, outcome: :capacity}}
      refute_received {:saved, _}
      assert :ets.tab2list(table) == []
      assert Actors.whereis(runtime, "owner") == pid
      refute Ownership.closing?(runtime, pid)
      assert :ok = Actors.dispatch(runtime, "owner", :ping, nil)

      # Within the budget the same actor saves and stops.
      assert {:ok, _} = apply_directives(runtime, "owner", [], %{blob: nil})
      assert :ok = Actors.hibernate(runtime, "owner")
      assert_receive {:saved, _}
    end

    test "an idle root over max_state_bytes stays alive and reports, then idles once it fits" do
      table = :ets.new(:checkpoints, [:public])
      runtime = new_runtime(max_state_bytes: 1024, checkpoint_store: store(self(), table))
      observe(:checkpoint, runtime.partition)
      assert {:ok, pid} = Actors.get_or_start(runtime, "root", Owner, self(), idle_timeout: 20)
      ref = Process.monitor(pid)

      assert {:ok, _} = apply_directives(runtime, "root", [], %{blob: blob()})
      assert_receive {:telemetry, :checkpoint, %{trigger: :idle, outcome: :capacity}}, 1_000
      # No retry loop: the same state cannot fit until a signal changes it.
      refute_receive {:telemetry, :checkpoint, _}, 150
      assert Actors.whereis(runtime, "root") == pid
      refute_received {:saved, _}

      assert {:ok, _} = apply_directives(runtime, "root", [], %{blob: nil})
      assert_receive {:telemetry, :checkpoint, %{trigger: :idle, outcome: :saved}}, 1_000
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
      assert [{_, %{data: %{blob: nil}}}] = :ets.tab2list(table)
    end

    test "budgets accept :infinity or a non-negative integer at the runtime boundary" do
      base = %Actors{registry: __MODULE__.Unused, supervisor: __MODULE__.Unused}
      assert {:ok, _} = Actors.init(base)

      assert {:ok, _} =
               Actors.init(%{base | max_directives_per_signal: 0, max_resources: 0})

      for {field, value} <- [
            max_directives_per_signal: -1,
            max_resources: :none,
            max_state_bytes: 1.5,
            max_state_bytes: nil
          ] do
        assert_raise ArgumentError, ~r/#{field}/, fn ->
          Actors.init(Map.put(base, field, value))
        end
      end
    end
  end
end
