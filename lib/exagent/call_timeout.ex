defmodule ExAgent.CallTimeout do
  @moduledoc false

  @spec default() :: pos_integer()
  def default, do: 5_000

  defguard is_finite_timeout(timeout) when timeout in 0..4_294_967_295

  @spec validate!(term()) :: timeout()
  def validate!(timeout) when timeout == :infinity or is_finite_timeout(timeout), do: timeout

  def validate!(_) do
    raise ArgumentError,
          "call timeout must be :infinity or an integer in 0..4294967295 milliseconds"
  end
end
