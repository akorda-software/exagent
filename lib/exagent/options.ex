defmodule ExAgent.Options do
  @moduledoc false

  # Keep enumeration lazy so struct! can reject an unknown field immediately.
  def unique(opts, label) do
    Stream.transform(opts, %{}, fn
      {key, _}, seen when is_map_key(seen, key) ->
        raise ArgumentError, "duplicate #{label} option: #{inspect(key)}"

      {key, _} = pair, seen ->
        {[pair], Map.put(seen, key, true)}
    end)
  end
end
