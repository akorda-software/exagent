defmodule ExAgent.Coordination.Actors.CalendarActorTest do
  use ExUnit.Case, async: true

  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.Calendar

  defmodule Ticker do
    @behaviour ExAgent.Coordination.Actor

    @impl true
    def init({observer, expression, time_zone}),
      do: %{observer: observer, expression: expression, time_zone: time_zone, ticks: 0}

    @impl true
    def handle_signal(:started, _, state),
      do: {state, [{:cron, :tick, state.expression, state.time_zone, {:tick, nil}}]}

    def handle_signal(:tick, _, state) do
      send(state.observer, {:tick, DateTime.utc_now()})
      {%{state | ticks: state.ticks + 1}, []}
    end

    def handle_signal(:directive_failed, error, state) do
      send(state.observer, {:rejected, error})
      {state, []}
    end

    def handle_signal(_, _, state), do: {state, []}
  end

  defp runtime do
    suffix = System.unique_integer([:positive])

    runtime = %Actors{
      registry: Module.concat(__MODULE__, :"Registry_#{suffix}"),
      supervisor: Module.concat(__MODULE__, :"Supervisor_#{suffix}"),
      next_fire: Calendar.scheduler(fold: :first, time_zone_database: Tz.TimeZoneDatabase)
    }

    start_supervised!(Supervisor.child_spec({Actors, runtime}, id: runtime.supervisor))
    runtime
  end

  defp tick do
    assert_receive {:tick, at}, 2_500
    at
  end

  test "a cron directive fires through the adapter on separate seconds" do
    runtime = runtime()
    input = {self(), "* * * * * *", "Europe/Madrid"}
    {:ok, _} = Actors.get_or_start(runtime, "ticker", Ticker, input)

    first = tick()
    second = tick()
    assert DateTime.to_unix(second) > DateTime.to_unix(first)
    refute_received {:rejected, _}
    assert {:ok, %{data: %{ticks: ticks}, timers: [:tick]}} = Actors.snapshot(runtime, "ticker")
    assert ticks >= 2
  end

  test "an invalid expression or zone is reported when the directive runs" do
    runtime = runtime()
    {:ok, _} = Actors.start(runtime, "bad", Ticker, {self(), "61 * * * *", "Europe/Madrid"})
    assert_receive {:rejected, %{target: {:timer, :tick}, reason: {:invalid_expression, _}}}

    {:ok, _} = Actors.start(runtime, "zone", Ticker, {self(), "* * * * *", "Mars/Olympus"})

    assert_receive {:rejected,
                    %{target: {:timer, :tick}, reason: {:invalid_time_zone, "Mars/Olympus"}}}

    assert {:ok, %{timers: []}} = Actors.snapshot(runtime, "zone")
  end

  test "a hibernated calendar entry resumes through the adapter" do
    runtime = runtime()
    parent = self()
    {:ok, _} = Actors.start(runtime, "sleeper", Ticker, {self(), "* * * * * *", "Etc/UTC"})
    tick()

    assert :ok =
             Actors.hibernate(runtime, "sleeper", fn checkpoint ->
               send(parent, {:checkpoint, checkpoint})
               :ok
             end)

    assert_receive {:checkpoint, %{calendar: [entry]} = checkpoint}
    assert entry == {:cron, :tick, "* * * * * *", "Etc/UTC", {:tick, nil}}
    flush_ticks()

    {:ok, _} = Actors.thaw(runtime, "sleeper", Ticker, checkpoint)
    tick()
  end

  defp flush_ticks do
    receive do
      {:tick, _} -> flush_ticks()
    after
      0 -> :ok
    end
  end
end
