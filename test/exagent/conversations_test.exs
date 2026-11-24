defmodule ExAgent.ConversationsTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Conversations, Event, PubSub, Runtime, Server}
  alias ExAgent.Models.Test
  @name __MODULE__.Chats
  @key {"lifecycle", "chat"}

  defmodule SlowStore do
    def load_agent_snapshot(owner, _id) do
      send(owner, {:restoring, self()})

      receive do
        :fail -> {:error, :offline}
      end
    end
  end

  def options(_key, model), do: [agent: ExAgent.new(model: model), pubsub: :local, store: :ets]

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
    history = Server.history(pid)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, :killed}
    assert Conversations.whereis(@name, key) == nil
    assert {:ok, restored} = Conversations.ensure(@name, key, create: false)
    assert Server.history(restored) == history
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
    assert Server.history(next) == history
    assert :ok = Conversations.stop(@name, key)
    assert {:error, :not_found} = Conversations.stop(@name, key)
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

    assert [] ==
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
    assert {:error, :unavailable} = Conversations.ensure(@name, key, timeout: 10)
    send(pid, :fail)
    assert {:error, {:restore_failed, _}} = Task.await(waiter)
    # A queued supervisor start can finish after the caller stopped waiting.
    receive do
      {:restoring, next} -> send(next, :fail)
    after
      100 -> :ok
    end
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
