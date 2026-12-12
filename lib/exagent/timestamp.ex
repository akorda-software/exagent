defmodule ExAgent.Timestamp do
  @moduledoc false

  # A UTC-to-UTC shift returns its input unchanged, even for an incomplete
  # struct. Validate fields before retaining a message or dispatching a
  # signal. Never call a calendar supplied by a message in the Journal.
  @fields map_size(struct(DateTime))

  def valid?(%DateTime{microsecond: {us, precision}} = t)
      when map_size(t) == @fields and is_integer(t.year) and is_integer(t.month) and
             is_integer(t.day) and is_integer(t.hour) and is_integer(t.minute) and
             is_integer(t.second) and us in 0..999_999 and precision in 0..6 and
             is_integer(t.utc_offset) and is_integer(t.std_offset) and is_binary(t.time_zone) and
             is_binary(t.zone_abbr) and is_atom(t.calendar) do
    t.time_zone != "" and String.valid?(t.time_zone) and String.valid?(t.zone_abbr) and
      (t.time_zone != "Etc/UTC" or (t.utc_offset == 0 and t.std_offset == 0)) and
      (t.utc_offset + t.std_offset) in -86_399..86_399 and
      valid_calendar_fields?(t)
  end

  def valid?(_), do: false

  defp valid_calendar_fields?(%{calendar: Calendar.ISO} = t),
    do:
      Calendar.ISO.valid_date?(t.year, t.month, t.day) and
        Calendar.ISO.valid_time?(t.hour, t.minute, t.second, t.microsecond) and
        portable_year?(t)

  defp valid_calendar_fields?(%{calendar: other}),
    do: function_exported?(other, :valid_date?, 3) and function_exported?(other, :valid_time?, 4)

  # The ISO reader accepts four digits and normalizes to UTC. The offset
  # can change the year at the two ends of the representable range.
  defp portable_year?(%{year: year}) when year in -9998..9998, do: true

  defp portable_year?(t) do
    t.year in [-9999, 9999] and
      DateTime.shift_zone!(t, "Etc/UTC", Calendar.UTCOnlyTimeZoneDatabase).year in -9999..9999
  end

  def encode!(time) do
    unless valid?(time), do: raise(ArgumentError, "invalid message timestamp")

    # Display precision can hide measured microseconds. Historical offsets
    # in seconds would also be truncated to minutes by the ISO formatter.
    {us, precision} = time.microsecond

    time =
      if rem(us, Integer.pow(10, 6 - precision)) == 0,
        do: time,
        else: %{time | microsecond: {us, 6}}

    if rem(time.utc_offset + time.std_offset, 60) == 0,
      do: DateTime.to_iso8601(time),
      else: DateTime.to_iso8601(time, :extended, 0)
  end
end
