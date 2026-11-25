defmodule ExAgent.Store.Scope do
  @moduledoc false
  alias ExAgent.{RuntimeIdentity, Store}
  alias ExAgent.Server.Snapshot
  alias ExAgent.Store.Inventory
  alias ExAgent.Session.Snapshot, as: SessionSnapshot

  @enforce_keys [:store, :namespace]
  defstruct [:store, :namespace]
  @type t :: %__MODULE__{store: {module(), term()}, namespace: String.t()}

  def save(%__MODULE__{store: {mod, config}, namespace: namespace}, kind, snapshot) do
    {field, codec, save, _load, _delete} = contract(kind)

    with {:ok, key} <- RuntimeIdentity.key(namespace, kind, Map.get(snapshot, field)),
         {:ok, snapshot} <- codec.validate(snapshot, Map.get(snapshot, field)) do
      Store.protect(fn -> apply(mod, save, [config, Map.put(snapshot, field, key)]) end, :save)
    end
  end

  def load(%__MODULE__{store: {mod, config}, namespace: namespace}, kind, id) do
    {field, codec, _save, load, _delete} = contract(kind)

    with {:ok, key} <- RuntimeIdentity.key(namespace, kind, id),
         {:ok, raw} <- Store.protect(fn -> apply(mod, load, [config, key]) end, :load),
         {:ok, snapshot} <- codec.validate(raw, key) do
      # Exact canonical key equality includes namespace, kind and logical ID.
      {:ok, Map.put(snapshot, field, id)}
    end
  end

  def delete(%__MODULE__{store: {mod, config}, namespace: namespace}, kind, id) do
    {_field, _codec, _save, _load, delete} = contract(kind)

    with {:ok, key} <- RuntimeIdentity.key(namespace, kind, id) do
      Store.protect(fn -> apply(mod, delete, [config, key]) end, :save)
    end
  end

  def list({mod, config}, namespace)
      when mod in [Store.Postgres, Store.ETS],
      do: mod.list_agent_snapshots(config, namespace)

  def list({mod, config} = store, namespace) do
    with {:ok, rows} <- Store.protect(fn -> mod.list_agent_snapshots(config) end, :load) do
      Inventory.collect(rows, &load_listed(store, namespace, &1))
    end
  end

  def headers(_store, _namespace, query) when not is_map(query),
    do: {:error, {:invalid_scan, :expected_map}}

  def headers({mod, config} = store, namespace, query) do
    with {:ok, {limit, cursor}} <- ExAgent.Continuation.Storage.scan_query(query),
         {:ok, after_key} <- decode_cursor(cursor, store, namespace),
         true <- Code.ensure_loaded?(mod) and function_exported?(mod, :list_agent_headers, 4),
         {:ok, rows} <-
           Store.protect(
             fn -> mod.list_agent_headers(config, namespace, after_key, limit + 1) end,
             :load
           ) do
      header_page(rows, limit, after_key, store, namespace)
    else
      false -> {:error, :unsupported_store_capability}
      {:error, _} = error -> error
    end
  end

  defp header_page(rows, limit, after_key, store, namespace)
       when is_list(rows) and length(rows) <= limit + 1 do
    {current, rest} = Enum.split(rows, limit)

    with true <- ordered_headers?(rows, after_key),
         {:ok, items} <- Inventory.collect(current, &logical_header(&1, namespace)) do
      cursor =
        if rest != [] do
          id = List.last(current).agent_id
          Base.url_encode64(cursor_digest(store, namespace, id) <> id, padding: false)
        end

      {:ok, %{items: items, cursor: cursor}}
    else
      false -> {:error, :invalid_store_return}
      {:error, _} = error -> error
    end
  end

  defp header_page(_, _, _, _, _), do: {:error, :invalid_store_return}

  defp ordered_headers?([], _), do: true

  defp ordered_headers?([%{agent_id: id} | rest], previous)
       when is_binary(id) and (is_nil(previous) or id > previous),
       do: ordered_headers?(rest, id)

  defp ordered_headers?(_, _), do: false

  defp logical_header(%{agent_id: key, revision: revision, updated_at: %DateTime{} = date}, ns)
       when is_integer(revision) and revision >= 0 do
    with {:ok, id} <- Inventory.logical_id(ns, key),
         true <- String.valid?(id) do
      {:ok, %{agent_id: id, revision: revision, updated_at: date}}
    else
      _ -> {:error, :invalid_store_return}
    end
  end

  defp logical_header(_, _), do: {:error, :invalid_store_return}

  defp decode_cursor(nil, _, _), do: {:ok, nil}

  defp decode_cursor(cursor, store, namespace) do
    with {:ok, <<digest::binary-size(32), id::binary>>} <-
           Base.url_decode64(cursor, padding: false),
         true <- digest == cursor_digest(store, namespace, id) do
      {:ok, id}
    else
      _ -> {:error, :invalid_scan}
    end
  end

  defp cursor_digest(store, namespace, id),
    do:
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({:agent_headers_v1, store, namespace, id}, [:deterministic])
      )

  defp load_listed(store, namespace, %Snapshot{agent_id: key} = row) do
    with {:ok, id} <- Inventory.logical_id(namespace, key),
         {:ok, validated} <- Snapshot.validate(row, key) do
      if is_nil(namespace) do
        {:ok, validated}
      else
        load(%__MODULE__{store: store, namespace: namespace}, :agent, id)
      end
    end
  end

  defp load_listed(_store, _namespace, _), do: {:error, :invalid_snapshot}

  defp contract(:agent),
    do: {:agent_id, Snapshot, :save_agent_snapshot, :load_agent_snapshot, :delete_agent_snapshot}

  defp contract(:session),
    do:
      {:session_id, SessionSnapshot, :save_session_snapshot, :load_session_snapshot,
       :delete_session_snapshot}
end
