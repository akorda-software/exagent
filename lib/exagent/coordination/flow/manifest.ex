defmodule ExAgent.Coordination.Flow.Manifest do
  @moduledoc false

  alias ExAgent.Continuation.Record
  alias ExAgent.Tool.JSON

  @max_items 32
  @max_bytes 65_536

  def max_items, do: @max_items
  def item_limit?(n), do: n in 1..@max_items

  def normalize(items, limit) do
    with :ok <- count(items, limit, limit),
         {:ok, normalized} <- normalize_items(items, 0, MapSet.new(), []),
         {:ok, bytes} <- Jason.encode_to_iodata(normalized) do
      if IO.iodata_length(bytes) <= @max_bytes,
        do: {:ok, normalized},
        else: {:error, {:flow_manifest_bytes_limit, @max_bytes}}
    end
  end

  def valid?(items, limit), do: normalize(items, limit) === {:ok, items}

  def prompt(input) when is_binary(input), do: input

  def prompt(input) do
    {:ok, prompt} = Record.canonical(input)
    prompt
  end

  defp count([], _, _), do: :ok
  defp count([_ | _], 0, limit), do: {:error, {:flow_manifest_limit, limit}}
  defp count([_ | rest], left, limit), do: count(rest, left - 1, limit)
  defp count(_, _, _), do: {:error, {:invalid_flow_manifest, :invalid_list}}

  defp normalize_items([], _, _, acc), do: {:ok, Enum.reverse(acc)}

  defp normalize_items([item | rest], index, seen, acc) do
    with {:ok, %{"id" => id} = item} <- JSON.normalize(item),
         true <- Record.exact?(item, ~w(id input)) and Record.text?(id),
         false <- MapSet.member?(seen, id) do
      normalize_items(rest, index + 1, MapSet.put(seen, id), [item | acc])
    else
      true -> {:error, {:invalid_flow_manifest, {:duplicate_id, index}}}
      _ -> {:error, {:invalid_flow_manifest, {:invalid_item, index}}}
    end
  end
end
