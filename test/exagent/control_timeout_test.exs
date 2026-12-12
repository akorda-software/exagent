defmodule ExAgent.ControlTimeoutTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Jobs, RateLimiter, Server, ServerCall}
  alias ExAgent.MCP.Server, as: MCPServer

  defmodule SlowVia do
    def whereis_name({observer, owner}) do
      send(observer, {:lookup_started, self()})

      receive do
        :resolve -> owner
      end
    end
  end

  test "a wait on an absent Jobs registry is a failed read" do
    address = {:via, Registry, {__MODULE__.Missing, "jobs"}}
    assert {:error, :unavailable} = Jobs.wait(address, "job", 1)
  end

  test "Jobs.wait pins a single lookup inside the original wait budget" do
    address = {:via, SlowVia, {self(), self()}}
    caller = Task.async(fn -> Jobs.wait(address, "job", 500) end)
    assert_receive {:lookup_started, lookup}, 1_000
    latest = System.monotonic_time(:millisecond) + 500 + 5_000
    Process.sleep(5)
    send(lookup, :resolve)

    assert_receive {:"$gen_call", from, {:wait, "job", 500, deadline}}, 1_000
    GenServer.reply(from, {:error, :not_found})
    assert Task.await(caller) == {:error, :not_found}
    assert deadline <= latest
    refute_received {:lookup_started, _}
  end

  @tag :wall_clock
  test "a blocked quota registry lookup expires without reserving any capacity" do
    address = {:via, SlowVia, {self(), self()}}

    caller =
      Task.async(fn ->
        deadline = System.monotonic_time(:millisecond) + 200
        RateLimiter.reserve(address, {"provider", "model"}, 1, 1, deadline)
      end)

    assert_receive {:lookup_started, lookup}, 1_000
    ref = Process.monitor(lookup)
    result = Task.yield(caller, 1_000) || Task.shutdown(caller, :brutal_kill)
    assert result == {:ok, {:error, :deadline_exceeded}}
    assert_receive {:DOWN, ^ref, :process, ^lookup, _}, 1_000
    refute_received {:"$gen_call", _, {:reserve, _, _, _, _, _}}
  end

  test "a quota lookup also accepts deadlines beyond a single BEAM timer" do
    limiter =
      start_supervised!({RateLimiter, name: __MODULE__.Limiter, limits: %{"a" => [rpm: 1]}})

    address = {:via, SlowVia, {self(), limiter}}
    deadline = System.monotonic_time(:millisecond) + 4_295_000_000

    caller =
      Task.async(fn ->
        RateLimiter.reserve(address, {"other", "model"}, 1, 1, deadline)
      end)

    assert_receive {:lookup_started, lookup}, 1_000
    send(lookup, :resolve)
    assert {:ok, nil} = Task.await(caller)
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
