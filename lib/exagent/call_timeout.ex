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

  def remaining(:infinity), do: :infinity
  def remaining(deadline), do: max(0, deadline - System.monotonic_time(:millisecond))
end
