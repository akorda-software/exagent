defmodule ExAgent.Retention.Marker do
  @moduledoc false

  @boundaries ~w(response tool_return usage history input projection hook output error stream checkpoint)

  def validate!(nil), do: nil

  def validate!(%{"version" => 1, "boundary" => b, "bytes" => n, "limit" => l} = m)
      when map_size(m) == 4 and b in @boundaries and is_integer(n) and n >= 0 and
             is_integer(l) and l >= 0,
      do: m

  def validate!(_), do: raise(ArgumentError, "invalid payload omission marker")
end
