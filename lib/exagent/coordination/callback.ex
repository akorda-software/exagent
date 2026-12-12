defmodule ExAgent.Coordination.Callback do
  @moduledoc false
  alias ExAgent.Retention

  def invoke(phase, callback, args) do
    case apply(callback, args) do
      {:ok, _} = result -> result
      {:error, reason} -> failure(phase, reason)
      other -> failure(phase, other, :invalid_return)
    end
  rescue
    error -> failure(phase, error, :raised)
  catch
    kind, reason -> failure(phase, {kind, reason}, :raised)
  end

  # Bound the complete live reason so later retention checks preserve its phase.
  def failure(phase, reason, tag \\ nil) do
    wrap = fn value ->
      {:callback_failed, phase, if(tag, do: {tag, value}, else: value)}
    end

    error = wrap.(reason)

    case Retention.check(error, Retention.usage_bytes(), :error) do
      :ok -> {:error, Retention.detach_slices(error)}
      {:error, marker} -> {:error, wrap.(marker)}
    end
  end
end
