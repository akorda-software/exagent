defmodule ExAgent.PubSubTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, PubSub}

  defmodule TestBus do
    @behaviour PubSub
    @impl true
    def broadcast(fun, _, _), do: fun.()
    @impl true
    def subscribe(_, _), do: :ok
  end

  defmodule SubscriptionBus do
    @behaviour PubSub
    @impl true
    defdelegate broadcast(config, topic, event), to: PubSub.Local
    @impl true
    def subscribe(callback, topic), do: callback.(topic)
    @impl true
    def unsubscribe(callback, topic), do: callback.(topic)
  end

  test "subscription changes preserve explicit replies and contain callback failures" do
    for operation <- [:subscribe, :unsubscribe] do
      unconfirmed = {:error, {:pubsub_subscription_unconfirmed, operation, SubscriptionBus}}
      error = {:error, {:backend_refusal, :offline}}

      for {callback, expected} <- [
            {fn _ -> :ok end, :ok},
            {fn _ -> error end, error},
            {fn _ -> raise "fixture" end, unconfirmed},
            {fn _ -> exit(:offline) end, unconfirmed},
            {fn _ -> throw(:offline) end, unconfirmed},
            {fn _ -> :unexpected end, unconfirmed}
          ] do
        assert apply(PubSub, operation, [{SubscriptionBus, callback}, "topic"]) == expected
      end
    end
  end

  test "a subscription with a lost acknowledgment can already receive events" do
    bus = PubSub.normalize(:local)
    topic = unique_topic()

    register = fn topic ->
      :ok = PubSub.subscribe(bus, topic)
      exit(:ack_lost)
    end

    assert {:error, {:pubsub_subscription_unconfirmed, :subscribe, SubscriptionBus}} =
             PubSub.subscribe({SubscriptionBus, register}, topic)

    event = event()
    assert :ok = PubSub.broadcast(bus, topic, event)
    assert_received {:exagent_event, ^event}
    refute_received {:exagent_event, _}
  end

  test "broadcast preserves a backend refusal and contains callback failures" do
    error = {:error, :service_unavailable}
    assert PubSub.broadcast({TestBus, fn -> error end}, "topic", event()) == error

    for callback <- [
          fn -> raise "fixture" end,
          fn -> exit(:offline) end,
          fn -> throw(:offline) end,
          fn -> :unexpected end
        ] do
      assert {:error, {:pubsub_broadcast_failed, TestBus}} =
               PubSub.broadcast({TestBus, callback}, "topic", event())
    end
  end

  @tag :capture_log
  test "a broken broadcaster leaves the conversation and its tool result intact" do
    effects = :counters.new(1, [])

    tool =
      ExAgent.Tool.new(
        name: "save",
        call: fn _, _ ->
          :counters.add(effects, 1, 1)
          "saved"
        end
      )

    call = %ExAgent.Message.Part.ToolCall{tool_name: "save", tool_call_id: "one", args: %{}}

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]},
        tools: [tool]
      )

    server =
      start_supervised!(
        {ExAgent.Server, agent: agent, pubsub: {TestBus, fn -> exit(:offline) end}}
      )

    assert {:ok, %{output: "done", messages: history}} = ExAgent.Server.chat(server, "save")
    assert ExAgent.Server.history(server) == {:ok, history}
    assert :counters.get(effects, 1) == 1
  end

  describe "normalize/1" do
    test "nil and :none resolve to None" do
      assert PubSub.normalize(nil) == {ExAgent.PubSub.None, []}
      assert PubSub.normalize(:none) == {ExAgent.PubSub.None, []}
    end

    test ":local resolves to Local" do
      assert PubSub.normalize(:local) == {ExAgent.PubSub.Local, []}
    end

    test "bare module resolves to {module, []}" do
      assert PubSub.normalize(MyPub) == {MyPub, []}
    end

    test "{module, config} passes through" do
      assert PubSub.normalize({MyPub, [server: :x]}) == {MyPub, [server: :x]}
    end
  end

  describe "None" do
    test "broadcast is a no-op" do
      assert PubSub.broadcast({ExAgent.PubSub.None, []}, "any", event()) == :ok
    end

    test "subscribe is unsupported" do
      assert {:error, {:subscribe_unsupported, ExAgent.PubSub.None}} =
               PubSub.subscribe({ExAgent.PubSub.None, []}, "any")
    end
  end

  describe "Local" do
    test "unsubscribe removes all of the caller's registrations for just that topic" do
      bus = PubSub.normalize(:local)
      previous = unique_topic()
      current = unique_topic()
      assert :ok = PubSub.subscribe(bus, previous)
      assert :ok = PubSub.subscribe(bus, previous)
      assert :ok = PubSub.subscribe(bus, current)
      assert :ok = PubSub.unsubscribe(bus, previous)
      assert :ok = PubSub.unsubscribe(bus, previous)

      first = event(:run_started, 1)
      second = event(:run_started, 2)
      assert :ok = PubSub.broadcast(bus, previous, first)
      assert :ok = PubSub.broadcast(bus, current, second)
      assert_received {:exagent_event, ^second}
      refute_received {:exagent_event, _}
    end

    test "subscribers receive {:exagent_event, event} in order" do
      topic = unique_topic()

      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, topic)

      e1 = event(:run_started, 1)
      e2 = event(:run_finished, 2)

      assert PubSub.broadcast({ExAgent.PubSub.Local, []}, topic, e1) == :ok
      assert PubSub.broadcast({ExAgent.PubSub.Local, []}, topic, e2) == :ok

      received =
        for _ <- 1..2 do
          assert_receive {:exagent_event, event}
          event
        end

      assert received == [e1, e2]
    end

    test "broadcast to a topic with no subscribers is still :ok" do
      assert PubSub.broadcast({ExAgent.PubSub.Local, []}, unique_topic(), event()) == :ok
    end

    test "two subscribers both receive the same event" do
      topic = unique_topic()
      owner = self()
      e = event(:run_started, 1)

      task =
        Task.async(fn ->
          :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, topic)
          send(owner, {:subscribed, self()})
          assert_receive {:exagent_event, ^e}, 1000
          :ok
        end)

      :ok = PubSub.subscribe({ExAgent.PubSub.Local, []}, topic)

      subscriber = task.pid
      assert_receive {:subscribed, ^subscriber}, 1000
      assert PubSub.broadcast({ExAgent.PubSub.Local, []}, topic, e) == :ok

      assert Task.await(task) == :ok
      assert_receive {:exagent_event, ^e}
    end
  end

  describe "Phoenix" do
    test "returns a graceful error when Phoenix.PubSub is not available" do
      # Phoenix is not a dependency of exagent, so the adapter must not raise.
      refute Code.ensure_loaded?(Phoenix.PubSub)

      assert {:error, {:phoenix_pubsub_not_available, Phoenix.PubSub}} =
               PubSub.broadcast({ExAgent.PubSub.Phoenix, :missing}, "t", event())

      assert {:error, {:phoenix_pubsub_not_available, Phoenix.PubSub}} =
               PubSub.subscribe({ExAgent.PubSub.Phoenix, :missing}, "t")

      assert {:error, {:phoenix_pubsub_not_available, Phoenix.PubSub}} =
               PubSub.unsubscribe({ExAgent.PubSub.Phoenix, :missing}, "t")
    end
  end

  test "unsubscribe is optional on custom backends" do
    assert {:error, {:unsubscribe_unsupported, TestBus}} =
             PubSub.unsubscribe({TestBus, []}, "t")
  end

  defp event, do: event(:run_started, 0)
  defp event(type, seq), do: Event.new(type: type, seq: seq)

  defp unique_topic, do: "exagent:test:#{:erlang.unique_integer([:positive])}"
end
