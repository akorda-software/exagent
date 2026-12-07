defmodule ExAgent.ActorsV1RegressionsTest.Fixtures do
  @moduledoc false

  defmodule Node do
    @moduledoc false
    @behaviour ExAgent.Coordination.Actor
    def init(seed), do: seed
    def handle_signal(:ops, ops, data), do: {data, ops}
    def handle_signal(_, _, data), do: {data, []}
  end

  defmodule Observer do
    @moduledoc false
    @behaviour ExAgent.Coordination.Actor
    def init({:pause_init, observer}) do
      send(observer, {:init_in_progress, self()})

      receive do
        :resume -> observer
      end
    end

    def init(observer), do: observer
    def handle_signal(:ops, ops, observer), do: {observer, ops}

    def handle_signal(:pending_parent, _, observer) do
      send(observer, {:child_active, self()})

      receive do
        :resume -> {observer, [{:parent, {:sample, :old_child}}]}
      end
    end

    def handle_signal(type, payload, observer)
        when type in [:directive_failed, :sample, :started, :recovered] do
      send(observer, {type, self(), payload})
      {observer, []}
    end

    def handle_signal(_, _, observer), do: {observer, []}
  end

  defmodule JobActor do
    @moduledoc false
    @behaviour ExAgent.Coordination.Actor
    def init(observer), do: observer

    def handle_signal(:work, id, observer) do
      work = fn ->
        send(observer, {:working, self()})

        receive do
          :complete -> {:ok, "original"}
        end
      end

      {observer, [{:job, :work, "approved job", work, [id: id]}]}
    end

    def handle_signal(:job_finished, _, observer) do
      send(observer, :job_finished_applied)
      {observer, []}
    end

    def handle_signal(:directive_failed, error, observer) do
      send(observer, {:directive_failed, self(), error})
      {observer, []}
    end

    def handle_signal(_, _, observer), do: {observer, []}
  end

  defmodule Digest do
    @moduledoc false
    @behaviour ExAgent.Coordination.Actor
    def init(observer), do: observer

    # The documented pattern: arm the schedule on :started and on :recovered.
    def handle_signal(type, payload, observer) when type in [:started, :recovered] do
      send(observer, {type, self(), payload})
      {observer, [{:cron, :digest, "0 8 * * *", "Etc/UTC", {:digest, nil}}]}
    end

    def handle_signal(_, _, observer), do: {observer, []}
  end

  defmodule Publisher do
    @moduledoc false
    @behaviour ExAgent.Coordination.Actor
    alias ExAgent.Coordination.Signal
    def init(config), do: config

    def handle_signal(:go, _, %{bus: bus, peer: peer} = s),
      do: {s, [{:publish, :out, bus, Signal.new!("to.#{peer}")}]}

    def handle_signal(:publish_raw, directive, s), do: {s, [directive]}

    def handle_signal(:published, %{tag: tag, deliveries: d}, %{observer: o} = s) do
      send(o, {:published, self(), tag, Enum.map(d, & &1.status)})
      {s, []}
    end

    def handle_signal(:signal, %Signal{type: type}, %{observer: o} = s) do
      send(o, {:applied, self(), type})
      {s, []}
    end

    def handle_signal(:directive_failed, error, %{observer: o} = s) do
      send(o, {:directive_failed, self(), error})
      {s, []}
    end

    def handle_signal(_, _, s), do: {s, []}
  end

  defmodule Strict do
    @moduledoc false
    @behaviour ExAgent.Coordination.Actor
    def init({:valid, value}), do: value
    def init({:throw, value}), do: throw(value)
    def init({:exit, reason}), do: exit(reason)
    def init({:badarg, _}), do: :erlang.error(:badarg)
    def handle_signal(_, _, data), do: {data, []}
  end
end

defmodule ExAgent.ActorsV1RegressionsTest.Helpers do
  @moduledoc false
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias ExAgent.Coordination.{Actors, Bus}

  def runtime(opts \\ []) do
    base =
      Module.concat(ExAgent.ActorsV1RegressionsTest, "R#{System.unique_integer([:positive])}")

    {jobs?, opts} = Keyword.pop(opts, :jobs, false)

    jobs =
      if jobs? do
        name = Module.concat(base, Jobs)
        start_supervised!({ExAgent.Jobs, name: name, max_running: 2})
        name
      end

    runtime =
      struct!(
        Actors,
        Keyword.merge(
          [
            registry: Module.concat(base, Registry),
            supervisor: Module.concat(base, Sup),
            jobs: jobs
          ],
          opts
        )
      )

    start_supervised!({Actors, runtime})
    runtime
  end

  def bus do
    start_supervised!(
      {Bus,
       name:
         Module.concat(
           ExAgent.ActorsV1RegressionsTest,
           "Bus#{System.unique_integer([:positive])}"
         )}
    )
  end

  def store(tab) do
    %{
      load: fn key ->
        case :ets.lookup(tab, key) do
          [{_, checkpoint}] -> {:ok, checkpoint}
          [] -> :not_found
        end
      end,
      save: fn key, checkpoint ->
        :ets.insert(tab, {key, checkpoint})
        :ok
      end
    }
  end

  def ownership(runtime), do: GenServer.whereis({:via, Registry, {runtime.registry, :ownership}})

  def eventually(fun, ms \\ 1_000), do: loop(fun, System.monotonic_time(:millisecond) + ms)

  defp loop(fun, deadline) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(5) && loop(fun, deadline)
    end
  end

  def queued?(pid, matcher) do
    case Process.info(pid, :messages) do
      {:messages, messages} -> Enum.any?(messages, matcher)
      nil -> false
    end
  end

  # Telemetry handlers are global: forward only events of the given actor id.
  def telemetry(events, actor_id) do
    handler = "v1-regression-#{System.unique_integer([:positive])}"
    :telemetry.attach_many(handler, events, &__MODULE__.forward/4, {self(), actor_id})
    handler
  end

  def forward(event, measurements, %{actor_id: id} = meta, {pid, id}),
    do: send(pid, {:telemetry, event, measurements, meta})

  def forward(_, _, _, _), do: :ok
end

defmodule ExAgent.ActorsV1RegressionsTest do
  # Regressions for the V1 review of the 3.2.0 coordination delta (B2).
  # Each test is tagged with its finding: `mix test --only finding:F04`.
  use ExUnit.Case, async: true

  import ExAgent.ActorsV1RegressionsTest.Helpers

  alias ExAgent.ActorsV1RegressionsTest.Fixtures.{
    Digest,
    JobActor,
    Node,
    Observer,
    Publisher,
    Strict
  }

  alias ExAgent.Coordination.{Actors, Bus, Router, Signal}
  alias ExAgent.Coordination.Actors.Topology

  @tag finding: "F01"
  test "F01 reconcile reports a live key with another lifecycle or callback as a conflict" do
    rt = runtime()
    {:ok, pid} = Actors.get_or_start(rt, {:team, :a}, Node, 0)
    t = Topology.new!([[name: :a, callback: Node, input: 0, opts: [restart: :transient]]])

    assert {:error, report} = Topology.reconcile(rt, :team, t, expected_revision: nil)

    assert %{a: %{expected: {:lifecycle, expected}, observed: {:lifecycle, observed}}} =
             report.conflicts

    assert {expected[:restart], observed[:restart]} == {:transient, :temporary}
    refute :a in report.confirmed
    assert Actors.whereis(rt, {:team, :a}) == pid

    {:ok, _} = Actors.get_or_start(rt, {:other, :a}, Observer, self())
    t = Topology.new!([[name: :a, callback: Node, input: 0]])
    assert {:error, report} = Topology.reconcile(rt, :other, t)

    assert report.conflicts == %{
             a: %{expected: {:callback, Node}, observed: {:callback, Observer}}
           }
  end

  @tag finding: "F02"
  test "F02 a failed adoption stops the node this reconcile started and the same intent converges" do
    rt = runtime(max_resources: 1)
    {:ok, _} = Actors.start(rt, {:t, :p}, Node, 0)

    :ok =
      Actors.dispatch(rt, {:t, :p}, :ops, [
        {:spawn, :other, :occupied, Node, 0, :stop, :temporary}
      ])

    team =
      Topology.new!([
        [name: :p, callback: Node, input: 0],
        [name: :c, callback: Node, input: 0, owner: :p]
      ])

    assert {:error, first} = Topology.reconcile(rt, :t, team)
    assert first.failures[:c] == {:capacity, :resources, 2}
    refute Map.has_key?(first.uncertain, :c)
    assert Actors.whereis(rt, {:t, :c}) == nil

    :ok = Actors.dispatch(rt, {:t, :p}, :ops, [{:stop_child, :other}])
    assert {:ok, report} = Topology.reconcile(rt, :t, team)
    assert :c in report.confirmed

    assert {:ok, %{parent: %{id: {:t, :p}}}} = Actors.snapshot(rt, {:t, :c})
  end

  @tag finding: "F02"
  test "F02 a pre-existing root is not withdrawn: it stays a conflict" do
    rt = runtime()
    {:ok, foreign} = Actors.start(rt, {:t, :c}, Node, 0)

    team =
      Topology.new!([
        [name: :p, callback: Node, input: 0],
        [name: :c, callback: Node, input: 0, owner: :p]
      ])

    assert {:error, report} = Topology.reconcile(rt, :t, team)
    assert report.conflicts == %{c: %{expected: {{:t, :p}, {:topology, :c}}, observed: :root}}
    assert Actors.whereis(rt, {:t, :c}) == foreign
  end

  @tag finding: "F03"
  test "F03 a restored cron entry that cannot be armed is kept, checkpointed and retried" do
    tab = :ets.new(:v1_f03, [:public])
    test = self()
    cron = {:cron, :digest, "0 8 * * *", "Europe/Madrid", {:digest, nil}}
    :ets.insert(tab, {{nil, :cal}, %{version: 1, data: test, calendar: [cron]}})

    next_fire = fn _, _ ->
      if :ets.member(tab, :ready) do
        send(test, :next_fire_ok)
        {:ok, 60_000}
      else
        {:error, :tz_temporarily_unavailable}
      end
    end

    rt = runtime(next_fire: next_fire, checkpoint_store: store(tab))
    {:ok, pid} = Actors.get_or_start(rt, :cal, Observer, test)

    assert_receive {:directive_failed, ^pid,
                    %{target: {:timer, :digest}, reason: :tz_temporarily_unavailable}},
                   1_000

    assert {:ok, %{timers: [:digest]}} = Actors.snapshot(rt, :cal)
    :ets.insert(tab, {:ready, true})
    # The first retry is due after one second.
    assert_receive :next_fire_ok, 2_500

    assert :ok = Actors.hibernate(rt, :cal)
    assert [{_, %{calendar: [^cron]}}] = :ets.lookup(tab, {nil, :cal})
  end

  @tag finding: "F03"
  test "F03 a retained cron entry is persisted in the next checkpoint" do
    tab = :ets.new(:v1_f03b, [:public])
    cron = {:cron, :digest, "0 8 * * *", "Europe/Madrid", {:digest, nil}}
    :ets.insert(tab, {{nil, :cal}, %{version: 1, data: self(), calendar: [cron]}})
    rt = runtime(next_fire: fn _, _ -> {:error, :unavailable} end, checkpoint_store: store(tab))
    {:ok, pid} = Actors.get_or_start(rt, :cal, Observer, self(), idle_timeout: 50)
    ref = Process.monitor(pid)
    assert_receive {:directive_failed, ^pid, %{target: {:timer, :digest}}}, 1_000
    assert_receive {:DOWN, ^ref, _, _, :normal}, 2_000
    assert [{_, %{calendar: [^cron]}}] = :ets.lookup(tab, {nil, :cal})
  end

  @tag finding: "F04"
  test "F04 Actors.stop in a crash gap retires the identity and returns :ok" do
    rt = runtime(jobs: true, timeout: 500)
    {:ok, old} = Actors.start(rt, :key, JobActor, self())
    :ok = Actors.dispatch(rt, :key, :work, "old-job")
    assert_receive {:working, worker}, 1_000
    Process.exit(old, :kill)
    owner = ownership(rt)

    assert eventually(fn ->
             match?(%{pid: nil}, :sys.get_state(owner).incarnations[{nil, :key}])
           end)

    assert :ok = Actors.stop(rt, :key)
    {:ok, _} = Actors.start(rt, :key, JobActor, self())
    send(worker, :complete)
    refute_receive :job_finished_applied, 300
  end

  @tag finding: "F05"
  test "F05 a {:parent, signal} relay is bound to the parent PID" do
    rt = runtime(timeout: 500)
    parent_id = {:p, System.unique_integer([:positive])}
    handler = telemetry([[:exagent, :actor, :signal]], parent_id)
    {:ok, _} = Actors.start(rt, parent_id, Observer, self())

    :ok =
      Actors.dispatch(rt, parent_id, :ops, [{:spawn, :c, :c, Observer, self(), :stop, :temporary}])

    child = Actors.whereis(rt, :c)
    task = Task.async(fn -> Actors.dispatch(rt, :c, :pending_parent, nil) end)
    assert_receive {:child_active, ^child}, 500
    :ok = Actors.stop(rt, parent_id)
    {:ok, new_parent} = Actors.start(rt, parent_id, Observer, self())
    send(child, :resume)
    Task.await(task)

    assert_receive {:telemetry, [:exagent, :actor, :signal], _, %{outcome: :parent_retired}}, 500
    refute_received {:sample, ^new_parent, :old_child}
    :telemetry.detach(handler)
  end

  @tag finding: "F06"
  test "F06 the started runtime's config is authoritative; a struct with addresses is enough" do
    tab = :ets.new(:v1_f06, [:public])
    :ets.insert(tab, {{nil, :reloaded}, %{version: 1, data: {:stored, 41}, calendar: []}})
    rt = runtime(max_resources: 0, max_directives_per_signal: 1, checkpoint_store: store(tab))

    reopened = %Actors{registry: rt.registry, supervisor: rt.supervisor}
    {:ok, _} = Actors.get_or_start(reopened, :reloaded, Node, :unused_seed)
    assert {:ok, %{data: {:stored, 41}}} = Actors.snapshot(reopened, :reloaded)

    # Budgets in the caller's struct do not count either.
    loose = %{rt | max_resources: :infinity, max_directives_per_signal: :infinity}
    {:ok, budgeted} = Actors.get_or_start(loose, :budgeted, Observer, self())

    :ok =
      Actors.dispatch(loose, :budgeted, :ops, [
        {:spawn, :child, :born, Node, 0, :stop, :temporary}
      ])

    assert_receive {:directive_failed, ^budgeted,
                    %{target: :batch, reason: {:capacity, :resources, 1}}},
                   500

    assert Actors.whereis(rt, :born) == nil

    assert_raise ArgumentError, fn ->
      Actors.get_or_start(
        %Actors{registry: Missing.Registry, supervisor: Missing.Sup},
        :x,
        Node,
        0
      )
    end
  end

  @tag finding: "F07"
  test "F07 a finite idle_timeout without a checkpoint store is rejected at every boundary" do
    rt = runtime()

    assert_raise ArgumentError, ~r/checkpoint_store/, fn ->
      Actors.get_or_start(rt, :nostore, Node, 0, idle_timeout: 20)
    end

    refute Actors.whereis(rt, :nostore)
    team = Topology.new!([[name: :a, callback: Node, input: 0, opts: [idle_timeout: 20]]])

    assert_raise ArgumentError, ~r/checkpoint_store/, fn ->
      Topology.reconcile(rt, :team, team)
    end

    refute Actors.whereis(rt, {:team, :a})

    assert_raise ArgumentError, ~r/checkpoint_store/, fn ->
      Bus.subscribe_actors(bus(), "x",
        runtime: rt,
        key: fn _ -> {:ok, :x} end,
        activation: {:get_or_start, Node, fn _ -> 0 end, [idle_timeout: 20]}
      )
    end

    tab = :ets.new(:v1_f07, [:public])
    stored = runtime(checkpoint_store: store(tab))
    assert {:ok, _} = Actors.get_or_start(stored, :sleepy, Node, 0, idle_timeout: 20)
  end

  @tag finding: "F08"
  test "F08 the topology store keeps no empty entries and an empty topology forgets the team" do
    rt = runtime()
    store = GenServer.whereis({:via, Registry, {rt.registry, :topology_store}})
    lazy = Topology.new!([[name: :lazy, callback: Node, input: 0, activation: :lazy]])

    for i <- 1..5 do
      {:ok, %{applied_revision: nil}} = Topology.ensure_node(rt, {:ephemeral, i}, lazy, :lazy)
      :ok = Actors.stop(rt, {{:ephemeral, i}, :lazy})
    end

    assert :sys.get_state(store).teams == %{}

    one = Topology.new!([[name: :a, callback: Node, input: 0]])
    assert {:ok, %{applied_revision: 1}} = Topology.reconcile(rt, :team, one)
    assert map_size(:sys.get_state(store).teams) == 1

    assert {:ok, %{applied_revision: nil}} =
             Topology.reconcile(rt, :team, Topology.new!([], revision: 2), expected_revision: 1)

    assert Actors.whereis(rt, {:team, :a}) == nil
    assert :sys.get_state(store).teams == %{}

    assert {:error, {:conflict, %{reason: :stale_revision}}} =
             Topology.reconcile(rt, :team, one, expected_revision: 1)

    assert {:ok, _} = Topology.reconcile(rt, :team, one, expected_revision: nil)
  end

  @tag finding: "F09"
  test "F09 start failures are normalized without the seed or a stacktrace" do
    rt = runtime()
    secret = %{api_key: "SYNTHETIC-SECRET"}

    for {seed, error} <- [
          {secret, FunctionClauseError},
          {{:throw, secret}, :throw},
          {{:exit, secret}, :exit},
          {{:badarg, secret}, ArgumentError}
        ] do
      expected = {:error, {:start_failed, %{callback: Strict, error: error}}}
      assert Actors.start(rt, {:start, error}, Strict, seed) == expected
      assert Actors.get_or_start(rt, {:get_or_start, error}, Strict, seed) == expected
    end

    bus = bus()

    {:ok, _} =
      Bus.subscribe_actors(bus, "order",
        runtime: rt,
        key: fn _ -> {:ok, :order} end,
        activation: {:get_or_start, Strict, fn _ -> secret end, []}
      )

    assert {:ok, %{deliveries: [%{status: status}]}} = Bus.publish(bus, Signal.new!("order"))
    assert status == {:error, {:start_failed, %{callback: Strict, error: FunctionClauseError}}}

    {:ok, parent} = Actors.start(rt, :parent, Observer, self())

    :ok =
      Actors.dispatch(rt, :parent, :ops, [{:spawn, :kid, :kid, Strict, secret, :stop, :temporary}])

    assert_receive {:directive_failed, ^parent, %{target: {:child, :kid}, reason: reason}}, 500
    assert reason == {:start_failed, %{callback: Strict, error: FunctionClauseError}}
  end

  @tag finding: "F10"
  test "F10 a slow init/1 may leave an independent activation unconfirmed but never orphaned" do
    rt = runtime(timeout: 150)
    test = self()

    slow =
      Task.async(fn -> Actors.get_or_start(rt, :slow, Observer, {:pause_init, test}, []) end)

    assert_receive {:init_in_progress, initializing}, 1_000

    independent =
      try do
        Actors.get_or_start(rt, :independent, Observer, test, [])
      after
        send(initializing, :resume)
        Task.await(slow)
      end

    assert match?({:ok, _}, independent) or independent == {:error, :activation_unconfirmed}

    # The 150 ms runtime timeout can also lapse under a loaded full suite:
    # the oracle is that the key converges to one live actor, not a deadline.
    assert eventually(
             fn ->
               match?({:ok, _}, Actors.get_or_start(rt, :independent, Observer, test, []))
             end,
             2_000
           )

    assert {:ok, pid} = Actors.get_or_start(rt, :independent, Observer, test, [])
    assert Actors.whereis(rt, :independent) == pid
    assert {:ok, _} = Actors.snapshot(rt, :independent)
  end

  @tag finding: "F11"
  test "F11 a lost job watcher reports an unconfirmed result to the actor and telemetry" do
    rt = runtime(jobs: true, timeout: 500)
    id = {:victim, System.unique_integer([:positive])}
    handler = telemetry([[:exagent, :actor, :job_stop]], id)
    {:ok, actor} = Actors.start(rt, id, JobActor, self())
    :ok = Actors.dispatch(rt, id, :work, "watch-#{elem(id, 1)}")
    assert_receive {:working, work}, 1_000
    owner = ownership(rt)
    [watcher] = Map.values(:sys.get_state(owner).incarnations[{nil, id}].jobs)
    Process.exit(watcher.watcher, :kill)

    job_id = "watch-#{elem(id, 1)}"

    assert_receive {:directive_failed, ^actor,
                    %{target: {:job, :work}, reason: {:result_unconfirmed, ^job_id}}},
                   1_000

    assert_receive {:telemetry, [:exagent, :actor, :job_stop], _, %{outcome: :unconfirmed}}, 500
    send(work, :complete)
    refute_receive :job_finished_applied, 200
    :telemetry.detach(handler)
  end

  @tag finding: "F12"
  test "F12 an explicit hibernate handles the actor's queued :directive_failed before saving" do
    rt = runtime(max_directives_per_signal: 1)
    {:ok, actor} = Actors.start(rt, :budget, Observer, self())
    :sys.suspend(actor)

    ops =
      Task.async(fn ->
        Actors.dispatch(rt, :budget, :ops, [{:cancel_timer, :a}, {:cancel_timer, :b}])
      end)

    assert eventually(fn -> queued?(actor, &match?({:ingress, _, _, _, _, _, _, _}, &1)) end)
    test = self()

    sleep =
      Task.async(fn ->
        Actors.hibernate(rt, :budget, fn _ ->
          send(test, :saving)
          :ok
        end)
      end)

    assert eventually(fn ->
             queued?(actor, &match?({:"$gen_call", _, {:hibernate, _, _}}, &1))
           end)

    :sys.resume(actor)
    assert :ok = Task.await(ops)
    assert :ok = Task.await(sleep)
    assert_received {:directive_failed, ^actor, %{target: :batch}}
    assert_received :saving
  end

  @tag finding: "F13"
  test "F13 topology adoption is bounded by :max_resources only" do
    rt = runtime(max_directives_per_signal: 0)

    team =
      Topology.new!([
        [name: :p, callback: Node, input: 0],
        [name: :c, callback: Node, input: 0, owner: :p]
      ])

    assert {:ok, _} = Topology.reconcile(rt, :zero, team)
  end

  @tag finding: "F14"
  test "F14 a root recovered from its seed receives :recovered instead of :started" do
    rt = runtime(next_fire: fn _, _ -> {:ok, 60_000} end)
    {:ok, pid} = Actors.get_or_start(rt, :digest, Digest, self(), restart: :transient)
    assert_receive {:started, ^pid, nil}, 500
    Process.exit(pid, :kill)
    assert_receive {:recovered, recovered, %{from: :input}}, 1_000
    assert recovered != pid
    refute_received {:started, ^recovered, _}
    assert {:ok, %{timers: [:digest]}} = Actors.snapshot(rt, :digest)
  end

  @tag finding: "F15"
  test "F15 two actors publishing to each other with the directive both receive" do
    rt = runtime()
    bus = bus()

    for peer <- [:a, :b] do
      {:ok, _} =
        Bus.subscribe_actors(bus, "to.#{peer}", runtime: rt, key: fn _ -> {:ok, peer} end)
    end

    {:ok, a} = Actors.start(rt, :a, Publisher, %{observer: self(), bus: bus, peer: :b})
    {:ok, b} = Actors.start(rt, :b, Publisher, %{observer: self(), bus: bus, peer: :a})
    tasks = for id <- [:a, :b], do: Task.async(fn -> Actors.dispatch(rt, id, :go, nil) end)
    assert [:ok, :ok] = Enum.map(tasks, &Task.await/1)

    assert_receive {:applied, ^a, "to.a"}, 1_000
    assert_receive {:applied, ^b, "to.b"}, 1_000
    assert_receive {:published, ^a, :out, [:accepted]}, 1_000
    assert_receive {:published, ^b, :out, [:accepted]}, 1_000

    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, _, _, _}
    :ok = Actors.dispatch(rt, :a, :publish_raw, {:publish, :lost, dead, Signal.new!("x")})

    assert_receive {:directive_failed, ^a, %{target: {:publish, :lost}, reason: :not_running}},
                   1_000

    :ok = Actors.dispatch(rt, :a, :publish_raw, {:publish, :bad, bus, :not_a_signal})

    assert_receive {:directive_failed, ^a, %{target: {:publish, :bad}, reason: :invalid_publish}},
                   500
  end

  @tag finding: "F15"
  test "F15 a publish directive counts in max_directives_per_signal" do
    rt = runtime(max_directives_per_signal: 1)
    bus = bus()
    {:ok, a} = Actors.start(rt, :a, Publisher, %{observer: self(), bus: bus, peer: :b})
    directive = {:publish, :one, bus, Signal.new!("x")}
    :ok = Actors.dispatch(rt, :a, :publish_raw, directive)
    assert_receive {:published, ^a, :one, []}, 1_000

    {:ok, n} = Actors.start(rt, :n, Observer, self())
    :ok = Actors.dispatch(rt, :n, :ops, [directive, directive])
    assert_receive {:directive_failed, ^n, %{target: :batch}}, 500
  end

  @tag finding: "F16"
  test "F16 an attach that races the idle timer is served and cancels the idle" do
    tab = :ets.new(:v1_f16, [:public])
    rt = runtime(timeout: 300, checkpoint_store: store(tab))
    {:ok, pid} = Actors.get_or_start(rt, :room, Node, 0, idle_timeout: 50)
    :sys.suspend(pid)
    assert eventually(fn -> queued?(pid, &match?({:timeout, _, :actor_idle}, &1)) end)
    test = self()
    started = System.monotonic_time(:millisecond)

    task =
      Task.async(fn ->
        Actors.get_or_start(rt, :room, Node, 0, idle_timeout: 50, attach: test)
      end)

    assert eventually(fn -> queued?(pid, &match?({:activation_attach, _, _, _}, &1)) end)
    :sys.resume(pid)
    assert {:ok, ^pid, _attachment} = Task.await(task)
    assert System.monotonic_time(:millisecond) - started < 300
    Process.sleep(100)
    assert Process.alive?(pid)
  end

  @tag finding: "F18"
  test "F18 Signal.time is UTC, explicit route ids are kept and envelopes are validated" do
    madrid = DateTime.shift_zone!(~U[2026-01-01 12:00:00Z], "Europe/Madrid", Tz.TimeZoneDatabase)
    signal = Signal.new!("x", %{}, time: madrid)
    assert signal.time == ~U[2026-01-01 12:00:00Z]
    assert signal.time.time_zone == "Etc/UTC"

    router = Router.new!([{"x", :t, id: false}])
    assert {:ok, removed} = Router.remove(router, false)
    assert Router.size(removed) == 0

    assert_raise ArgumentError, ~r/correlation_id/, fn ->
      Signal.child(Signal.new!("x"), "y", %{}, correlation_id: false)
    end

    parent = Signal.new!("x", %{}, correlation_id: "c-1")
    assert {:ok, %{correlation_id: "c-1"}} = Signal.child(parent, "y", %{}, correlation_id: nil)

    bus = bus()

    for invalid <- [
          %{signal | time: madrid},
          %{signal | id: ""},
          %{signal | correlation_id: false}
        ] do
      assert_raise ArgumentError, fn -> Bus.publish(bus, invalid) end
    end
  end
end

defmodule ExAgent.ActorsV1RegressionsSyncTest do
  # Suspends the global ExAgent.TaskSupervisor, so it must not run beside async tests.
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.{Bus, Signal}

  @tag finding: "F17"
  test "F17 the publish deadline starts when the preparation task starts" do
    bus =
      start_supervised!(
        {Bus, name: Module.concat(__MODULE__, "Bus#{System.unique_integer([:positive])}")}
      )

    {:ok, _} = Bus.subscribe(bus, "timed", pid: self(), where: fn _ -> true end)
    supervisor = Process.whereis(ExAgent.TaskSupervisor)
    :sys.suspend(supervisor)

    task =
      try do
        task = Task.async(fn -> Bus.publish(bus, Signal.new!("timed"), timeout: 30) end)
        Process.sleep(150)
        task
      after
        :sys.resume(supervisor)
      end

    resumed = System.monotonic_time(:millisecond)
    assert {:ok, %{deliveries: [_]}} = Task.await(task)
    assert System.monotonic_time(:millisecond) - resumed < 100
  end
end
