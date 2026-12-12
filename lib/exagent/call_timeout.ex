defmodule ExAgent.CallTimeout do
  @moduledoc false

  @spec default() :: pos_integer()
  def default, do: 5_000

  @spec from_opts!(term(), String.t(), timeout()) :: timeout()
  def from_opts!(opts, label, default \\ default()) do
    opts = ExAgent.Options.validate!(opts, label, timeout: default)
    validate!(opts[:timeout])
  end

  defguard is_finite_timeout(timeout) when timeout in 0..4_294_967_295

  @spec validate!(term()) :: timeout()
  def validate!(timeout) when timeout == :infinity or is_finite_timeout(timeout), do: timeout

  def validate!(_) do
    raise ArgumentError,
          "call timeout must be :infinity or an integer in 0..4294967295 milliseconds"
  end

  def deadline(:infinity), do: :infinity
  def deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  # Install this as an absolute monotonic timer. A relative delay can become
  # unrepresentable between this check and the call into OTP.
  def timer_deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: bounded_timer(deadline(timeout))

  # A scheduled wake-up must wait at least the requested interval. Rounding
  # the start down can wake a cron actor just before the chosen instant and
  # select that instant twice. Unit conversion floors even for negative
  # monotonic times, so negating both sides rounds the start up.
  def wake_at(delay, now \\ System.monotonic_time())

  def wake_at(0, now), do: bounded_timer(System.convert_time_unit(now, :native, :millisecond))

  def wake_at(delay, now) when is_integer(delay) and delay > 0 do
    start = -System.convert_time_unit(-now, :native, :millisecond)
    bounded_timer(start + delay)
  end

  defp bounded_timer(at) do
    last = System.convert_time_unit(:erlang.system_info(:end_time), :native, :millisecond)
    if at > last, do: :infinity, else: at
  end

  def remaining(:infinity), do: :infinity
  def remaining(clock) when is_function(clock, 0), do: clock.()
  def remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))
end
