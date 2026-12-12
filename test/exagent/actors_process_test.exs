defmodule ExAgent.ActorsProcessTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Coordination.Actors, Jobs, Tool}
  @moduletag :capture_log

  defmodule Owner do
    @behaviour ExAgent.Coordination.Actor
    @impl true
    def init(seed), do: seed
    @impl true
    def handle_signal(:batch, directives, data), do: {data, directives}

    def handle_signal(type, payload, data) do
      send(data, {type, payload})
      {data, []}
    end
  end

  defmodule Subscriber do
    use GenServer
    def start_link(arg), do: GenServer.start_link(__MODULE__, arg)
    @impl true
    def init(:bad), do: raise(ArgumentError, "private settings")

    def init({observer, handle}) do
      Registry.register(ExAgent.ActorsProcessTest.PubSub, :feed, nil)
      send(observer, {:subscribed, self(), handle})
      {:ok, handle}
    end

    @impl true
    def handle_info({:broadcast, value}, handle) do
      Actors.relay(handle, {:sample, value})
      {:noreply, handle}
    end
  end

  defmodule Immediate do
    def ignore, do: :ignore
    def raise_on_start, do: raise(RuntimeError, "private args")
    def throw_on_start, do: throw({:ok, self(), :private})

    def start_link(observer) do
      pid = spawn_link(fn -> exit({:done, 7}) end)
      monitor = Process.monitor(pid)

      receive do
        {:DOWN, ^monitor, _, ^pid, _} -> send(observer, {:already_exited, pid})
      end

      {:ok, pid}
    end
  end

  defmodule Cleanup do
    @behaviour ExAgent.Coordination.Actor
    def init(observer), do: observer
    def handle_signal(:batch, directives, observer), do: {observer, directives}
    def handle_signal(_, _, observer), do: {observer, []}

    def terminate(_, observer) do
      live =
        for {pid, _} <- Registry.lookup(ExAgent.ActorsProcessTest.PubSub, :feed),
            Process.alive?(pid),
            do: pid

      send(observer, {:cleanup, live})
    end
  end

  defmodule Recover do
    @behaviour ExAgent.Coordination.Actor
    def init(config), do: config

    def handle_signal(type, _, %{topic: topic} = config) when type in [:started, :recovered] do
      [{observer, _}] = Registry.lookup(ExAgent.ActorsProcessTest.PubSub, :observer)
      {config, [{:spawn_process, topic, fn handle -> {Subscriber, {observer, handle}} end}]}
    end

    def handle_signal(_, _, config), do: {config, []}
  end

  defmodule Heartbeat do
    @behaviour ExAgent.Coordination.Actor
    @impl true
    def init(period), do: period
    @impl true
    def handle_signal(:started, _, ms), do: {ms, [{:repeat, :clock, ms, {:tick, nil}}]}
    def handle_signal(:tick, _, ms), do: {ms, [{:parent, {:beat, :alive}}]}
    def handle_signal(_, _, ms), do: {ms, []}
  end

  defmodule Poll do
    @behaviour ExAgent.Coordination.Actor
    @impl true
    def init(input), do: input
    @impl true
    def handle_signal(:started, _, s), do: {s, [{:repeat, :clock, s.ms, {:tick, nil}}]}
    def handle_signal(:tick, _, s), do: {s, [{:job, :poll, "poll", s.read, []}]}

    def handle_signal(:job_finished, %{tag: :poll, job: job}, s),
      do: {s, [{:parent, {:sample, job.result}}]}

    def handle_signal(_, _, s), do: {s, []}
  end

  defp runtime(opts \\ []) do
    observer = self()

    store = %{
      load: fn _ -> :not_found end,
      save: fn key, cp ->
        send(observer, {:saved, key, cp})
        :ok
      end
    }

    rt =
      struct!(
        %Actors{
          registry: __MODULE__.Registry,
          supervisor: __MODULE__.Supervisor,
          jobs: __MODULE__.Jobs,
          checkpoint_store: store
        },
        opts
      )

    start_supervised!({Jobs, name: rt.jobs})
    start_supervised!({Registry, name: __MODULE__.PubSub, keys: :duplicate})
    start_supervised!({Actors, rt})
    rt
  end

  defp subscribe(rt, tag \\ :feed) do
    observer = self()

    {:ok, _} =
      Actors.call(rt, :owner, :batch, [
        {:spawn_process, tag, fn handle -> {Subscriber, {observer, handle}} end}
      ])

    assert_receive {:subscribed, pid, handle}, 1000
    {pid, handle}
  end

  for mode <- [:stop, :directive, :hibernate, :idle, :shutdown, :kill] do
    @mode mode
    test "owned process is reaped on #{mode}" do
      rt = runtime()

      opts =
        if @mode == :idle, do: [idle_timeout: 20, attach: self()], else: [restart: :transient]

      started = Actors.get_or_start(rt, :owner, Owner, self(), opts)
      actor = elem(started, 1)
      actor_ref = Process.monitor(actor)
      before = Process.list()
      {pid, _} = subscribe(rt)
      ref = Process.monitor(pid)
      assert pid not in before

      stop_owner(@mode, rt, actor, started)
      assert_receive {:DOWN, ^actor_ref, _, ^actor, _}, 1500
      assert_receive {:DOWN, ^ref, _, ^pid, _}, 1500
      refute pid in Process.list()
    end
  end

  defp stop_owner(:stop, rt, _, _), do: assert(:ok == Actors.stop(rt, :owner))
  defp stop_owner(:directive, rt, _, _), do: Actors.call(rt, :owner, :batch, [{:stop, :done}])
  defp stop_owner(:hibernate, rt, _, _), do: assert(:ok == Actors.hibernate(rt, :owner))
  defp stop_owner(:idle, rt, _, {:ok, _, link}), do: Actors.detach(rt, link)
  defp stop_owner(:shutdown, rt, _, _), do: stop_supervised!(rt.supervisor)
  defp stop_owner(:kill, _, actor, _), do: Process.exit(actor, :kill)

  test "PubSub recipe preserves its subscription after invalid replacement and fences old handles" do
    rt = runtime(max_resources: 1)
    {:ok, owner} = Actors.start(rt, :owner, Owner, self())
    {old, handle} = subscribe(rt)
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:spawn_process, :feed, {Subscriber, :bad}}])

    assert_receive {:directive_failed,
                    %{
                      target: {:process, :feed},
                      reason: {:start_failed, %{callback: Subscriber, error: ArgumentError}}
                    }}

    assert Actors.whereis(rt, :owner) == owner
    [{^old, nil}] = Registry.lookup(__MODULE__.PubSub, :feed)

    Registry.dispatch(__MODULE__.PubSub, :feed, fn entries ->
      for {pid, _} <- entries, do: send(pid, {:broadcast, 42})
    end)

    assert_receive {:sample, 42}
    {new, current} = subscribe(rt)
    refute Process.alive?(old)
    assert {:error, :source_retired} = Actors.relay(handle, {:sample, :old})
    assert :ok = Actors.relay(current, {:sample, :new})
    assert_receive {:sample, :new}
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:stop_child, :feed}])
    refute Process.alive?(new)
    assert {:error, :source_retired} = Actors.relay(current, {:sample, :old})
    refute_received {:sample, :old}
  end

  test "old handle cannot enter a replacement after a crash or a fresh activation" do
    rt = runtime()
    {:ok, owner} = Actors.get_or_start(rt, :owner, Owner, self(), restart: :transient)
    {_, handle} = subscribe(rt)
    Process.exit(owner, :kill)
    assert_receive {:recovered, %{from: :input}}, 1000
    assert {:error, :source_retired} = Actors.relay(handle, {:sample, :late})
    {_, handle2} = subscribe(rt)
    :ok = Actors.stop(rt, :owner)
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    assert {:error, :source_retired} = Actors.relay(handle2, {:sample, :late})
    refute_received {:sample, :late}
  end

  test "exit arrives once with the reason, without restart or private telemetry" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    handler = make_ref()

    :ok =
      :telemetry.attach(handler, [:exagent, :actor, :process_exit], &__MODULE__.observe/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)
    {pid, _} = subscribe(rt)
    reason = {:transport_error, "private"}
    GenServer.stop(pid, reason)
    assert_receive {:process_exit, %{tag: :feed, reason: ^reason}}
    assert_receive {:metric, %{count: 1}, meta}
    assert meta == %{actor_id: :owner, partition: nil, reason_class: :tuple}
    {:ok, %{resources: resources}} = Actors.snapshot(rt, :owner)
    assert resources == %{}
    refute_received {:process_exit, _}
    refute_received {:subscribed, _, _}
  end

  test "a child that exits inside its start function preserves its actual exit reason" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    spec = %{id: :short, start: {Immediate, :start_link, [self()]}}
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:spawn_process, :short, spec}])
    assert_receive {:already_exited, _}
    assert_receive {:process_exit, %{tag: :short, reason: {:done, 7}}}
    refute_received {:process_exit, _}
  end

  test "an ignored start, a raised start MFA and a malformed child spec all report failure" do
    rt = runtime()
    {:ok, owner} = Actors.start(rt, :owner, Owner, self())

    for {fun, error} <- [ignore: :exit, raise_on_start: RuntimeError, throw_on_start: :throw] do
      spec = %{id: :raw, start: {Immediate, fun, []}}
      {:ok, _} = Actors.call(rt, :owner, :batch, [{:spawn_process, :raw, spec}])

      assert_receive {:directive_failed,
                      %{
                        target: {:process, :raw},
                        reason: {:start_failed, %{callback: Immediate, error: ^error}}
                      }}
    end

    {:ok, _} = Actors.call(rt, :owner, :batch, [{:spawn_process, :raw, %{}}])
    assert_receive {:directive_failed, %{reason: :invalid_child_spec}}
    assert Process.alive?(owner)
  end

  test "a failed checkpoint leaves the process and its handle active" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    {pid, handle} = subscribe(rt)
    test = self()

    assert {:error, :offline} =
             Actors.hibernate(rt, :owner, fn cp ->
               send(test, {:checkpoint, cp, Process.alive?(pid)})
               {:error, :offline}
             end)

    assert_receive {:checkpoint, %{version: 1, data: ^test, calendar: []} = cp, true}
    assert map_size(cp) == 3
    assert :ok = Actors.relay(handle, {:sample, :retained})
    assert_receive {:sample, :retained}
  end

  test "thaw re-arms a new process and relay generation from portable configuration" do
    rt = runtime()
    Registry.register(__MODULE__.PubSub, :observer, nil)
    config = %{topic: :feed}
    {:ok, _} = Actors.start(rt, :owner, Recover, config)
    assert_receive {:subscribed, original, old_handle}
    :ok = Actors.hibernate(rt, :owner)
    assert_receive {:saved, {nil, :owner}, cp}
    assert cp == %{version: 1, data: config, calendar: []}
    {:ok, _} = Actors.thaw(rt, :owner, Recover, cp)
    assert_receive {:subscribed, replacement, new_handle}
    refute original == replacement
    refute Process.alive?(original)
    assert {:error, :source_retired} = Actors.relay(old_handle, {:sample, :retired})
    assert :ok = Actors.relay(new_handle, {:sample, :current})
  end

  test "the shutdown checkpoint sees the live child and terminate sees its retirement" do
    observer = self()

    store = %{
      load: fn _ -> :not_found end,
      save: fn _, cp ->
        send(observer, {:saving, Registry.lookup(__MODULE__.PubSub, :feed), cp})
        :ok
      end
    }

    rt = runtime(checkpoint_store: store)
    {:ok, _} = Actors.get_or_start(rt, :owner, Cleanup, self(), restart: :transient)
    {child, _} = subscribe(rt)
    stop_supervised!(rt.supervisor)
    assert_receive {:saving, [{^child, nil}], %{data: ^observer, calendar: []}}
    assert_receive {:cleanup, []}
    refute Process.alive?(child)
  end

  test "runtime shutdown awaits the process subtree when a blocked checkpoint exhausts the actor budget" do
    store = %{load: fn _ -> :not_found end, save: fn _, _ -> Process.sleep(:infinity) end}
    rt = runtime(timeout: 150, checkpoint_store: store)
    {:ok, actor} = Actors.get_or_start(rt, :owner, Owner, self(), restart: :transient)
    before = Process.list()
    {child, _} = subscribe(rt)
    {:dictionary, dict} = Process.info(child, :dictionary)
    [private | _] = dict[:"$ancestors"]
    refute private in before
    stop_supervised!(rt.supervisor)
    after_stop = Process.list()
    assert Enum.all?([actor, private, child], &(&1 not in after_stop))
  end

  def observe(_, measurements, meta, caller), do: send(caller, {:metric, measurements, meta})

  test "processes consume resource and batch budgets before starting" do
    rt = runtime(max_resources: 1, max_directives_per_signal: 1)
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    {pid, _} = subscribe(rt)
    directive = {:spawn_process, :second, {Subscriber, :bad}}
    {:ok, _} = Actors.call(rt, :owner, :batch, [directive])
    assert_receive {:directive_failed, %{reason: {:capacity, :resources, 2}}}
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:stop_child, :feed}, directive])
    assert_receive {:directive_failed, %{reason: {:capacity, :directives, 2}}}
    assert Process.alive?(pid)
  end

  test "heartbeat recipe relays repeated ticks to its parent" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:start_source, :pulse, :pulse, Heartbeat, 10}])
    assert_receive {:beat, :alive}
    assert_receive {:beat, :alive}
  end

  test "poll recipe runs the read in a job and relays its result" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    opts = %{ms: 10, read: fn -> "fresh" end}
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:start_source, :poll, :poll, Poll, opts}])
    assert_receive {:sample, "fresh"}, 1000
  end

  test "stop cancels the exact blocked model job and preserves a host-owned job" do
    rt = runtime()
    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    caller = self()

    block = fn label ->
      send(caller, {label, self()})
      receive do: (:finish -> "ok")
    end

    model = %ExAgent.Models.Test{script: [fn _, _ -> block.(:model) end]}

    run = fn ->
      send(caller, {:runner, self()})
      ExAgent.run(ExAgent.new(model: model), "hello")
    end

    {:ok, host} = Jobs.start(rt.jobs, "shared", fn -> block.(:host) end)
    assert_receive {:host, shared}
    before = Process.list()
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:job, :prompt, "prompt", run, [id: "own"]}])
    assert_receive {:runner, runner}
    assert_receive {:model, reader}, 1000
    refs = Enum.map([runner, reader], &Process.monitor/1)
    waiter = Task.async(fn -> Jobs.wait(rt.jobs, "own", 5000) end)

    assert Enum.any?(1..100, fn _ ->
             if :sys.get_state(rt.jobs).waiters["own"] do
               true
             else
               Process.sleep(2)
               false
             end
           end)

    assert :ok = Actors.stop(rt, :owner)
    for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 1000)
    assert [runner, reader] -- before == [runner, reader]
    assert Enum.all?([runner, reader], &(&1 not in Process.list()))

    assert {:ok,
            %{
              status: :cancelled,
              diagnostic: %{type: "actor_stopped", effect: :unknown},
              usage: nil,
              usage_status: :unknown,
              cost_status: :unknown
            }} = Task.await(waiter)

    send(shared, :finish)
    assert {:ok, %{status: :succeeded}} = Jobs.wait(rt.jobs, host.id, 1000)
  end

  test "a stopped tool write stays unknown and is not replayed" do
    rt = runtime()
    observer = self()
    counter = :atomics.new(1, [])

    tool =
      Tool.new(
        name: "write",
        description: "Write once.",
        takes_ctx: false,
        call: fn _ ->
          :atomics.add(counter, 1, 1)
          send(observer, {:written, self()})
          Process.sleep(:infinity)
        end
      )

    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    work = fn -> Tool.execute(tool, %{}) end
    {:ok, _} = Actors.call(rt, :owner, :batch, [{:job, :write, "write", work, [id: "write"]}])
    assert_receive {:written, pid}, 1000
    ref = Process.monitor(pid)
    :ok = Actors.stop(rt, :owner)
    assert_receive {:DOWN, ^ref, _, ^pid, _}, 1000

    assert {:ok, %{diagnostic: %{effect: :unknown}, usage_status: :unknown}} =
             Jobs.wait(rt.jobs, "write", 1000)

    {:ok, _} = Actors.start(rt, :owner, Owner, self())
    assert :atomics.get(counter, 1) == 1
  end

  test "retirement fences an unconfirmed submission before its function can start" do
    rt = runtime(timeout: 100)
    test = self()
    {:ok, _} = Actors.start(rt, :owner, Owner, test)
    jobs = Process.whereis(rt.jobs)
    :sys.suspend(jobs)

    try do
      Actors.call(rt, :owner, :batch, [
        {:job, :work, "late", fn -> send(test, :unexpected_work) end, [id: "late"]}
      ])

      assert_receive {:directive_failed, %{reason: {:delivery_unconfirmed, "late"}}}, 1000
      assert :ok = Actors.stop(rt, :owner)
    after
      :sys.resume(jobs)
    end

    assert {:ok, %{status: :cancelled, diagnostic: %{type: "actor_stopped"}}} =
             Jobs.wait(jobs, "late", 1000)

    refute_received :unexpected_work
  end

  test "runtime shutdown cancels enrolled work retained through a crash gap" do
    rt = runtime()
    test = self()
    {:ok, actor} = Actors.start(rt, :owner, Owner, test)

    work = fn ->
      send(test, {:working, self()})
      Process.sleep(:infinity)
    end

    {:ok, _} = Actors.call(rt, :owner, :batch, [{:job, :work, "gap", work, [id: "gap"]}])
    assert_receive {:working, pid}
    ref = Process.monitor(actor)
    Process.exit(actor, :kill)
    assert_receive {:DOWN, ^ref, _, ^actor, _}
    assert Process.alive?(pid)
    stop_supervised!(rt.supervisor)
    refute Process.alive?(pid)
    assert {:ok, %{status: :cancelled}} = Jobs.wait(rt.jobs, "gap", 1000)
  end
end
