defmodule ExAgent.Test.Synchronization do
  @moduledoc false

  import ExUnit.Assertions, only: [assert_receive: 2, flunk: 1]

  def assert_port_closed(port) when is_port(port) do
    ref = Port.monitor(port)
    assert_receive {:DOWN, ^ref, :port, ^port, _}, 1_000
    await_port_removal(port, System.monotonic_time(:millisecond) + 1_000)
  end

  # A closing port can still be visible to Port.info/1 after both its owner
  # and the port itself have signalled DOWN. Check actual removal as well.
  defp await_port_removal(port, deadline) do
    cond do
      is_nil(Port.info(port)) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("port #{inspect(port)} is still visible after DOWN")

      true ->
        Process.sleep(1)
        await_port_removal(port, deadline)
    end
  end

  # Match the actual signal and use the suite's timeout as the failure bound.
  defmacro await_message(pattern) do
    quote do
      require ExUnit.Assertions
      ExUnit.Assertions.assert_receive(unquote(pattern), ExUnit.configuration()[:timeout])
    end
  end

  def await_state(server, predicate) do
    ref = make_ref()

    observe = fn
      owner, {:noreply, state}, _ ->
        if predicate.(state) do
          send(owner, {:fixture_state, ref, state})
          :done
        else
          owner
        end

      owner, _, _ ->
        owner
    end

    :ok = :sys.install(server, {ref, observe, self()}, :infinity)
    # The fixtures' catch-all handle_info/2 leaves state intact.
    send(server, {:fixture_barrier, ref})

    receive do
      {:fixture_state, ^ref, state} -> state
    end
  end
end
