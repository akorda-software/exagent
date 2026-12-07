defmodule ExAgent.CoordinationTestingTest do
  use ExUnit.Case, async: true

  import ExAgent.Coordination.Testing

  alias ExAgent.Coordination.{Bus, Signal}

  defmodule Counter do
    @behaviour ExAgent.Coordination.Actor
    def init(limit), do: %{seen: [], limit: limit}

    def handle_signal(:stop_now, reason, data), do: {data, [{:stop, reason}]}

    def handle_signal(type, payload, data) do
      data = %{data | seen: data.seen ++ [type]}

      if length(data.seen) == data.limit,
        do: {data, [{:send, :audit, {:full, payload}}, {:stop, :full}]},
        else: {data, [{:send, :audit, {type, payload}}]}
    end
  end

  defmodule Broken do
    def handle_signal(_, _, data), do: data
  end

  test "run_handler folds the handler without starting processes" do
    # Trace this process only: Process.list/0 also sees concurrent async tests.
    # A process cannot be its own tracer, so a helper collects the events.
    test = self()

    tracer =
      spawn(fn -> receive(do: (:report -> send(test, Process.info(self(), :messages)))) end)

    :erlang.trace(self(), true, [:procs, {:tracer, tracer}])
    result = run_handler(Counter, Counter.init(5), started: nil, tick: 1)
    :erlang.trace(self(), false, [:procs])
    send(tracer, :report)
    assert_receive {:messages, events}

    assert {%{seen: [:started, :tick]}, directives} = result
    assert directives == [{:send, :audit, {:started, nil}}, {:send, :audit, {:tick, 1}}]
    assert Enum.filter(events, &(elem(&1, 2) in [:spawn, :link])) == []
  end

  test "run_handler ends after the batch that stops the actor" do
    {state, directives} =
      run_handler(Counter, Counter.init(2), [{:a, 1}, {:b, 2}, {:c, 3}, {:d, 4}])

    assert state.seen == [:a, :b]
    assert List.last(directives) == {:stop, :full}
    assert {_, [{:stop, :bye}]} = run_handler(Counter, Counter.init(9), stop_now: :bye, a: 1)
  end

  test "run_handler rejects malformed signals, callbacks and results" do
    assert_raise ArgumentError, ~r/atom type/, fn -> run_handler(Counter, %{}, [:started]) end
    assert_raise ArgumentError, ~r/handle_signal\/3/, fn -> run_handler(String, %{}, []) end
    assert_raise ArgumentError, ~r/must return/, fn -> run_handler(Broken, %{}, a: 1) end
    assert_raise ArgumentError, ~r/list of signals/, fn -> run_handler(Counter, %{}, %{}) end
  end

  describe "assert_signal" do
    setup do
      %{bus: start_supervised!({Bus, name: :"#{__MODULE__}.#{System.unique_integer()}"})}
    end

    test "matches a type literal or a struct pattern and binds variables", %{bus: bus} do
      {:ok, _} = Bus.subscribe(bus, "order.*", pid: self())
      paid = Signal.new!("order.paid", %{"id" => 7})
      {:ok, %{deliveries: [_]}} = Bus.publish(bus, paid)
      assert assert_signal("order.paid") == paid

      {:ok, %{deliveries: [_]}} = Bus.publish(bus, Signal.new!("order.shipped", %{"id" => 7}))
      assert %Signal{} = assert_signal(%Signal{type: "order.shipped", data: %{"id" => id}}, 500)
      assert id == 7
    end

    test "fails with ExUnit's message or the supplied one", %{bus: bus} do
      {:ok, _} = Bus.subscribe(bus, "order.*", pid: self())
      {:ok, _} = Bus.publish(bus, Signal.new!("order.paid"))

      error = assert_raise ExUnit.AssertionError, fn -> assert_signal("order.lost", 10) end
      assert error.message =~ "Assertion failed, no matching message after 10ms"

      assert_raise ExUnit.AssertionError, ~r/no shipment/, fn ->
        assert_signal("order.shipped", 0, "no shipment")
      end
    end

    # S-4: a killed subscriber must not leave its subscription behind.
    test "a killed test process leaves zero subscriptions", %{bus: bus} do
      parent = self()

      for _ <- 1..20 do
        pid =
          spawn(fn ->
            {:ok, _} = Bus.subscribe(bus, "order.**", pid: self())
            send(parent, {:subscribed, self()})
            Process.sleep(:infinity)
          end)

        assert_receive {:subscribed, ^pid}
        pid
      end
      |> tap(fn pids -> assert length(elem(Process.info(bus, :monitors), 1)) == length(pids) end)
      |> Enum.each(&Process.exit(&1, :kill))

      wait_until(fn -> Process.info(bus, :monitors) == {:monitors, []} end)
      assert {:ok, %{deliveries: []}} = Bus.publish(bus, Signal.new!("order.paid"))
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(5)
        wait_until(fun, tries - 1)
    end
  end
end
