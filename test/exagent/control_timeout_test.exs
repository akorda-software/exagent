defmodule ExAgent.ControlTimeoutTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Jobs, Server}
  alias ExAgent.MCP.Server, as: MCPServer

  defmodule SlowVia do
    def whereis_name({observer, owner}) do
      send(observer, {:lookup_started, self()})

      receive do
        :resolve -> owner
      end
    end
  end

  test "expiry during owner lookup proves no control was dispatched" do
    for {module, operation, args, request} <- controls() do
      observer = self()

      owner =
        spawn(fn ->
          receive do
            {:"$gen_call", _, ^request} -> send(observer, :dispatched)
          end
        end)

      try do
        address = {:via, SlowVia, {observer, owner}}

        caller =
          Task.async(fn -> apply(module, operation, [address | args] ++ [[timeout: 100]]) end)

        assert_receive {:lookup_started, lookup}, 1_000
        monitor = Process.monitor(lookup)
        assert {:error, :unavailable} = Task.await(caller, 1_000)
        assert_receive {:DOWN, ^monitor, :process, ^lookup, _}
        refute_received :dispatched
      after
        Process.exit(owner, :kill)
      end
    end
  end

  test "expiry after dispatch leaves all five control results unconfirmed" do
    for {module, operation, args, request} <- controls() do
      observer = self()

      owner =
        spawn(fn ->
          receive do
            {:"$gen_call", _, ^request} -> send(observer, {:dispatched, self()})
          end

          receive do
            :release -> :ok
          end
        end)

      try do
        assert {:error, :result_unconfirmed} =
                 apply(module, operation, [owner | args] ++ [[timeout: 30]])

        assert_receive {:dispatched, ^owner}
      after
        send(owner, :release)
      end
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
    observer = self()
    owner = spawn(fn -> hold_detach(observer) end)
    address = {:via, SlowVia, {observer, owner}}

    try do
      caller = Task.async(fn -> Server.detach(address, observer, timeout: 1_200) end)

      assert_receive {:lookup_started, lookup}, 500
      refute_receive {:dispatched, ^owner}, 600
      send(lookup, :resolve)
      assert_receive {:dispatched, ^owner}, 300
      assert {:ok, {:error, :result_unconfirmed}} = Task.yield(caller, 900)
    after
      send(owner, :release)
    end
  end

  defp hold_detach(observer) do
    receive do
      {:"$gen_call", _, {:detach, ^observer}} ->
        send(observer, {:dispatched, self()})

      :release ->
        exit(:normal)
    end

    receive do
      :release -> :ok
    end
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
