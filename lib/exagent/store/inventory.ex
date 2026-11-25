defmodule ExAgent.Store.Inventory do
  @moduledoc false
  alias ExAgent.Continuation.{Record, Storage}
  alias ExAgent.RuntimeIdentity

  # A listing is complete or fails. Only an explicitly excluded row may be skipped.
  def collect(rows, read), do: collect(rows, read, [])

  defp collect([], _read, acc), do: {:ok, Enum.reverse(acc)}

  defp collect([row | rest], read, acc) do
    case read.(row) do
      {:ok, snapshot} -> collect(rest, read, [snapshot | acc])
      :skip -> collect(rest, read, acc)
      {:error, _} = error -> error
    end
  end

  defp collect(_, _read, _acc), do: {:error, :invalid_store_return}

  def logical_id(:all, id) when is_binary(id), do: {:ok, id}

  def logical_id(nil, id) when is_binary(id) do
    if RuntimeIdentity.reserved?(id), do: :skip, else: {:ok, id}
  end

  def logical_id(namespace, key) when is_binary(namespace) do
    case RuntimeIdentity.decode(key) do
      {:ok, {^namespace, :agent, id}} -> {:ok, id}
      _ -> :skip
    end
  end

  def logical_id(_, _), do: {:error, :invalid_snapshot}

  def decode(key, bytes, namespace) do
    with {:ok, id} <- logical_id(namespace, key) do
      bytes = IO.iodata_to_binary(bytes)

      case Storage.snapshot(bytes, :agent, key) do
        {:ok, snapshot} -> {:ok, %{snapshot | agent_id: id}}
        {:error, :atomic_record_required} -> exclude_record(key, bytes)
        {:error, _} = error -> error
      end
    end
  rescue
    ArgumentError -> {:error, :invalid_snapshot}
  end

  defp exclude_record(key, bytes) do
    with {:ok, {_, :agent, _} = identity} <- RuntimeIdentity.decode(key),
         {:ok, _record} <- Record.decode(bytes, identity) do
      :skip
    else
      _ -> {:error, :invalid_record}
    end
  end
end
