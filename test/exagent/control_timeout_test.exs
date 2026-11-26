defmodule ExAgent.ControlTimeoutTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Jobs, Server, ServerCall}
  alias ExAgent.MCP.Server, as: MCPServer

  defmodule SlowVia do
    def whereis_name({observer, owner}) do
      send(observer, {:lookup_started, self()})

      receive do
        :resolve -> owner
      end
    end
  end

  test "a zero budget skips a custom registry lookup for every control" do
    address = {:via, SlowVia, {self(), self()}}

    for {module, operation, args, request} <- controls() do
      assert {:error, :unavailable} = apply(module, operation, [address | args] ++ [[timeout: 0]])
      refute_received {:"$gen_call", _, ^request}
    end

    refute_received {:lookup_started, _}
  end

  test "expiry during a blocked lookup kills it without dispatching" do
    address = {:via, SlowVia, {self(), self()}}
    budget = make_ref()
    request = {:detach, self()}

    remaining = fn ->
      # Start the lookup with time left, then expire it only once it is waiting.
      if Process.get(budget) do
        receive do: ({^budget, :expire} -> 0)
      else
        Process.put(budget, true)
        60_000
      end
    end

    caller =
      Task.async(fn ->
        ServerCall.call(address, request, 60_000, :result_unconfirmed, remaining)
      end)

    assert_receive {:lookup_started, lookup}, 5_000
    monitor = Process.monitor(lookup)
    send(caller.pid, {budget, :expire})
    assert {:error, :unavailable} = Task.await(caller)
    assert_receive {:DOWN, ^monitor, :process, ^lookup, :killed}, 5_000
    refute_received {:"$gen_call", _, ^request}
  end

  test "expiry after dispatch leaves all five control results unconfirmed" do
    owner = self()

    for {module, operation, args, request} <- controls() do
      caller = Task.async(fn -> apply(module, operation, [owner | args] ++ [[timeout: 0]]) end)
      assert_receive {:"$gen_call", _, ^request}, 5_000
      assert {:error, :result_unconfirmed} = Task.await(caller)
    end
  end

  test "invalid control timeouts raise before looking up the owner" do
    address = {:via, SlowVia, {self(), self()}}

    for {module, operation, args, _} <- controls(),
        timeout <- [-1, 4_294_967_296, "10"] do
      assert_raise ArgumentError, ~r/call timeout/, fn ->
        apply(module, operation, [address | args] ++ [[timeout: timeout]])
      end
    end

    refute_received {:lookup_started, _}
  end

  test "the dispatched control uses the time remaining after lookup" do
    owner = self()
    address = {:via, SlowVia, {owner, owner}}
    request = {:detach, owner}
    budget = make_ref()

    remaining = fn ->
      send(owner, {budget, :read})
      receive do: ({^budget, remaining} -> remaining)
    end

    caller =
      Task.async(fn ->
        ServerCall.call(address, request, 60_000, :result_unconfirmed, remaining)
      end)

    assert_receive {^budget, :read}, 5_000
    send(caller.pid, {budget, 60_000})
    assert_receive {:lookup_started, lookup}, 5_000
    assert_receive {^budget, :read}, 5_000
    send(caller.pid, {budget, 60_000})
    refute_received {:"$gen_call", _, ^request}
    send(lookup, :resolve)
    assert_receive {^budget, :read}, 5_000
    send(caller.pid, {budget, 1})
    assert_receive {^budget, :read}, 5_000
    send(caller.pid, {budget, 0})
    assert_receive {:"$gen_call", _, ^request}, 5_000
    assert {:error, :result_unconfirmed} = Task.await(caller)
  end

  defp controls do
    reader = self()
    notice = make_ref()
    cursor = "test:1"

    [
      {Server, :ack_events, [notice, cursor], {:ack_events, notice, {:ok, "test", 1}}},
      {Server, :attach, [reader], {:attach, reader}},
      {Server, :detach, [reader], {:detach, reader}},
      {Jobs, :cancel, ["job"], {:cancel, "job"}},
      {MCPServer, :close, ["session", :actor], {:close, "session", :actor}}
    ]
  end
end
