defmodule ExAgent.Store.ETS do
  @moduledoc """
  In-process, ETS-backed `ExAgent.Store` implementation (dev/test default).

  A supervised `ExAgent.Store.ETS` GenServer owns a public, named ETS table
  (default name `ExAgent.Store.ETS`, started by the application supervisor), so
  the table outlives any single `ExAgent.Server` crash and snapshots survive a
  restart. Mutations are serialized by the owner, including legacy writes; record
  deadlines are checked after waiting in that owner's mailbox. Reads use ETS.
  The owner is registered locally under the table name. Connected nodes keep
  independent owners and data; this store does not replicate snapshots.

  ## Portability (the important bit)

  Even though ETS can hold arbitrary Erlang terms, this implementation
  **round-trips snapshots through JSON** (`Snapshot.serialize/1`), never
  `term_to_binary`. That enforces two things `ExAgent.Store.Postgres` relies
  on too:

    1. the stored shape is portable (JSON, not opaque binaries), and
    2. non-serializable values (pids, function captures) are refused
       at write time — `Jason.encode!` raises rather than persisting junk.

  Use it as `store: :ets` on `ExAgent.Server` / `ExAgent.AgentSupervisor`.
  JSON does not redact secret strings. Data survives a conversation owner restart
  while the ETS table owner lives, not table-owner or VM loss.
  """

  use GenServer

  @behaviour ExAgent.Store

  alias ExAgent.Server.{Admission, Snapshot}
  alias ExAgent.Session.Snapshot, as: SessionSnapshot
  alias ExAgent.Continuation.{Record, Storage, Transition}

  # ---------------------------------------------------------------------------
  # GenServer (owns the table)
  # ---------------------------------------------------------------------------

  @doc """
  Start a linked owner and its snapshot table. The only option, `:name`,
  names both the local process and table, and defaults to this module.
  Supervise each instance as `{ExAgent.Store.ETS, name: MyApp.Snapshots}`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    table = ExAgent.Options.ets_name!(opts, __MODULE__)
    GenServer.start_link(__MODULE__, table, name: table)
  end

  @doc "Build a child specification with ID `{ExAgent.Store.ETS, name}`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name = ExAgent.Options.ets_name!(opts, __MODULE__)
    %{id: {__MODULE__, name}, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  @impl true
  def init(table) do
    :ets.new(table, [:ordered_set, :public, :named_table])
    headers = :ets.new(:agent_headers, [:ordered_set, :private])
    {:ok, {table, headers}}
  end

  # ---------------------------------------------------------------------------
  # ExAgent.Store — agents
  # ---------------------------------------------------------------------------

  @impl true
  def save_agent_snapshot(table, %Snapshot{} = snap) do
    with {:ok, binary} <- Storage.encode_snapshot(snap),
         do: legacy_write(table, {:agent, snap.agent_id}, binary, snap.revision)
  end

  @impl true
  def load_agent_snapshot(table, agent_id) do
    case :ets.lookup(table, {:agent, agent_id}) do
      [{_, binary}] ->
        case Storage.snapshot(binary, :agent, agent_id) do
          {:ok, %Snapshot{} = snap} -> {:ok, snap}
          {:error, _} = e -> e
        end

      [] ->
        {:error, :not_found}
    end
  end

  @impl true
  def list_agent_snapshots(table), do: list_agent_snapshots(table, :all)

  @doc false
  def list_agent_snapshots(table, namespace) do
    # Match the physical key independently of the row arity so that malformed
    # objects in the requested inventory also reach the reader.
    physical = {:element, 1, :"$_"}
    key = {:element, 2, physical}
    guards = [{:==, {:tuple_size, physical}, 2}, {:==, {:element, 1, physical}, :agent}]

    rows = :ets.select(table, [{:_, guards ++ inventory_guards(namespace, key), [:"$_"]}])

    ExAgent.Store.Inventory.collect(rows, fn
      {{:agent, key}, bytes} -> ExAgent.Store.Inventory.decode(key, bytes, namespace)
      _ -> {:error, :invalid_snapshot}
    end)
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp inventory_guards(:all, _key), do: []

  defp inventory_guards(nil, key) do
    prefix = ExAgent.RuntimeIdentity.reserved_prefix()
    size = byte_size(prefix)

    unreserved =
      {:orelse, {:<, {:byte_size, key}, size}, {:"=/=", {:binary_part, key, 0, size}, prefix}}

    [{:orelse, {:not, {:is_binary, key}}, unreserved}]
  end

  defp inventory_guards(namespace, key) do
    prefix = ExAgent.RuntimeIdentity.namespace_prefix(namespace)
    [{:"=:=", {:binary_part, key, 0, byte_size(prefix)}, prefix}]
  end

  @impl true
  def list_agent_headers(table, namespace, after_key, count) when count in 1..101 do
    case :ets.info(table, :owner) do
      :undefined ->
        {:error, :unavailable}

      _ ->
        case record_owner(table) do
          nil -> {:error, :unsupported_store_capability}
          owner -> GenServer.call(owner, {:headers, namespace, after_key, count})
        end
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @impl true
  def delete_agent_snapshot(table, agent_id) do
    legacy_write(table, {:agent, agent_id}, nil)
  end

  # ---------------------------------------------------------------------------
  # ExAgent.Store — sessions. Stored as JSON keyed by session_id, round-tripping
  # through Session.Snapshot.serialize/deserialize (strict JSON, no opaque
  # terms — same rule as agent snapshots).
  # ---------------------------------------------------------------------------

  @impl true
  def save_session_snapshot(table, %SessionSnapshot{} = snap) do
    with {:ok, binary} <- Storage.encode_snapshot(snap),
         do: legacy_write(table, {:session, snap.session_id}, binary)
  end

  @impl true
  def load_session_snapshot(table, session_id) do
    case :ets.lookup(table, {:session, session_id}) do
      [{_, binary}] ->
        case Storage.snapshot(binary, :session, session_id) do
          {:ok, %SessionSnapshot{} = snap} -> {:ok, snap}
          {:error, _} = e -> e
        end

      [] ->
        {:error, :not_found}
    end
  end

  @impl true
  def delete_session_snapshot(table, session_id) do
    legacy_write(table, {:session, session_id}, nil)
  end

  @impl true
  def capabilities(table),
    do: %{
      snapshot_cas: true,
      continuation: if(record_owner(table), do: :atomic, else: :none),
      durability: :ephemeral
    }

  @impl true
  def load_record(table, key) do
    with {:ok, physical} <- Record.key(key),
         {:ok, record} <- Storage.record(lookup(table, physical), key) do
      if is_nil(record), do: {:error, :not_found}, else: {:ok, record}
    end
  end

  @impl true
  def turn_admission(table, {namespace, id}, key, action) do
    case record_owner(table) do
      nil ->
        {:error, :unsupported_store_capability}

      owner ->
        with {:ok, encoded} <- ExAgent.RuntimeIdentity.key(namespace, :agent, id) do
          GenServer.call(owner, {:turn_admission, {:admission, encoded}, key, action})
        end
    end
  end

  @impl true
  def transition(table, key, expected, command) do
    case record_owner(table) do
      nil -> {:error, :unsupported_store_capability}
      owner -> GenServer.call(owner, {:transition, key, expected, command})
    end
  end

  # Raw ETS tids are an existing snapshot-only consumer (framework evals). They
  # do not gain atomic continuation capabilities without our serialized owner.
  # Compare-and-swap preserves their snapshot API without a check/write gap that
  # could overwrite a record inserted through a different configuration.
  defp legacy_write(table, key, bytes, revision \\ nil) do
    case record_owner(table) do
      nil -> legacy_cas(table, key, bytes, 20)
      owner -> GenServer.call(owner, {:legacy, key, bytes, revision})
    end
  end

  defp legacy_cas(_, _, _, 0), do: {:error, :conflict}

  defp legacy_cas(table, key, bytes, attempts) do
    current = lookup(table, key)

    with :ok <- snapshot_writable(current, bytes) do
      changed =
        case {current, bytes} do
          {nil, nil} ->
            true

          {nil, value} ->
            :ets.insert_new(table, {key, value})

          {old, nil} ->
            :ets.select_delete(table, [{{key, old}, [], [true]}]) == 1

          {old, value} ->
            :ets.select_replace(table, [{{key, old}, [], [{:const, {key, value}}]}]) == 1
        end

      if changed, do: :ok, else: legacy_cas(table, key, bytes, attempts - 1)
    end
  end

  defp record_owner(table) do
    name = :ets.info(table, :name)
    owner = Process.whereis(name)

    if is_pid(owner) and :ets.info(table, :owner) == owner and
         :ets.info(table, :type) == :ordered_set, do: owner, else: nil
  end

  defp snapshot_writable(nil, _), do: :ok
  defp snapshot_writable(current, nil), do: Storage.legacy_writable(current)

  defp snapshot_writable(current, candidate) do
    case Jason.decode(current) do
      {:ok, %{"record_version" => _}} ->
        {:error, :atomic_record_required}

      {:ok, stored} when is_map(stored) ->
        previous = Map.get(stored, "revision", 0)

        if current == candidate or
             (is_integer(previous) and Jason.decode!(candidate)["revision"] == previous + 1),
           do: :ok,
           else: {:error, :superseded}

      _ ->
        {:error, :invalid_snapshot}
    end
  end

  @impl true
  def scan_records(table, namespace, query) do
    with {:ok, {limit, cursor}} <- Storage.scan_query(query),
         :ok <- ExAgent.RuntimeIdentity.validate(namespace, "") do
      case cursor && Storage.physical_parts(cursor) do
        nil when not is_nil(cursor) ->
          {:error, :invalid_scan}

        after_key ->
          first = if after_key, do: :ets.next(table, after_key), else: :ets.first(table)
          prefix = ExAgent.RuntimeIdentity.namespace_prefix(namespace)
          {rows, next} = scan(table, first, limit, [], nil, prefix)
          Storage.page(rows, namespace, next)
      end
    end
  end

  @impl true
  def handle_call(
        {:turn_admission, {:admission, scope} = physical, key, action},
        _from,
        {table, _headers} = state
      ) do
    stored =
      case :ets.lookup(table, physical) do
        [] -> {:ok, Admission.blank()}
        [{^physical, bytes}] -> Admission.decode(bytes, scope)
        _ -> {:error, :invalid_record}
      end

    reply =
      with {:ok, journal} <- stored do
        {reply, next} =
          Admission.apply_action(journal, key, action, System.system_time(:millisecond))

        if next != journal, do: write(table, physical, Admission.encode(next, scope))

        reply
      end

    {:reply, reply, state}
  end

  def handle_call({:headers, namespace, after_key, count}, _from, {_table, headers} = state) do
    # Numbers sort before binary IDs, including the empty ID.
    rows = read_headers(headers, namespace, {namespace, after_key || 0}, count)
    {:reply, {:ok, rows}, state}
  end

  def handle_call({:legacy, key, binary, revision}, _from, {table, headers} = state) do
    reply =
      ExAgent.Store.protect(
        fn ->
          with :ok <- snapshot_writable(lookup(table, key), binary) do
            write(table, key, binary)
            update_header(headers, key, revision)
            :ok
          end
        end,
        :save
      )

    {:reply, reply, state}
  end

  def handle_call({:transition, key, expected, command}, _from, {table, _headers} = state) do
    reply =
      ExAgent.Store.protect(
        fn ->
          with {:ok, physical} <- Record.key(key),
               {:ok, current} <- Storage.record(lookup(table, physical), key),
               {:ok, result} <-
                 Transition.apply(
                   current,
                   key,
                   expected,
                   command,
                   System.system_time(:millisecond)
                 ),
               {:ok, binary} <- encode_result(result, key) do
            unless result.replayed, do: write(table, physical, binary)
            {:ok, result}
          end
        end,
        :load
      )

    {:reply, reply, state}
  end

  defp update_header(headers, {:agent, key}, revision) do
    case ExAgent.RuntimeIdentity.decode(key) do
      {:ok, {namespace, :agent, _}} ->
        put_header(headers, {namespace, key}, revision)

      _ ->
        unless ExAgent.RuntimeIdentity.reserved?(key),
          do: put_header(headers, {nil, key}, revision)
    end
  end

  defp update_header(_, {:session, _}, _), do: :ok

  defp put_header(headers, key, nil), do: :ets.delete(headers, key)

  defp put_header(headers, key, revision),
    do: :ets.insert(headers, {key, revision, DateTime.utc_now()})

  defp read_headers(_, _, _, 0), do: []

  defp read_headers(headers, namespace, previous, count) do
    case :ets.next_lookup(headers, previous) do
      {{^namespace, id} = key, [{_, revision, date}]} ->
        [
          %{agent_id: id, revision: revision, updated_at: date}
          | read_headers(headers, namespace, key, count - 1)
        ]

      _ ->
        []
    end
  end

  defp encode_result(%{record: nil}, _), do: {:ok, nil}
  defp encode_result(%{record: record}, key), do: Record.encode(record, key)

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{_, binary}] -> binary
      [] -> nil
    end
  end

  defp write(table, key, nil), do: :ets.delete(table, key)
  defp write(table, key, binary), do: :ets.insert(table, {key, binary})

  defp scan(_table, :"$end_of_table", _left, acc, _last, _prefix), do: {Enum.reverse(acc), nil}
  defp scan(_table, _key, 0, acc, last, _prefix), do: {Enum.reverse(acc), last}

  defp scan(table, {_, id} = key, left, acc, _last, prefix) do
    next = :ets.next(table, key)
    last = Storage.physical(key)

    row =
      if (elem(key, 0) != :admission and prefix) && String.starts_with?(id, prefix),
        do: :ets.lookup(table, key),
        else: []

    case row do
      [{_, binary}] -> scan(table, next, left - 1, [{last, binary} | acc], last, prefix)
      [] -> scan(table, next, left - 1, acc, last, prefix)
    end
  end
end
