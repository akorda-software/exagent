defmodule ExAgent.Coordination.Actors.CalendarTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.Coordination.Actors.Calendar

  @database Tz.TimeZoneDatabase

  defp calendar(fold, now),
    do: Calendar.new(fold: fold, time_zone_database: @database, clock: fn -> now end)

  defp fire(fold, now, expression, time_zone) do
    {:ok, at} = Calendar.next_fire(calendar(fold, now), expression, time_zone)
    at
  end

  describe "daylight saving vectors" do
    # Columns: expression, zone, clock, fold :first, fold :second, and the
    # instant chosen by an independent cron scheduler
    # with the same Tz database.
    @vectors [
      # Madrid repeats 02:00-03:00 on 2026-10-25 (CEST to CET).
      {"30 2 * * *", "Europe/Madrid", ~U[2026-10-24 12:00:00Z], ~U[2026-10-25 00:30:00Z],
       ~U[2026-10-25 01:30:00Z], ~U[2026-10-25 01:30:00Z]},
      # 02:45 CEST, after the first 02:30 but before the repeated one.
      {"30 2 * * *", "Europe/Madrid", ~U[2026-10-25 00:45:00Z], ~U[2026-10-26 01:30:00Z],
       ~U[2026-10-25 01:30:00Z], ~U[2026-10-26 01:30:00Z]},
      {"30 2 * * *", "Europe/Madrid", ~U[2026-10-25 01:30:00Z], ~U[2026-10-26 01:30:00Z],
       ~U[2026-10-26 01:30:00Z], ~U[2026-10-26 01:30:00Z]},
      # 02:10 CEST: `:second` fires at the start of the repeated hour.
      {"*/20 * * * *", "Europe/Madrid", ~U[2026-10-25 00:10:00Z], ~U[2026-10-25 00:20:00Z],
       ~U[2026-10-25 01:00:00Z], ~U[2026-10-25 01:20:00Z]},
      # 02:10 CET: `:first` skips the repeated hour.
      {"*/20 * * * *", "Europe/Madrid", ~U[2026-10-25 01:10:00Z], ~U[2026-10-25 02:00:00Z],
       ~U[2026-10-25 01:20:00Z], ~U[2026-10-25 01:20:00Z]},
      # Madrid skips 02:00-03:00 on 2026-03-29: the gap fires at 03:00 CEST.
      {"30 2 * * *", "Europe/Madrid", ~U[2026-03-28 12:00:00Z], ~U[2026-03-29 01:00:00Z],
       ~U[2026-03-29 01:00:00Z], ~U[2026-03-30 00:30:00Z]},
      {"*/20 * * * *", "Europe/Madrid", ~U[2026-03-29 00:50:00Z], ~U[2026-03-29 01:00:00Z],
       ~U[2026-03-29 01:00:00Z], ~U[2026-03-29 01:20:00Z]},
      # New York repeats 01:00-02:00 on 2026-11-01 and skips 02:00-03:00 on 2026-03-08.
      {"30 1 * * *", "America/New_York", ~U[2026-10-31 12:00:00Z], ~U[2026-11-01 05:30:00Z],
       ~U[2026-11-01 06:30:00Z], ~U[2026-11-01 06:30:00Z]},
      {"30 1 * * *", "America/New_York", ~U[2026-11-01 05:45:00Z], ~U[2026-11-02 06:30:00Z],
       ~U[2026-11-01 06:30:00Z], ~U[2026-11-02 06:30:00Z]},
      {"30 2 * * *", "America/New_York", ~U[2026-03-07 12:00:00Z], ~U[2026-03-08 07:00:00Z],
       ~U[2026-03-08 07:00:00Z], ~U[2026-03-09 06:30:00Z]},
      # Every second through the Madrid fold: that scheduler moves to the repeated hour
      # from the first pass and exhausts its eight attempts in the second.
      {"* * * * * *", "Europe/Madrid", ~U[2026-10-25 00:10:00Z], ~U[2026-10-25 00:10:01Z],
       ~U[2026-10-25 01:00:00Z], ~U[2026-10-25 01:10:00Z]},
      {"* * * * * *", "Europe/Madrid", ~U[2026-10-25 01:10:00Z], ~U[2026-10-25 02:00:00Z],
       ~U[2026-10-25 01:10:01Z], {:error, :schedule_resolution_limit}},
      # Lord Howe repeats 01:30-02:00 and skips 02:00-02:30.
      {"*/20 * * * *", "Australia/Lord_Howe", ~U[2026-04-04 14:50:00Z], ~U[2026-04-04 15:30:00Z],
       ~U[2026-04-04 15:10:00Z], ~U[2026-04-04 15:30:00Z]},
      {"15 2 * * *", "Australia/Lord_Howe", ~U[2026-10-03 12:00:00Z], ~U[2026-10-03 15:30:00Z],
       ~U[2026-10-03 15:30:00Z], ~U[2026-10-04 15:15:00Z]}
    ]

    test "fold and gap follow the documented policies" do
      for {expression, time_zone, now, first, second, _reference} <- @vectors do
        assert fire(:first, now, expression, time_zone) == first
        assert fire(:second, now, expression, time_zone) == second
      end
    end

    test "both folds fire once per day across the repeated hour" do
      for fold <- [:first, :second] do
        fires =
          Stream.iterate(~U[2026-10-24 12:00:00Z], &fire(fold, &1, "30 2 * * *", "Europe/Madrid"))
          |> Enum.take(4)
          |> tl()

        assert Enum.map(fires, &DateTime.to_date/1) ==
                 [~D[2026-10-25], ~D[2026-10-26], ~D[2026-10-27]]
      end
    end
  end

  describe "expressions" do
    test "five fields, six fields with seconds and nicknames" do
      now = ~U[2026-06-01 10:00:15.250000Z]
      assert fire(:first, now, "0 * * * *", "Etc/UTC") == ~U[2026-06-01 11:00:00Z]
      assert fire(:first, now, "*/15 * * * * *", "Etc/UTC") == ~U[2026-06-01 10:00:30Z]
      assert fire(:first, now, "  0  12   * * MON-FRI ", "Etc/UTC") == ~U[2026-06-01 12:00:00Z]
      assert fire(:first, now, "@hourly", "Europe/Madrid") == ~U[2026-06-01 11:00:00Z]
      assert fire(:first, now, "@daily", "America/New_York") == ~U[2026-06-02 04:00:00Z]
    end

    test "a clock on a fire returns the following one" do
      assert fire(:first, ~U[2026-06-01 10:00:00Z], "0 * * * *", "Etc/UTC") ==
               ~U[2026-06-01 11:00:00Z]

      assert fire(:second, ~U[2026-06-01 10:00:15Z], "*/15 * * * * *", "Europe/Madrid") ==
               ~U[2026-06-01 10:00:30Z]

      assert fire(:first, ~U[2026-06-01 09:59:59.999999Z], "0 * * * *", "Etc/UTC") ==
               ~U[2026-06-01 10:00:00Z]
    end

    test "invalid expressions and zones are rejected at the call" do
      calendar = calendar(:first, ~U[2026-06-01 10:00:00Z])

      for expression <- [
            "",
            "* * * *",
            "* * * * * * *",
            "61 * * * *",
            "* * * * MON-XYZ",
            "@reboot",
            "@secondly",
            "@unknown",
            <<0xFF, " * * * *">>,
            String.duplicate("1,", 200) <> "1 * * * *",
            :hourly,
            nil
          ] do
        assert {:error, {:invalid_expression, message}} =
                 Calendar.next_fire(calendar, expression, "Etc/UTC")

        assert is_binary(message)
      end

      for time_zone <- ["Mars/Olympus", "europe/madrid", "", nil, :utc, String.duplicate("a", 65)] do
        assert Calendar.next_fire(calendar, "0 * * * *", time_zone) ==
                 {:error, {:invalid_time_zone, time_zone}}
      end

      assert Calendar.next_fire(calendar, "0 0 30 2 *", "Etc/UTC") == {:error, :no_next_fire}
    end
  end

  describe "configuration" do
    test "a failing clock returns a typed error" do
      for clock <- [
            fn -> raise "unavailable" end,
            fn -> exit(:closed) end,
            fn -> throw(:lost) end
          ] do
        cal = Calendar.new(fold: :first, time_zone_database: @database, clock: clock)
        assert Calendar.next_fire(cal, "@daily", "Etc/UTC") == {:error, :invalid_clock}
        assert Calendar.delay(cal, "@daily", "Etc/UTC") == {:error, :invalid_clock}
      end
    end

    test "invalid options raise before any call" do
      for {opts, message} <- [
            {[], "missing required Actors.Calendar options: [:fold]"},
            {[fold: :both, time_zone_database: @database], "option :fold"},
            {[fold: :first, time_zone_database: @database, clock: & &1], "option :clock"},
            {[fold: :first, time_zone_database: @database, wrap: true], "[:wrap]"},
            {[fold: :first, time_zone_database: "Tz"], "option :time_zone_database"}
          ] do
        assert_raise ArgumentError, ~r/#{Regex.escape(message)}/, fn -> Calendar.new(opts) end
      end
    end

    test "configuring without a time zone database raises" do
      # The test environment keeps Elixir's default UTC-only database.
      assert Elixir.Calendar.get_time_zone_database() == Elixir.Calendar.UTCOnlyTimeZoneDatabase

      for opts <- [
            [fold: :first],
            [fold: :first, time_zone_database: Elixir.Calendar.UTCOnlyTimeZoneDatabase]
          ] do
        assert_raise ArgumentError, ~r/time_zone_database/, fn -> Calendar.new(opts) end
        assert_raise ArgumentError, ~r/time_zone_database/, fn -> Calendar.scheduler(opts) end
      end

      assert_raise ArgumentError, ~r/requires an IANA time zone database/, fn ->
        Calendar.new(fold: :first, time_zone_database: String)
      end
    end

    test "the clock is injectable and checked at the call" do
      madrid = DateTime.shift_zone!(~U[2026-06-01 10:00:00Z], "Europe/Madrid", @database)
      assert fire(:first, madrid, "0 * * * *", "Etc/UTC") == ~U[2026-06-01 11:00:00Z]

      calendar = Calendar.new(fold: :first, time_zone_database: @database, clock: fn -> :now end)
      assert Calendar.next_fire(calendar, "0 * * * *", "Etc/UTC") == {:error, :invalid_clock}
    end
  end

  describe "actor scheduler" do
    test "returns the positive millisecond delay the actor runtime expects" do
      now = ~U[2026-06-01 10:00:00.000001Z]
      scheduler = Calendar.scheduler(calendar(:second, now))
      assert scheduler.("1 10 * * *", "Etc/UTC") == {:ok, 60_000}
      assert scheduler.("* * * * * *", "Europe/Madrid") == {:ok, 1_000}

      scheduler =
        Calendar.scheduler(
          fold: :second,
          time_zone_database: @database,
          clock: fn -> ~U[2026-06-01 10:00:00.999999Z] end
        )

      assert scheduler.("* * * * * *", "Etc/UTC") == {:ok, 1}
      assert {:error, {:invalid_expression, _}} = scheduler.("nope", "Etc/UTC")
    end
  end

  describe "fire oracle" do
    # UTC transitions in 2026; each one is asserted below.
    @transitions [
      {"Europe/Madrid", ~U[2026-03-29 01:00:00Z]},
      {"Europe/Madrid", ~U[2026-10-25 01:00:00Z]},
      {"America/New_York", ~U[2026-03-08 07:00:00Z]},
      {"America/New_York", ~U[2026-11-01 06:00:00Z]},
      {"Australia/Lord_Howe", ~U[2026-04-04 15:00:00Z]},
      {"Australia/Lord_Howe", ~U[2026-10-03 15:30:00Z]}
    ]
    @expressions [
      "*/20 * * * *",
      "0 * * * *",
      "30 2 * * *",
      "30 1 * * *",
      "0 2 * * *",
      "15,45 1-3 * * *",
      "*/7 0-4 * * *"
    ]

    test "the vectors are transitions" do
      for {time_zone, at} <- @transitions do
        refute offset(DateTime.add(at, -1), time_zone) == offset(at, time_zone)
      end
    end

    property "the result is the first fire strictly after the clock" do
      check all(
              {time_zone, transition} <- member_of(@transitions),
              shift <-
                one_of([
                  integer((-3 * 3_600_000_000)..(3 * 3_600_000_000)),
                  integer((-30 * 3_600_000_000)..(30 * 3_600_000_000))
                ]),
              expression <- member_of(@expressions),
              fold <- member_of([:first, :second]),
              max_runs: 150
            ) do
        now = DateTime.add(transition, shift, :microsecond)
        at = fire(fold, now, expression, time_zone)
        cron = Crontab.CronExpression.Parser.parse!(expression)

        assert DateTime.after?(at, now)
        assert fire?(cron, fold, time_zone, at)

        first_minute =
          now |> DateTime.truncate(:second) |> Map.put(:second, 0) |> DateTime.add(60)

        first_minute
        |> Stream.iterate(&DateTime.add(&1, 60))
        |> Stream.take_while(&DateTime.before?(&1, at))
        |> Enum.each(&refute(fire?(cron, fold, time_zone, &1), "skipped #{&1}"))
      end
    end
  end

  # An instant fires when its wall time matches and the fold policy selects
  # it, or when it ends a gap that contains a matching wall time.
  defp fire?(cron, fold, time_zone, instant) do
    wall = instant |> DateTime.shift_zone!(time_zone, @database) |> DateTime.to_naive()

    selected? =
      Crontab.DateChecker.matches_date?(cron, wall) and
        case DateTime.from_naive(wall, time_zone, @database) do
          {:ok, at} -> DateTime.compare(at, instant) == :eq
          {:ambiguous, first, _} when fold == :first -> DateTime.compare(first, instant) == :eq
          {:ambiguous, _, second} -> DateTime.compare(second, instant) == :eq
        end

    before = instant |> DateTime.add(-1) |> DateTime.shift_zone!(time_zone, @database)
    gap = div(offset(instant, time_zone) - offset(before), 60)

    selected? or
      (gap > 0 and
         Enum.any?(1..gap, fn minute ->
           Crontab.DateChecker.matches_date?(cron, NaiveDateTime.add(wall, -60 * minute))
         end))
  end

  defp offset(instant, time_zone),
    do: instant |> DateTime.shift_zone!(time_zone, @database) |> offset()

  defp offset(%DateTime{utc_offset: utc, std_offset: std}), do: utc + std
end
