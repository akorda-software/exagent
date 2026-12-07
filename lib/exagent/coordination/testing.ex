defmodule ExAgent.Coordination.Testing do
  @moduledoc """
  Helpers for testing `ExAgent.Coordination.Actor` callbacks and Bus
  subscribers.

  **Stability — Candidate.**

  `run_handler/3` folds `handle_signal/3` over a list of signals in the
  calling process. It starts no runtime, Registry, timer, job or process, so
  a transition table can be checked as plain data:

      import ExAgent.Coordination.Testing

      test "a paid order asks for one draft" do
        state = OrderActor.init(%{id: "o-1"})

        assert {%{phase: :paid}, [{:job, :draft, "draft", _, []}]} =
                 run_handler(OrderActor, state, started: nil, pay: %{amount: 10})
      end

  The directives are returned, never executed. Test their effects through a
  runtime when they matter: `Actors` validates budgets, runs jobs and reports
  `:directive_failed`, which a pure fold cannot observe.

  `assert_signal/3` waits for a signal that a `ExAgent.Coordination.Bus`
  delivers to a PID subscriber, such as the test process subscribed with
  `Bus.subscribe(bus, pattern, pid: self())`. The Bus monitors the subscriber
  and removes the subscription when the test process exits.

  The module is compiled with the library in every environment, because Mix
  compiles dependencies in `:prod`. `run_handler/3` has no test dependency.
  `assert_signal/3` expands to `ExUnit.Assertions.assert_receive/3` in the
  calling test module and needs `ExUnit.Assertions` imported, as
  `use ExUnit.Case` does. Nothing in the module runs in production unless
  a host calls it. See [Test and generate actors](coordination-actors.md#test-and-generate-actors)
  and [Testing and evaluations](testing.md#test-coordination-actors-without-processes).
  """
  @moduledoc stability: :candidate

  alias ExAgent.Coordination.Signal

  @type signal :: {atom(), term()}

  @doc """
  Applies `callback.handle_signal/3` to each `{type, payload}` in order,
  starting from `state`. Returns the final state and every returned
  directive, concatenated in delivery order.

  A keyword list is accepted, as in `run_handler(M, s, started: nil)`.
  Folding ends after the batch that contains `{:stop, reason}`, because the
  runtime delivers no further signal to a stopping actor; later signals are
  ignored. An invalid signal or callback raises `ArgumentError`, and so does a
  handler result other than `{state, directives}` with a list. Exceptions
  from the handler propagate.
  """
  @spec run_handler(module(), term(), [signal()]) ::
          {term(), [ExAgent.Coordination.Actor.directive()]}
  def run_handler(callback, state, signals) when is_atom(callback) and is_list(signals) do
    unless Code.ensure_loaded?(callback) and function_exported?(callback, :handle_signal, 3) do
      raise ArgumentError, "#{inspect(callback)} does not implement handle_signal/3"
    end

    {state, batches} =
      Enum.reduce_while(signals, {state, []}, fn
        {type, payload}, {state, batches} when is_atom(type) ->
          {state, directives} = handle(callback, type, payload, state)
          batches = [directives | batches]

          if Enum.any?(directives, &match?({:stop, _}, &1)),
            do: {:halt, {state, batches}},
            else: {:cont, {state, batches}}

        other, _ ->
          raise ArgumentError,
                "expected a {type, payload} signal with an atom type, got: #{inspect(other)}"
      end)

    {state, batches |> Enum.reverse() |> Enum.concat()}
  end

  def run_handler(callback, _state, signals) do
    raise ArgumentError,
          "run_handler/3 expects a callback module and a list of signals, got: " <>
            "#{inspect(callback)} and #{inspect(signals)}"
  end

  defp handle(callback, type, payload, state) do
    case callback.handle_signal(type, payload, state) do
      {state, directives} when is_list(directives) ->
        {state, directives}

      other ->
        raise ArgumentError,
              "#{inspect(callback)}.handle_signal(#{inspect(type)}, _, _) must return " <>
                "{state, directives}, got: #{inspect(other)}"
    end
  end

  @doc """
  Asserts that the calling process receives a Bus signal matching `pattern`
  within `timeout` milliseconds, and returns the signal.

  `pattern` is a match pattern for `ExAgent.Coordination.Signal`. A string
  literal matches the signal type exactly. Variables in the pattern are bound
  in the caller, as with `assert_receive/3`. The timeout defaults to ExUnit's
  `:assert_receive_timeout`, and `failure_message` replaces the default one.

      {:ok, _} = Bus.subscribe(MyBus, "order.*", pid: self())
      signal = assert_signal "order.paid"
      assert_signal %Signal{type: "order.shipped", data: %{"id" => ^id}}, 500
  """
  defmacro assert_signal(pattern, timeout \\ nil, failure_message \\ nil) do
    pattern = if is_binary(pattern), do: quote(do: %Signal{type: unquote(pattern)}), else: pattern

    timeout =
      timeout || quote(do: Application.fetch_env!(:ex_unit, :assert_receive_timeout))

    quote do
      {:signal, %Signal{} = signal} =
        ExUnit.Assertions.assert_receive(
          {:signal, unquote(pattern)},
          unquote(timeout),
          unquote(failure_message)
        )

      signal
    end
  end
end
