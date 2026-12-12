defmodule ExAgent.Coordination.Actors.Calendar do
  @moduledoc """
  Compute calendar fire times for the `:next_fire` field of
  `ExAgent.Coordination.Actors`. Install the optional `:crontab` dependency
  to use this module. The host configures the IANA time zone database.

      calendar = Actors.Calendar.new(fold: :first)
      %Actors{registry: MyApp.Registry, supervisor: MyApp.Actors,
              next_fire: Actors.Calendar.scheduler(calendar)}

  An expression has five fields (minute, hour, day, month and weekday) or six
  with a leading seconds field. The nicknames `@yearly`, `@annually`,
  `@monthly`, `@weekly`, `@daily`, `@midnight`, `@hourly` and `@minutely`
  are accepted. Fields match wall time in the given IANA time zone.

  `next_fire/3` returns the first UTC instant strictly after the clock reading.
  A clock reading that falls exactly on a fire time returns the following one.
  Daylight saving transitions follow these rules:

    * **Fold.** When clocks go back, a wall time occurs twice. The required
      `:fold` option selects the occurrence that fires. `:first` fires at the
      earlier, pre-transition instant. `:second` fires at the later one. The
      other occurrence never fires.
    * **Gap.** When clocks go forward, some wall times do not exist. A schedule
      that matches a missing wall time fires once at the transition instant,
      the first wall time after the gap. Several missing matches in the same
      gap produce one fire.

  The result is UTC with second precision. Time zone arguments are case
  sensitive IANA names. Offsets are computed from the configured database.

  `new/1` raises `ArgumentError` for invalid options or a missing capability.
  The `:crontab` dependency and an IANA time zone database must be available.
  Elixir's default `Calendar.UTCOnlyTimeZoneDatabase` is rejected.
  Calls return `{:error, reason}` for an invalid expression or time zone.
  A failing clock callback returns `{:error, :invalid_clock}`.

  The default clock reads system time. A timer measures monotonic time, so a
  system clock step backwards can deliver a timer before its fire instant.
  The next calculation then returns the same instant again. Hosts that need
  at most one delivery per instant should deduplicate by fire time. See
  [Fire actor timers on a calendar](actors.md#fire-actor-timers-on-a-calendar)
  and [Durable calendar work with Oban](coordination-actors.md#durable-calendar-work-with-oban).

  **Stability — Candidate.**
  """
  @moduledoc stability: :candidate

  alias ExAgent.Options

  @label "Actors.Calendar"
  @parser Crontab.CronExpression.Parser
  @scheduler Crontab.Scheduler
  @max_expression 256
  @max_time_zone 64
  @max_attempts 64
  @nicknames ~w(@yearly @annually @monthly @weekly @daily @midnight @hourly @minutely)

  @enforce_keys [:fold, :time_zone_database, :clock]
  defstruct @enforce_keys

  @typedoc "Selects the occurrence of a repeated wall time that fires."
  @type fold :: :first | :second

  @typedoc "Configured adapter returned by `new/1`."
  @opaque t :: %__MODULE__{
            fold: fold(),
            time_zone_database: Calendar.time_zone_database(),
            clock: (-> DateTime.t())
          }

  @typedoc "Reasons returned for a calendar request."
  @type error ::
          {:invalid_expression, String.t()}
          | {:invalid_time_zone, term()}
          | :no_next_fire
          | :invalid_clock

  @doc """
  Configure the adapter.

    * `:fold` (required) is `:first` or `:second`.
    * `:time_zone_database` is a `Calendar.TimeZoneDatabase` module. It
      defaults to `Calendar.get_time_zone_database/0`.
    * `:clock` is a zero-arity function that returns a `DateTime`. It defaults
      to `DateTime.utc_now/0`.

  Raises `ArgumentError` for invalid options, when the optional `:crontab`
  dependency is not loaded or without an IANA time zone database.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts =
      Options.validate!(
        opts,
        @label,
        [:fold, time_zone_database: nil, clock: &DateTime.utc_now/0],
        [:fold]
      )

    Options.check!(opts[:fold] in [:first, :second], @label, :fold, ":first or :second")
    Options.check!(is_function(opts[:clock], 0), @label, :clock, "a zero-arity function")
    database = opts[:time_zone_database] || Calendar.get_time_zone_database()

    Options.check!(
      is_atom(database) and database != Calendar.UTCOnlyTimeZoneDatabase,
      @label,
      :time_zone_database,
      "an IANA time zone database module"
    )

    unless Code.ensure_loaded?(@parser) and Code.ensure_loaded?(@scheduler) do
      raise ArgumentError,
            ~s(Actors.Calendar requires the optional dependency {:crontab, "~> 1.2"}. Add it to your application's deps.)
    end

    unless time_zone_database?(database) do
      raise ArgumentError,
            "Actors.Calendar requires an IANA time zone database. " <>
              "Configure :time_zone_database for :elixir or pass the option."
    end

    %__MODULE__{fold: opts[:fold], time_zone_database: database, clock: opts[:clock]}
  end

  defp time_zone_database?(database) do
    Code.ensure_loaded?(database) and
      function_exported?(database, :time_zone_period_from_utc_iso_days, 2) and
      function_exported?(database, :time_zone_periods_from_wall_datetime, 2)
  end

  @doc """
  Return the first UTC instant after the clock reading that matches
  `expression` in `time_zone`.
  """
  @spec next_fire(t(), String.t(), String.t()) :: {:ok, DateTime.t()} | {:error, error()}
  def next_fire(%__MODULE__{} = calendar, expression, time_zone) do
    with {:ok, fire, _now} <- fire(calendar, expression, time_zone), do: {:ok, fire}
  end

  @doc """
  Return the delay until `next_fire/3` in whole milliseconds, rounded up.
  The delay is at least `1`.
  """
  @spec delay(t(), String.t(), String.t()) :: {:ok, pos_integer()} | {:error, error()}
  def delay(%__MODULE__{} = calendar, expression, time_zone) do
    with {:ok, fire, now} <- fire(calendar, expression, time_zone) do
      microseconds = DateTime.diff(fire, now, :microsecond)
      {:ok, max(1, div(microseconds + 999, 1_000))}
    end
  end

  @doc """
  Return a function for the `:next_fire` field of
  `ExAgent.Coordination.Actors`. Accepts a configured adapter or the options
  of `new/1`, which are validated immediately.
  """
  @spec scheduler(t() | keyword()) :: (String.t(), String.t() ->
                                         {:ok, pos_integer()} | {:error, error()})
  def scheduler(%__MODULE__{} = calendar),
    do: fn expression, time_zone -> delay(calendar, expression, time_zone) end

  def scheduler(opts), do: opts |> new() |> scheduler()

  defp fire(calendar, expression, time_zone) do
    with {:ok, cron} <- parse(expression),
         {:ok, now} <- now(calendar),
         {:ok, local} <- local(now, time_zone, calendar.time_zone_database) do
      from = search_start(calendar, now, local, time_zone)

      with {:ok, fire} <- search(cron, calendar, time_zone, now, from, @max_attempts),
           do: {:ok, fire, now}
    end
  end

  defp parse(expression)
       when is_binary(expression) and byte_size(expression) <= @max_expression do
    if String.valid?(expression) do
      expression |> String.split() |> parse_fields()
    else
      invalid_expression("must be UTF-8")
    end
  end

  defp parse(_), do: invalid_expression("must be a string of at most #{@max_expression} bytes")

  defp parse_fields([nickname]) when nickname in @nicknames, do: crontab(nickname, false)
  defp parse_fields(fields) when length(fields) == 5, do: crontab(Enum.join(fields, " "), false)
  defp parse_fields(fields) when length(fields) == 6, do: crontab(Enum.join(fields, " "), true)
  defp parse_fields(_), do: invalid_expression("expected 5 or 6 fields or a supported nickname")

  defp crontab(expression, extended) do
    case apply(@parser, :parse, [expression, extended]) do
      {:ok, cron} -> {:ok, cron}
      {:error, message} when is_binary(message) -> invalid_expression(message)
      _ -> invalid_expression("not a cron expression")
    end
  rescue
    _ -> invalid_expression("not a cron expression")
  end

  defp invalid_expression(message), do: {:error, {:invalid_expression, message}}

  defp now(calendar) do
    case calendar.clock.() do
      %DateTime{} = now -> {:ok, DateTime.shift_zone!(now, "Etc/UTC")}
      _ -> {:error, :invalid_clock}
    end
  catch
    _, _ -> {:error, :invalid_clock}
  end

  defp local(now, time_zone, database)
       when is_binary(time_zone) and byte_size(time_zone) in 1..@max_time_zone do
    case DateTime.shift_zone(now, time_zone, database) do
      {:ok, local} -> {:ok, local}
      {:error, _} -> {:error, {:invalid_time_zone, time_zone}}
    end
  end

  defp local(_now, time_zone, _database), do: {:error, {:invalid_time_zone, time_zone}}

  # The search runs in wall time from the first second after the clock.
  # When the clock is in the pass of a fold that the policy never fires, the
  # search starts at the first wall time whose selected instant is later.
  defp search_start(calendar, now, local, time_zone) do
    after_now = local |> DateTime.to_naive() |> NaiveDateTime.truncate(:second)
    after_now = NaiveDateTime.add(after_now, 1)
    database = calendar.time_zone_database

    case DateTime.from_naive(DateTime.to_naive(local), time_zone, database) do
      {:ambiguous, first, second} ->
        {current, earlier, later} = {offset(local), offset(first), offset(second)}

        case calendar.fold do
          :second when current == earlier ->
            # The repeated wall times start at the transition.
            now
            |> transition(earlier - later, time_zone, database, :forward)
            |> DateTime.shift_zone!(time_zone, database)
            |> DateTime.to_naive()

          :first when current == later ->
            # The first unambiguous wall time follows the repeated hour.
            now
            |> transition(earlier - later, time_zone, database, :backward)
            |> DateTime.add(earlier, :second)
            |> DateTime.to_naive()

          _ ->
            after_now
        end

      _ ->
        after_now
    end
  end

  # The transition is the first whole second with the post-transition offset.
  # It lies within one fold length after (forward) or before (backward) the
  # clock, and `low` still has the pre-transition offset.
  defp transition(now, fold, time_zone, database, direction) do
    second = DateTime.to_unix(now)

    {low, high} =
      case direction do
        :forward -> {second, second + fold + 1}
        :backward -> {second - fold - 1, second}
      end

    before = offset_at(low, time_zone, database)
    low |> bisect(high, &(offset_at(&1, time_zone, database) != before)) |> DateTime.from_unix!()
  end

  # `changed?` is false at `low` and true at `high`.
  defp bisect(low, high, _changed?) when high - low <= 1, do: high

  defp bisect(low, high, changed?) do
    middle = div(low + high, 2)
    if changed?.(middle), do: bisect(low, middle, changed?), else: bisect(middle, high, changed?)
  end

  defp offset_at(unix, time_zone, database),
    do: unix |> DateTime.from_unix!() |> DateTime.shift_zone!(time_zone, database) |> offset()

  defp offset(%DateTime{utc_offset: utc, std_offset: std}), do: utc + std

  defp search(_cron, _calendar, _time_zone, _now, _from, 0), do: {:error, :no_next_fire}

  defp search(cron, calendar, time_zone, now, from, attempts) do
    with {:ok, wall} <- next_wall(cron, from) do
      case instant(calendar, wall, time_zone) do
        {:ok, fire} ->
          if DateTime.after?(fire, now) do
            {:ok, fire |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second)}
          else
            search(cron, calendar, time_zone, now, NaiveDateTime.add(wall, 1), attempts - 1)
          end

        {:error, _} = error ->
          error
      end
    end
  end

  defp next_wall(cron, from) do
    case apply(@scheduler, :get_next_run_date, [cron, from]) do
      {:ok, %NaiveDateTime{} = wall} -> {:ok, wall}
      _ -> {:error, :no_next_fire}
    end
  end

  defp instant(calendar, wall, time_zone) do
    case DateTime.from_naive(wall, time_zone, calendar.time_zone_database) do
      {:ok, fire} -> {:ok, fire}
      {:ambiguous, first, _second} when calendar.fold == :first -> {:ok, first}
      {:ambiguous, _first, second} -> {:ok, second}
      {:gap, _before, transition} -> {:ok, transition}
      {:error, _} -> {:error, {:invalid_time_zone, time_zone}}
    end
  end
end
