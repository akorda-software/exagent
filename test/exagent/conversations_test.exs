defmodule ExAgent.ConversationsTest do
  use ExUnit.Case, async: true
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]
  alias ExAgent.{Conversations, Event, PubSub, Runtime, Server}
  alias ExAgent.Models.Test
  @name __MODULE__.Chats
  @key {"lifecycle", "chat"}
  @activation_event [:exagent, :conversations, :activation]

  defmodule SlowStore do
    def load_agent_snapshot(owner, _id) do
      ref = Process.monitor(owner)
      send(owner, {:restoring, self()})

      receive do
        :fail -> {:error, :offline}
        :missing -> {:error, :not_found}
        {:DOWN, ^ref, :process, ^owner, _} -> {:error, :offline}
      end
    end
  end

  defmodule EvictedStub do
    use GenServer
    def init(:ok), do: {:ok, nil}
    def handle_info(:evict, state), do: {:stop, {:shutdown, :idle}, state}
    def handle_call(:ping, _from, state), do: {:reply, :pong, state}
  end

  defmodule SlowLookup do
    @behaviour ExAgent.Conversations.Registry
    alias ExAgent.Conversations.LocalRegistry

    @impl true
    defdelegate child_specs(name, opts), to: LocalRegistry
    @impl true
    defdelegate via(name, key), to: LocalRegistry
    @impl true
    defdelegate scope(), to: LocalRegistry

    @impl true
    def whereis(name, key) do
      case Registry.meta(Conversations.registry_name(name), :stop_lookup) do
        {:ok, {observer, owner}} ->
          send(observer, {:lookup_started, self()})

          receive do
            :resolve -> owner
          end

        :error ->
          LocalRegistry.whereis(name, key)
      end
    end
  end

  def options(_key, model), do: [agent: ExAgent.new(model: model), pubsub: :local, store: :ets]

  test "manager options are validated in the caller before any child is started" do
    factory = fn _ -> flunk("must not invoke the factory") end

    assert_raise ArgumentError, ~r/missing required Conversations options: \[:name\]/, fn ->
      Conversations.start_link(server: factory)
    end

    assert_raise ArgumentError, ~r/missing required Conversations options: \[:server\]/, fn ->
      Conversations.start_link(name: @name)
    end

    for {key, opts} <- [
          {:name, [name: self(), server: factory]},
          {:server, [name: @name, server: fn -> :invalid end]},
          {:partitions, [name: @name, server: factory, partitions: 0]},
          {:max_activations, [name: @name, server: factory, max_activations: 1025]},
          {:max_activation_waiters, [name: @name, server: factory, max_activation_waiters: 0]},
          {:factory_timeout, [name: @name, server: factory, factory_timeout: :infinity]}
        ] do
      assert_raise ArgumentError, ~r/invalid Conversations option #{inspect(key)}/, fn ->
        Conversations.start_link(opts)
      end

      assert_raise ArgumentError, ~r/invalid Conversations option #{inspect(key)}/, fn ->
        Conversations.child_spec(opts)
      end
    end

    assert_raise ArgumentError, ~r/missing required Conversations options/, fn ->
      Conversations.child_spec([])
    end

    assert Process.whereis(@name) == nil
  end

  test "stop returns unavailable when lookup times out before finding an owner", context do
    key = manager(context, %Test{}, registry: {SlowLookup, []})
    assert {:ok, owner} = Conversations.ensure(@name, key)
    registry = Conversations.registry_name(@name)
    :ok = Registry.put_meta(registry, :stop_lookup, {self(), owner})

    assert_raise ArgumentError, ~r/call timeout/, fn ->
      Conversations.stop(@name, key, timeout: -1)
    end

    refute_received {:lookup_started, _}

    caller = Task.async(fn -> Conversations.stop(@name, key, timeout: 100) end)
    assert_receive {:lookup_started, lookup}, 1_000
    monitor = Process.monitor(lookup)
    assert {:error, :unavailable} = Task.await(caller, 1_000)
    assert_receive {:DOWN, ^monitor, :process, ^lookup, _}
    assert {:ok, _} = Server.health(owner)
  end

  test "stop may finish after its dispatched request exceeded the wait", context do
    key = manager(context, %Test{})
    assert {:ok, owner} = Conversations.ensure(@name, key)
    observer = self()
    monitor = Process.monitor(owner)
    reason = {:shutdown, :timed_stop}

    block =
      Task.async(fn ->
        :sys.replace_state(owner, fn state ->
          send(observer, {:stopping_blocked, self()})

          receive do
            :release -> state
          end
        end)
      end)

    assert_receive {:stopping_blocked, ^owner}

    try do
      caller = Task.async(fn -> Conversations.stop(@name, key, reason: reason, timeout: 50) end)
      assert {:ok, {:error, :result_unconfirmed}} = Task.yield(caller, 1_000)
    after
      send(owner, :release)
    end

    Task.await(block)
    assert_receive {:DOWN, ^monitor, :process, ^owner, ^reason}
  end

  for {operation, timeout_reason} <- [ensure: :result_unconfirmed, call: :unavailable] do
    test "#{operation} bounds a blocked registry lookup and cleans up the lookup process",
         context do
      parent = self()

      key =
        manager(context, %Test{},
          registry: {SlowLookup, []},
          server: fn key ->
            send(parent, :factory_invoked)
            options(key, %Test{})
          end
        )

      :ok = Registry.put_meta(Conversations.registry_name(@name), :stop_lookup, {parent, nil})

      caller =
        Task.async(fn ->
          case unquote(operation) do
            :ensure ->
              Conversations.ensure(@name, key, timeout: 100)

            :call ->
              Conversations.call(@name, key, fn _ -> flunk("callback was dispatched") end,
                timeout: 100
              )
          end
        end)

      assert_receive {:lookup_started, lookup}, 1_000
      monitor = Process.monitor(lookup)
      assert {:ok, {:error, unquote(timeout_reason)}} = Task.yield(caller, 1_000)
      assert_receive {:DOWN, ^monitor, :process, ^lookup, _}
      refute_received :factory_invoked
    end
  end

  test "a zero timeout can use a ready local owner", context do
    key = manager(context, %Test{})

    assert {:error, :result_unconfirmed} = Conversations.ensure(@name, key, timeout: 0)
    assert Conversations.whereis(@name, key) == nil
    assert {:ok, owner} = Conversations.ensure(@name, key)
    assert {:ok, ^owner} = Conversations.ensure(@name, key, timeout: 0)
    assert ^owner = Conversations.call(@name, key, &Function.identity/1, timeout: 0)
  end

  test "attachment receipts distinguish an absent owner from a lost reply" do
    for command <- [&Server.attach/2, &Server.detach/2] do
      viewer = self()

      {owner, ref} =
        spawn_monitor(fn ->
          receive do
            {:"$gen_call", _, {_, ^viewer}} -> exit(:noproc)
          end
        end)

      assert {:error, :result_unconfirmed} = command.(owner, viewer)
      assert_receive {:DOWN, ^ref, :process, ^owner, :noproc}

      for address <- [owner, __MODULE__.Absent, {:via, Registry, {__MODULE__.Absent, :server}}] do
        assert {:error, :unavailable} = command.(address, viewer)
      end
    end
  end

  test "mount gets a receipt for a delayed attachment and does not resend", context do
    key = manager(context, %Test{})
    {:ok, owner} = Conversations.ensure(@name, key)
    :sys.suspend(owner)
    viewer = self()

    try do
      assert {:error, :result_unconfirmed} =
               Conversations.call(@name, key, fn pid ->
                 send(viewer, {:attach, pid})
                 with :ok <- Server.attach(pid, viewer), do: {:ok, pid}
               end)
    after
      :sys.resume(owner)
    end

    assert_received {:attach, ^owner}
    refute_received {:attach, _}
    assert {:ok, %{attachments: 1}} = Runtime.info(owner)
  end

  test "a callback exit after acting on the owner cannot reactivate and repeat", context do
    key = manager(context, %Test{})
    viewer = self()

    assert {:error, :result_unconfirmed} =
             Conversations.call(@name, key, fn pid ->
               :ok = Server.attach(pid, viewer)
               send(viewer, {:attached, pid})
               GenServer.stop(pid)
               exit(:noproc)
             end)

    assert_received {:attached, _}
    refute_received {:attached, _}
    assert Conversations.whereis(@name, key) == nil
  end

  defp await_mailbox(pid, count) do
    Enum.find_value(1..400, fn _ ->
      {:message_queue_len, len} = Process.info(pid, :message_queue_len)
      if len >= count, do: :ok, else: Process.sleep(5) && nil
    end)
  end

  defp manager(context, model, overrides \\ []) do
    opts = [name: @name, partitions: 2, server: {__MODULE__, :options, [model]}]
    start_supervised!({Conversations, Keyword.merge(opts, overrides)})
    {elem(@key, 0), Atom.to_string(context.test)}
  end

  test "100 racing activations share an owner, crash and idle restore the last turn", context do
    key = manager(context, %Test{}, idle_timeout: 300)
    assert {:error, :not_found} = Conversations.ensure(@name, key, create: false)

    owners =
      1..100
      |> Task.async_stream(fn _ -> Conversations.ensure(@name, key) end, max_concurrency: 100)
      |> Enum.uniq()

    assert [ok: {:ok, pid}] = owners
    assert pid == GenServer.whereis(Conversations.via(@name, key))
    assert {:ok, _} = Server.chat(pid, "first")
    {:ok, history} = Server.history(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    assert Conversations.whereis(@name, key) == nil
    assert {:ok, restored} = Conversations.ensure(@name, key, create: false)
    assert Server.history(restored) == {:ok, history}
    ref = Process.monitor(restored)

    :ok =
      PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(elem(key, 1), elem(key, 0)))

    # Observe more frequently than the timeout until eviction.
    poller =
      Task.async(fn ->
        Enum.reduce_while(1..50, nil, fn _, _ ->
          case Runtime.info(restored) do
            {:ok, _} ->
              Process.sleep(20)
              {:cont, nil}

            _ ->
              {:halt, nil}
          end
        end)
      end)

    assert_receive {:DOWN, ^ref, _, _, {:shutdown, :idle}}, 1500

    assert_receive {:exagent_event,
                    %Event{type: :server_stopped, metadata: %{}, payload: %{reason: :idle}}}

    Task.await(poller)
    assert {:ok, next} = Conversations.ensure(@name, key)
    assert Server.history(next) == {:ok, history}
    assert :ok = Conversations.stop(@name, key)
    assert {:error, :unavailable} = Conversations.stop(@name, key)
  end

  test "24 callers share one cold factory, with independent wait timeouts", context do
    parent = self()

    key =
      manager(context, %Test{},
        server: fn key ->
          send(parent, {:factory, key, self()})

          receive do
            :release -> options(key, %Test{})
          end
        end
      )

    gate = observe_activation()
    long = Task.async(fn -> Conversations.ensure(@name, key, timeout: 5_000) end)
    assert_receive {:factory, ^key, factory}, 2_000

    short =
      for _ <- 1..24 do
        Task.async(fn ->
          send(parent, {self(), Conversations.ensure(@name, key, timeout: 100)})

          receive do
            :finish -> :ok
          end
        end)
      end

    for %{pid: pid} <- short, do: assert_receive({^pid, {:error, :result_unconfirmed}}, 2_000)
    refute_received {:factory, ^key, _}
    assert Process.alive?(factory)

    # The activation drops timed-out callers while they are still alive.
    for _ <- short, do: assert_receive({:activation, %{count: 1}, %{status: :wait_timeout}})
    assert %{flights: %{^key => %{waiters: waiters}}, refs: refs} = :sys.get_state(gate)
    assert map_size(waiters) == 1
    assert map_size(refs) == 2

    for %{pid: pid} = task <- short do
      send(pid, :finish)
      assert :ok = Task.await(task)
    end

    send(factory, :release)
    assert {:ok, owner} = Task.await(long)
    assert Conversations.whereis(@name, key) == owner
  end

  test "a cold activation limit preserves existing-owner lookups and releases its slot",
       context do
    parent = self()
    blocked = {"lifecycle", "blocked"}
    other = {"lifecycle", "other"}

    warm =
      manager(context, %Test{},
        max_activations: 1,
        server: fn key ->
          send(parent, {:factory, key, self()})

          if key == blocked do
            receive do
              :release -> :ok
            end
          end

          options(key, %Test{})
        end
      )

    assert {:ok, warm_owner} = Conversations.ensure(@name, warm)
    assert_received {:factory, ^warm, _}
    assert {:error, :result_unconfirmed} = Conversations.ensure(@name, blocked, timeout: 100)
    assert_receive {:factory, ^blocked, factory}, 2_000
    assert {:ok, ^warm_owner} = Conversations.ensure(@name, warm)
    assert {:error, {:start_failed, :activation_capacity}} = Conversations.ensure(@name, other)

    assert {:error, {:start_failed, :activation_capacity}} =
             Conversations.call(@name, other, fn _ -> flunk("callback was dispatched") end)

    assert {:error, :unavailable} =
             Conversations.call(__MODULE__.Missing, other, fn _ ->
               flunk("callback was dispatched")
             end)

    refute_received {:factory, ^other, _}

    send(factory, :release)
    assert {:ok, _} = Conversations.ensure(@name, blocked)
    assert {:ok, _} = Conversations.ensure(@name, other)
    assert_received {:factory, ^other, _}
    refute_received {:factory, ^blocked, _}
  end

  test "a full activation queue rejects excess callers before monitoring them", context do
    parent = self()

    key =
      manager(context, %Test{},
        max_activations: 1,
        max_activation_waiters: 1,
        server: fn key ->
          send(parent, {:factory, key, self()})

          receive do
            :release -> options(key, %Test{})
          end
        end
      )

    gate = observe_activation()
    first = Task.async(fn -> Conversations.ensure(@name, key, timeout: :infinity) end)
    assert_receive {:factory, ^key, worker}, 2_000
    assert_receive {:activation, %{count: 1}, %{status: :waiting}}

    1..32
    |> Task.async_stream(fn _ -> Conversations.ensure(@name, key, timeout: :infinity) end,
      max_concurrency: 32
    )
    |> Enum.each(fn reply ->
      assert reply == {:ok, {:error, {:start_failed, :activation_queue_full}}}
    end)

    assert {:error, {:start_failed, :activation_queue_full}} =
             Conversations.call(@name, key, fn _ -> flunk("callback was dispatched") end)

    for _ <- 1..33 do
      assert_receive {:activation, %{count: 1} = measures, %{status: :queue_full} = metadata}
      assert measures == %{count: 1}
      assert metadata == %{status: :queue_full}
    end

    assert %{flights: %{^key => %{waiters: waiters}}, refs: refs} = :sys.get_state(gate)
    assert map_size(waiters) == 1
    assert map_size(refs) == 2
    refute_received {:factory, ^key, _}

    send(worker, :release)
    assert {:ok, owner} = Task.await(first)
    assert {:ok, ^owner} = Conversations.ensure(@name, key)
  end

  test "the factory expires independently of callers and releases the cold key", context do
    parent = self()
    attempts = :atomics.new(1, [])

    key =
      manager(context, %Test{},
        max_activations: 1,
        factory_timeout: 250,
        server: fn key ->
          if :atomics.add_get(attempts, 1, 1) == 1 do
            send(parent, {:factory, key, self()})

            receive do
              :release -> :ok
            end
          end

          options(key, %Test{})
        end
      )

    gate = observe_activation()
    caller = Task.async(fn -> Conversations.ensure(@name, key, timeout: :infinity) end)
    assert_receive {:factory, ^key, worker}, 2_000
    ref = Process.monitor(worker)
    assert Task.await(caller) == {:error, {:start_failed, :factory_timeout}}
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
    assert_received {:activation, %{count: 1}, %{status: :factory_timeout}}
    assert :sys.get_state(gate).refs == %{}
    assert GenServer.whereis(Conversations.via(@name, key)) == nil

    assert {:ok, _} = Conversations.ensure(@name, {"lifecycle", "next"})
    assert {:ok, _} = Conversations.ensure(@name, key)
    assert :atomics.get(attempts, 1) == 3
  end

  test "a timed out caller frees its monitor while the factory continues", context do
    parent = self()

    key =
      manager(context, %Test{},
        max_activation_waiters: 1,
        server: fn key ->
          send(parent, {:factory, key, self()})

          receive do
            :release -> options(key, %Test{})
          end
        end
      )

    gate = observe_activation()

    short =
      Task.async(fn ->
        send(parent, {:short_result, Conversations.ensure(@name, key, timeout: 300)})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:factory, ^key, worker}, 2_000
    assert_receive {:activation, %{count: 1}, %{status: :waiting}}
    assert_receive {:activation, %{count: 1}, %{status: :wait_timeout}}, 2_000
    assert_receive {:short_result, {:error, :result_unconfirmed}}
    assert Process.alive?(short.pid)
    assert %{flights: %{^key => %{waiters: waiters}}, refs: refs} = :sys.get_state(gate)
    assert waiters == %{}
    assert map_size(refs) == 1
    assert {:monitors, [{:process, ^worker}]} = Process.info(gate, :monitors)

    next = Task.async(fn -> Conversations.ensure(@name, key, timeout: :infinity) end)
    assert_receive {:activation, %{count: 1}, %{status: :waiting}}
    refute_received {:factory, ^key, _}
    send(worker, :release)
    assert {:ok, _} = Task.await(next)
    send(short.pid, :finish)
    assert :ok = Task.await(short)
  end

  test "losing the launch worker leaves a dispatched start reserved until it settles",
       context do
    parent = self()

    key =
      manager(context, %Test{},
        max_activations: 1,
        server: fn key ->
          send(parent, {:factory, key})
          [agent: ExAgent.new(model: %Test{}), store: {SlowStore, parent}]
        end
      )

    gate = observe_activation()
    first = Task.async(fn -> Conversations.ensure(@name, key, timeout: :infinity) end)
    assert_receive {:factory, ^key}, 2_000
    assert_receive {:restoring, owner}, 2_000
    assert %{flights: %{^key => %{task: %{pid: launcher}}}} = :sys.get_state(gate)
    Process.exit(launcher, :kill)

    assert Task.await(first) == {:error, :result_unconfirmed}
    assert {:error, :result_unconfirmed} = Conversations.ensure(@name, key)

    assert {:error, {:start_failed, :activation_capacity}} =
             Conversations.ensure(@name, {"lifecycle", "next"})

    refute_received {:factory, ^key}
    refute_received {:restoring, _}

    send(owner, :missing)
    assert_receive {:activation, %{count: 1}, %{status: :reconciled}}, 2_000
    assert {:ok, ^owner} = Conversations.ensure(@name, key)
    assert :sys.get_state(gate).refs == %{}
    refute_received {:factory, ^key}
  end

  test "a queued OTP start is disarmed if its launch worker dies before initialization",
       context do
    key = manager(context, %Test{}, partitions: 1)
    partitions = Module.concat(@name, Partitions)
    partition = GenServer.whereis({:via, PartitionSupervisor, {partitions, key}})

    session = :trace.session_create(:conversation_launch, self(), [])
    tasks = Process.whereis(ExAgent.TaskSupervisor)
    assert 1 = :trace.process(session, tasks, true, [:send, :set_on_spawn])
    :ok = :sys.suspend(partition)

    try do
      first = Task.async(fn -> Conversations.ensure(@name, key, timeout: :infinity) end)

      assert_receive {:trace, launcher, :send, {:"$gen_call", _, {:start_child, _}} = request,
                      ^partition},
                     2_000

      # The send trace can arrive before the request reaches the partition.
      :ok = await_mailbox(partition, 1)
      assert {:messages, messages} = Process.info(partition, :messages)
      assert request in messages
      Process.exit(launcher, :kill)
      assert Task.await(first) == {:error, :result_unconfirmed}
    after
      :ok = :sys.resume(partition)
      :trace.session_destroy(session)
    end

    assert %{active: 0} = DynamicSupervisor.count_children(partition)
    assert GenServer.whereis(Conversations.via(@name, key)) == nil
    assert {:ok, _} = Conversations.ensure(@name, key)
    assert %{active: 1} = DynamicSupervisor.count_children(partition)
  end

  defp observe_activation do
    gate = Process.whereis(Module.concat(@name, Activations))
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        @activation_event,
        &__MODULE__.record_activation/4,
        {gate, self()}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    gate
  end

  def record_activation(_event, measurements, metadata, {gate, parent}) do
    if self() == gate, do: send(parent, {:activation, measurements, metadata})
  end

  test "a creation waiter can continue a restore-only miss without a second factory", context do
    parent = self()

    key =
      manager(context, %Test{},
        server: fn key ->
          send(parent, {:factory, key})
          [agent: ExAgent.new(model: %Test{}), store: {SlowStore, parent}]
        end
      )

    observe_activation()
    strict = Task.async(fn -> Conversations.ensure(@name, key, create: false) end)
    assert_receive {:factory, ^key}, 2_000
    assert_receive {:restoring, restoring}, 2_000
    assert_receive {:activation, %{count: 1}, %{status: :waiting}}
    creator = Task.async(fn -> Conversations.ensure(@name, key) end)
    assert_receive {:activation, %{count: 1}, %{status: :waiting}}

    send(restoring, :missing)
    assert Task.await(strict) == {:error, :not_found}
    assert_receive {:restoring, creating}, 2_000
    send(creating, :missing)
    assert {:ok, owner} = Task.await(creator)
    assert Conversations.whereis(@name, key) == owner
    refute_received {:factory, ^key}
  end

  test "a worker death releases activation capacity", context do
    parent = self()
    blocked = {"lifecycle", "blocked"}

    warm =
      manager(context, %Test{},
        max_activations: 1,
        server: fn key ->
          if key == blocked do
            send(parent, {:factory, self()})
            Process.sleep(:infinity)
          end

          options(key, %Test{})
        end
      )

    waiter = Task.async(fn -> Conversations.ensure(@name, blocked) end)
    assert_receive {:factory, worker}, 2_000
    Process.exit(worker, :kill)
    assert Task.await(waiter) == {:error, :result_unconfirmed}
    assert {:ok, _} = Conversations.ensure(@name, warm)
  end

  test "owned work, queued work and attachments prevent eviction", context do
    parent = self()

    gate = fn ->
      send(parent, {:model, self()})

      receive do
        :release -> "done"
      end
    end

    key = manager(context, %Test{script: [gate, gate]}, idle_timeout: 150)
    {:ok, pid} = Conversations.ensure(@name, key)
    mon = Process.monitor(pid)
    {:ok, _} = Server.send_message(pid, "first")
    assert_receive {:model, worker}
    {:ok, _} = Server.send_message(pid, "second")
    assert {:ok, %{pending: %{count: 1}}} = Runtime.info(pid)
    refute_receive {:DOWN, ^mon, _, _, _}, 300
    send(worker, :release)
    assert_receive {:model, next}, 1000
    client = spawn(fn -> Process.sleep(:infinity) end)
    :ok = Server.attach(pid, client)
    :ok = Server.attach(pid, client)
    send(next, :release)
    refute_receive {:DOWN, ^mon, _, _, _}, 300
    assert {:ok, %{attachments: 1, status: :idle}} = Runtime.info(pid)
    Process.exit(client, :kill)
    assert_receive {:DOWN, ^mon, _, _, {:shutdown, :idle}}, 1500
  end

  test "call retries non-delivery once, and a timed out chat executes once", context do
    owner = self()

    key =
      manager(context, %Test{
        script: [
          fn ->
            send(owner, :model_call)
            Process.sleep(100)
            "done"
          end
        ]
      })

    {:ok, first} = Conversations.ensure(@name, key)

    assert {:ok, []} ==
             Conversations.call(@name, key, fn pid ->
               send(owner, {:invoked, pid})
               if pid == first, do: GenServer.stop(pid)
               Server.history(pid)
             end)

    assert_receive {:invoked, ^first}
    assert_receive {:invoked, next}
    assert next != first

    assert {:error, :result_unconfirmed} =
             Conversations.call(@name, key, &Server.chat(&1, "slow", timeout: 1))

    assert_receive :model_call
    refute_receive :model_call, 200
  end

  test "call gives a replacement owner the remainder of the original deadline", context do
    parent = self()

    key =
      manager(context, %Test{},
        registry: {SlowLookup, []},
        server: fn _key -> [agent: ExAgent.new(model: %Test{}), store: {SlowStore, parent}] end
      )

    initial = Task.async(fn -> Conversations.ensure(@name, key) end)
    assert_receive {:restoring, first}, 1_000
    send(first, :missing)
    assert {:ok, ^first} = Task.await(initial)
    registry = Conversations.registry_name(@name)
    :ok = Registry.put_meta(registry, :stop_lookup, {parent, first})
    gate = observe_activation()
    timeout = 1_000

    caller =
      Task.async(fn ->
        send(parent, {:call_started, System.monotonic_time(:millisecond)})

        Conversations.call(
          @name,
          key,
          fn
            ^first ->
              # This fence proves that the operation can be retried.
              :ok = GenServer.stop(first, {:shutdown, :superseded})
              {:error, :superseded}

            pid ->
              {:ok, pid}
          end,
          timeout: timeout
        )
      end)

    assert_receive {:call_started, started_at}
    assert_receive {:lookup_started, lookup}, 1_000
    refute_receive {:activation, _, %{status: :waiting}}, 250
    :ok = Registry.delete_meta(registry, :stop_lookup)
    send(lookup, :resolve)

    assert_receive {:activation, %{count: 1}, %{status: :waiting}}, 1_000
    assert_receive {:restoring, replacement}, 1_000

    try do
      assert %{flights: %{^key => %{waiters: waiters}}} = :sys.get_state(gate)
      assert [%{deadline: deadline}] = Map.values(waiters)
      assert deadline in (started_at + timeout)..(started_at + timeout + 150)
    after
      send(replacement, :missing)
    end

    assert {:ok, ^replacement} = Task.await(caller)
    refute replacement == first
  end

  test "call does not open a fresh wait for a superseded owner", context do
    key = manager(context, %Test{})
    assert {:ok, owner} = Conversations.ensure(@name, key)
    timeout = 450

    assert {:error, :superseded} =
             Conversations.call(
               @name,
               key,
               fn ^owner ->
                 Process.sleep(timeout + 25)
                 send(self(), {:fenced_at, System.monotonic_time(:millisecond)})
                 {:error, :superseded}
               end,
               timeout: timeout
             )

    returned_at = System.monotonic_time(:millisecond)
    assert_received {:fenced_at, fenced_at}
    assert returned_at - fenced_at < 250
    assert Process.alive?(owner)
  end

  test "owner death alone is unconfirmed and idle eviction checks the mailbox", context do
    {:ok, stub} = GenServer.start(EvictedStub, :ok)
    :ok = :sys.suspend(stub)
    send(stub, :evict)

    caller =
      Task.async(fn -> Server.attach(stub, self()) end)

    :ok = await_mailbox(stub, 2)
    :ok = :sys.resume(stub)
    assert {:error, :result_unconfirmed} = Task.await(caller)

    # The idle timer reads a request that reached the mailbox before it.
    key = manager(context, %Test{}, idle_timeout: 100)
    {:ok, pid} = Conversations.ensure(@name, key)
    emitter = read_ok!(Server.health(pid)).emitter_id

    :ok =
      PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(elem(key, 1), elem(key, 0)))

    :ok = :sys.suspend(pid)
    Process.sleep(200)
    send = &Server.send_message(&1, "kept", request_id: "kept")
    sender = Task.async(fn -> Conversations.call(@name, key, send) end)
    :ok = await_mailbox(pid, 2)
    :ok = :sys.resume(pid)
    assert {:ok, %{request_id: "kept"}} = Task.await(sender)

    assert_receive {:exagent_event,
                    %Event{type: :run_finished, request_id: "kept", emitter_id: ^emitter}}
  end

  for reason <- [:normal, {:shutdown, :idle}, {:shutdown, :superseded}, :maintenance] do
    @stop_reason reason
    @tag capture_log: true
    test "stop with #{inspect(reason)} acknowledges the active effect and the unread attachment",
         ctx do
      observer = self()
      attempts = :atomics.new(1, [])

      effect =
        ExAgent.Tool.new(
          name: "record",
          takes_ctx: false,
          call: fn _ ->
            if :atomics.add_get(attempts, 1, 1) == 1 do
              send(observer, :recorded)

              receive do
                :release -> :ok
              end
            end

            "done"
          end
        )

      part = %ExAgent.Message.Part.ToolCall{tool_name: "record", tool_call_id: "one", args: %{}}
      model = %Test{script: [{:tool_calls, [part]}, "done"]}

      key =
        manager(ctx, model,
          server: fn _ -> [agent: ExAgent.new(model: model, tools: [effect]), store: :ets] end
        )

      {:ok, owner} = Conversations.ensure(@name, key)
      monitor = Process.monitor(owner)
      run = Task.async(fn -> Conversations.call(@name, key, &Server.chat(&1, "record")) end)
      assert_receive :recorded, 2_000

      :ok = :sys.suspend(owner)
      attach = Task.async(fn -> Server.attach(owner, self()) end)

      assert Enum.any?(1..400, fn _ ->
               {:messages, messages} = Process.info(owner, :messages)

               Enum.any?(messages, &match?({:"$gen_call", _, {:attach, _}}, &1)) ||
                 (
                   Process.sleep(5)
                   false
                 )
             end)

      assert :ok = Conversations.stop(@name, key, reason: @stop_reason)
      assert_receive {:DOWN, ^monitor, :process, ^owner, @stop_reason}
      assert {:error, :result_unconfirmed} = Task.await(run)
      assert :atomics.get(attempts, 1) == 1
      assert {:error, :unavailable} = Task.await(attach)
    end
  end

  test "losing the steering handle lookup leaves the correction undelivered" do
    owner =
      spawn(fn ->
        receive do
          {:"$gen_call", _, {:steering_handle, "run", _bytes}} -> exit(:normal)
        end
      end)

    assert {:error, :unavailable} = Server.steer_run(owner, "run", "new direction")
  end

  test "a keyed submission keeps its identity through the non-delivery retry", context do
    parent = self()

    key =
      manager(context, %Test{
        script: [
          fn ->
            send(parent, :executed)
            "done"
          end
        ]
      })

    {:ok, first} = Conversations.ensure(@name, key)
    admission = Server.new_admission_key()

    submit = fn pid ->
      if pid == first, do: GenServer.stop(pid)
      Server.send_message(pid, "once", idempotency_key: admission)
    end

    assert {:ok, %{status: :admitted}} = ack = Conversations.call(@name, key, submit)
    assert_receive :executed
    assert Conversations.call(@name, key, submit) == ack
    assert Conversations.call(@name, key, &Server.receipt(&1, admission)) == ack
    refute_received :executed
  end

  test "stop reports the work it drops and unread calls retry on a new owner", context do
    parent = self()

    gate = fn ->
      send(parent, {:model, self()})

      receive do
        :release -> "done"
      end
    end

    key = manager(context, %Test{script: [gate]})
    {:ok, pid} = Conversations.ensure(@name, key)
    mon = Process.monitor(pid)

    :ok =
      PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(elem(key, 1), elem(key, 0)))

    # A raw OTP caller observes the explicit active receipt independently of
    # ServerCall's conservative fallback when the owner dies without replying.
    chat =
      Task.async(fn -> GenServer.call(pid, {:chat, "first", [request_id: "a"]}, :infinity) end)

    assert_receive {:model, _}
    assert {:ok, %{request_id: "b"}} = Server.send_message(pid, "second", request_id: "b")
    :ok = :sys.suspend(pid)
    reader = Task.async(fn -> Conversations.call(@name, key, &Server.history/1) end)
    send = &Server.send_message(&1, "third", request_id: "c")
    sender = Task.async(fn -> Conversations.call(@name, key, send) end)
    :ok = await_mailbox(pid, 2)
    assert :ok = Conversations.stop(@name, key)
    assert_receive {:DOWN, ^mon, _, _, {:shutdown, :stopped}}
    assert {:error, :result_unconfirmed} = Task.await(chat)

    for request <- ["a", "b"] do
      assert_receive {:exagent_event,
                      %Event{
                        type: :server_request_cancelled,
                        request_id: ^request,
                        payload: %{reason: "stopped"}
                      }}
    end

    assert_receive {:exagent_event, %Event{type: :server_stopped, payload: %{reason: :stopped}}}
    assert {:ok, history} = Task.await(reader)
    assert is_list(history)
    assert {:ok, %{request_id: "c"}} = Task.await(sender)
    assert_receive {:model, worker}
    assert Conversations.whereis(@name, key) not in [nil, pid]
    send(worker, :release)
  end

  test "a local non-delivery retries when death is known without a pending DOWN", context do
    key = manager(context, %Test{})
    assert {:ok, old_owner} = Conversations.ensure(@name, key)

    result =
      Conversations.call(@name, key, fn pid ->
        if pid == old_owner do
          :ok = GenServer.stop(pid)
          assert_receive {:DOWN, _, :process, ^pid, :normal}
        end

        Server.send_message(pid, "only once", request_id: "one")
      end)

    assert {:ok, %{request_id: "one"}} = result
    assert {:ok, new_owner} = Conversations.ensure(@name, key)
    refute new_owner == old_owner
  end

  test "invalid scope and missing persistence fail before activation", context do
    key = manager(context, %Test{}, server: fn _ -> [namespace: "other"] end)
    assert_raise ArgumentError, fn -> Conversations.ensure(@name, key) end

    assert_raise ArgumentError, fn ->
      Server.start_link(agent: ExAgent.new(model: %Test{}), idle_timeout: 1)
    end

    assert {:error, :unavailable} = Conversations.ensure(__MODULE__.Missing, key)
  end

  test "a registered owner still restoring is never returned as ready", context do
    owner = self()

    key =
      manager(context, %Test{},
        server: fn _ ->
          [agent: ExAgent.new(model: %Test{}), store: {SlowStore, owner}]
        end
      )

    waiter = Task.async(fn -> Conversations.ensure(@name, key) end)
    assert_receive {:restoring, pid}, 1000
    assert Conversations.whereis(@name, key) == nil
    assert {:error, :result_unconfirmed} = Conversations.ensure(@name, key, timeout: 10)

    assert {:error, :unavailable} =
             Conversations.call(@name, key, fn _ -> flunk() end, timeout: 10)

    send(pid, :fail)
    assert {:error, {:restore_failed, _}} = Task.await(waiter)
    refute_receive {:restoring, _}
  end

  test "attachment limit is per distinct pid", context do
    key = manager(context, %Test{})
    {:ok, pid} = Conversations.ensure(@name, key)
    clients = for _ <- 1..1024, do: spawn_link(fn -> Process.sleep(:infinity) end)

    try do
      for client <- clients, do: assert(:ok == Server.attach(pid, client))
      assert :ok = Server.attach(pid, hd(clients))
      assert {:error, :too_many_attachments} = Server.attach(pid, self())
      assert :ok = Server.detach(pid, hd(clients))
      assert :ok = Server.attach(pid, self())
      assert {:ok, %{attachments: 1024}} = Runtime.info(pid)
    after
      Enum.each(clients, fn client ->
        Process.unlink(client)
        Process.exit(client, :kill)
      end)
    end
  end
end
