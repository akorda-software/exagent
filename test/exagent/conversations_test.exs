defmodule ExAgent.ConversationsTest do
  use ExUnit.Case, async: true
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]
  alias ExAgent.{Conversations, Event, PubSub, Runtime, Server}
  alias ExAgent.Models.Test
  @name __MODULE__.Chats
  @key {"lifecycle", "chat"}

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
          {:partitions, [name: @name, server: factory, partitions: 0]}
        ] do
      assert_raise ArgumentError, ~r/invalid Conversations option #{inspect(key)}/, fn ->
        Conversations.start_link(opts)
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
    assert Enum.any?(1..100, fn _ ->
             %{flights: %{^key => %{waiters: waiters}}, refs: refs} =
               :sys.get_state(Module.concat(@name, Activations))

             if map_size(waiters) == 1 and map_size(refs) == 2 do
               true
             else
               Process.sleep(5)
               false
             end
           end)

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
    assert {:error, :unavailable} = Conversations.ensure(@name, other)
    refute_received {:factory, ^other, _}

    send(factory, :release)
    assert {:ok, _} = Conversations.ensure(@name, blocked)
    assert {:ok, _} = Conversations.ensure(@name, other)
    assert_received {:factory, ^other, _}
    refute_received {:factory, ^blocked, _}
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

    strict = Task.async(fn -> Conversations.ensure(@name, key, create: false) end)
    assert_receive {:factory, ^key}, 2_000
    assert_receive {:restoring, restoring}, 2_000

    gate = Process.whereis(Module.concat(@name, Activations))
    :sys.suspend(gate)
    creator = Task.async(fn -> Conversations.ensure(@name, key) end)

    try do
      assert await_mailbox(gate, 1)
    after
      :sys.resume(gate)
    end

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
