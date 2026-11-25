defmodule ExAgent.OutputSchema.Size do
  @moduledoc false
  alias ExAgent.Tool.JSON

  # Count the compact JSON before copying keys, normalizing values or compiling
  # a validator. JSON.normalize/1 supplies diagnostics for non-JSON values.
  def check(schema) do
    if within?(schema, ExAgent.Retention.control_bytes()) do
      :ok
    else
      JSON.error(
        "",
        "schema",
        "Expected a JSON Schema within #{ExAgent.Retention.control_bytes()} encoded bytes"
      )
    end
  end

  def within?(value, limit) do
    remaining(value, limit)
    true
  catch
    :json_too_large -> false
  end

  def charge(left, bytes) when bytes <= left, do: left - bytes
  def charge(_, _), do: throw(:json_too_large)

  def string_budget(value, left) do
    escapes(value, charge(left, 2 + byte_size(value)))
  end

  def check_integer(n, left) do
    # One base-256 magnitude byte takes more than one decimal digit.
    if :erlang.external_size(n) > left + 8, do: throw(:json_too_large)
  end

  defp remaining(value, left) when is_binary(value), do: string_budget(value, left)

  defp remaining(map, left) when is_non_struct_map(map) do
    n = map_size(map)
    left = charge(left, 2 + n + max(0, n - 1))
    members(:maps.next(:maps.iterator(map)), left)
  end

  defp remaining([], left), do: charge(left, 2)
  defp remaining([_ | _] = list, left), do: elements(list, charge(left, 1))

  defp remaining(n, left) when is_integer(n) do
    check_integer(n, left)
    charge(left, byte_size(Integer.to_string(n)))
  end

  defp remaining(value, left) when is_float(value) or is_boolean(value) or is_nil(value),
    do: charge(left, byte_size(Jason.encode!(value)))

  defp remaining(_, left), do: left

  defp elements([head | tail], left), do: elements(tail, remaining(head, charge(left, 1)))
  defp elements(_, left), do: left

  defp members({key, value, iter}, left) do
    key = if is_atom(key), do: Atom.to_string(key), else: key
    left = remaining(value, remaining(key, left))
    members(:maps.next(iter), left)
  end

  defp members(:none, left), do: left

  defp escapes(<<byte, rest::binary>>, left) when byte in [?", ?\\, 8, 9, 10, 12, 13],
    do: escapes(rest, charge(left, 1))

  defp escapes(<<byte, rest::binary>>, left) when byte < 32, do: escapes(rest, charge(left, 5))
  defp escapes(<<_, rest::binary>>, left), do: escapes(rest, left)
  defp escapes(<<>>, left), do: left
end
