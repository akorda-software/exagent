defmodule ExAgent.Test.Synchronization do
  @moduledoc false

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
