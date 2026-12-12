defmodule ExAgent.Coordination.Actors.CalendarActorTest do
  use ExUnit.Case, async: true

  alias ExAgent.CallTimeout
  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.Calendar
  alias ExAgent.Coordination.Actors.Lifecycle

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

    def handle_signal(:direct, directive, state), do: {state, [directive]}

    def handle_signal(_, _, state), do: {state, []}
  end

  defp runtime(
         scheduler \\ Calendar.scheduler(fold: :first, time_zone_database: Tz.TimeZoneDatabase)
       ) do
    suffix = System.unique_integer([:positive])

    runtime = %Actors{
      registry: Module.concat(__MODULE__, :"Registry_#{suffix}"),
      supervisor: Module.concat(__MODULE__, :"Supervisor_#{suffix}"),
      next_fire: scheduler
    }

    start_supervised!(Supervisor.child_spec({Actors, runtime}, id: runtime.supervisor))
    runtime
  end

  defp tick do
    assert_receive {:tick, at}, 2_500
    at
  end

  test "positive delays round up on both sides of the monotonic origin" do
    ms = System.convert_time_unit(1, :millisecond, :native)

    for now <- [-ms - 1, -ms, -1, 0, 1, ms, ms + 1], delay <- [1, 60_000, 4_294_967_296] do
      at = CallTimeout.wake_at(delay, now)
      assert at * ms >= now + delay * ms
      assert (at - 1) * ms < now + delay * ms
      assert CallTimeout.wake_at(0, now) == System.convert_time_unit(now, :native, :millisecond)
    end

    last = System.convert_time_unit(:erlang.system_info(:end_time), :native, :millisecond)
    assert CallTimeout.wake_at(1, (last - 1) * ms) == last
    assert CallTimeout.wake_at(1, (last - 1) * ms + 1) == :infinity
  end

  @tag :wall_clock
  test "an actor timer waits for the full relative delay" do
    for delay <- [1, 2, 5, 10] do
      started = System.monotonic_time()
      ref = Lifecycle.start_timer(delay, :minimum_delay)
      assert_receive {:timeout, ^ref, :minimum_delay}, 1_000
      elapsed = System.monotonic_time() - started
      assert elapsed >= System.convert_time_unit(delay, :millisecond, :native)
    end
  end

  @tag :wall_clock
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

  test "an impossible calendar is rejected before scheduling or claiming a checkpoint" do
    test = self()

    runtime =
      runtime(fn _, _ ->
        send(test, :scheduled)
        {:ok, 60_000}
      end)

    entry = fn id -> {:cron, id, "@daily", "Etc/UTC", {:tick, nil}} end

    for entries <- [
          [entry.(:same), entry.(:same)],
          [entry.(:valid) | :bad_tail],
          Enum.map(1..129, entry)
        ] do
      checkpoint = %{version: 1, data: %{observer: self(), ticks: 0}, calendar: entries}
      assert {:error, :invalid_checkpoint} = Actors.thaw(runtime, :bad, Ticker, checkpoint)
      assert is_nil(Actors.whereis(runtime, :bad))
      refute_received :scheduled
    end

    entries = Enum.map(1..128, entry)
    checkpoint = %{version: 1, data: %{observer: self(), ticks: 0}, calendar: entries}
    assert {:ok, _} = Actors.thaw(runtime, :full, Ticker, checkpoint)
    assert {:ok, %{timers: timers}} = Actors.snapshot(runtime, :full)
    assert Enum.sort(timers) == Enum.to_list(1..128)
  end

  test "a rejected replacement keeps its previous timer and the actor alive" do
    runtime = runtime()
    assert {:ok, actor} = Actors.start(runtime, :timer, Ticker, {self(), "@yearly", "Etc/UTC"})

    for invalid <- [
          {:repeat, :tick, 0, {:tick, nil}},
          {:schedule, :tick, -1, {:tick, nil}},
          {:repeat, :tick, :infinity, {:tick, nil}},
          {:schedule, :tick, 1, :missing_payload},
          {:cron, :tick, "@hourly", "Etc/UTC", {"bad", nil}}
        ] do
      assert {:ok, _} = Actors.call(runtime, :timer, :direct, invalid)
      assert_receive {:rejected, %{target: {:timer, :tick}, reason: :invalid_timer}}, 1_000
      assert actor == Actors.whereis(runtime, :timer)
      assert {:ok, %{timers: [:tick]}} = Actors.snapshot(runtime, :timer)
    end

    assert :ok =
             Actors.hibernate(runtime, :timer, fn checkpoint ->
               assert [{:cron, :tick, "@yearly", "Etc/UTC", {:tick, nil}}] = checkpoint.calendar
               :ok
             end)
  end

  test "a timer beyond the VM horizon remains cancellable" do
    runtime = runtime(fn _, _ -> {:ok, Integer.pow(10, 30)} end)
    assert {:ok, _} = Actors.start(runtime, :far, Ticker, {self(), "@yearly", "Etc/UTC"})
    assert {:ok, %{timers: [:tick]}} = Actors.snapshot(runtime, :far)
    assert {:ok, _} = Actors.call(runtime, :far, :direct, {:cancel_timer, :tick})
    assert {:ok, %{timers: []}} = Actors.snapshot(runtime, :far)
    refute_received {:tick, _}
  end

  test "a failed schedule callback cannot crash the actor or erase a restored entry" do
    for failure <- [fn _, _ -> throw(:lost) end, fn _, _ -> exit(:closed) end] do
      runtime = runtime(failure)
      entry = {:cron, :tick, "@daily", "Etc/UTC", {:tick, nil}}
      checkpoint = %{version: 1, data: %{observer: self(), ticks: 0}, calendar: [entry]}
      assert {:ok, _} = Actors.thaw(runtime, :restored, Ticker, checkpoint)

      assert_receive {:rejected, %{target: {:timer, :tick}, reason: :invalid_calendar_schedule}},
                     1_000

      assert {:ok, %{timers: [:tick]}} = Actors.snapshot(runtime, :restored)
    end
  end

  defp flush_ticks do
    receive do
      {:tick, _} -> flush_ticks()
    after
      0 -> :ok
    end
  end
end
