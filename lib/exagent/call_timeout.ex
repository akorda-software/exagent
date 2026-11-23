defmodule ExAgent.CallTimeout do
  @moduledoc false

  defguard is_finite_timeout(timeout) when timeout in 0..4_294_967_295

  @spec validate!(term()) :: timeout()
  def validate!(timeout) when timeout == :infinity or is_finite_timeout(timeout), do: timeout

  def validate!(_) do
    raise ArgumentError,
          "call timeout must be :infinity or an integer in 0..4294967295 milliseconds"
  end
end
