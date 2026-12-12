defmodule ExAgent.Store.ETS do
  @moduledoc stability: :stable
  @moduledoc """
  In-process, ETS-backed `ExAgent.Store` implementation (dev/test default).

  **Stability — Stable.**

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

  alias ExAgent.Server.{Fork, Snapshot}
  alias ExAgent.Session.Snapshot, as: SessionSnapshot
  alias ExAgent.Continuation.{Record, RecoveryIndex, RunHeader, Storage, Transition}
  alias ExAgent.Retention.{Forks, Subject}
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Store.ETS.Admissions
  alias ExAgent.Store.{FollowUps, Format}
  alias ExAgent.Store.ETS.FollowUps, as: Scheduled

  @isolated_table :exagent_isolated_store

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

  @doc false
  def start_isolated do
    with {:ok, owner} <- GenServer.start_link(__MODULE__, {:isolated, __MODULE__}) do
      {:ok, owner, GenServer.call(owner, :isolated_table)}
    end
  end

  @doc "Build a child specification with ID `{ExAgent.Store.ETS, name}`."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    name = ExAgent.Options.ets_name!(opts, __MODULE__)
    %{id: {__MODULE__, name}, start: {__MODULE__, :start_link, [opts]}, type: :worker}
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  def init({:isolated, __MODULE__}),
    do: init_table(:ets.new(@isolated_table, [:ordered_set, :public]))

  def init(table) do
    :ets.new(table, [:ordered_set, :public, :named_table])
    init_table(table)
  end

  defp init_table(table) do
    :ets.insert(table, {:format_level, Format.initial()})
    headers = :ets.new(:agent_headers, [:ordered_set, :private])
    {:ok, {table, headers, fn -> System.system_time(:millisecond) end}}
  end

  @impl true
  @doc false
  def format_level(table),
    do: {:ok, :ets.lookup_element(table, :format_level, 2, Format.initial())}

  @impl true
  @doc false
  def load_actor_checkpoint(table, key) do
    case :ets.lookup(table, {:actor_checkpoint, key}) do
      [{_, rev, writer, bytes}] -> {:ok, rev, writer, bytes}
      [] -> :not_found
      _ -> {:error, :invalid_checkpoint}
    end
  end

  @impl true
  @doc false
  def cas_actor_checkpoint(table, key, expected, writer, body) do
    case record_owner(table) do
      nil -> {:error, :unsupported_store_capability}
      owner -> GenServer.call(owner, {:actor_checkpoint, key, expected, writer, body})
    end
  end

  @impl true
  @doc false
  def finalize_format(table, change) do
    case record_owner(table) do
      nil -> {:error, :unsupported_store_capability}
      owner -> GenServer.call(owner, {:finalize_format, change})
    end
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
    case :ets.lookup_element(table, {:agent, agent_id}, 2, :missing) do
      :missing ->
        {:error, :not_found}

      bytes ->
        case Storage.snapshot(bytes, :agent, agent_id) do
          {:ok, %Snapshot{} = snap} -> {:ok, snap}
          {:error, _} = e -> e
        end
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
      {{:agent, key}, bytes} ->
        ExAgent.Store.Inventory.decode(key, bytes, namespace)

      {{:agent, key}, bytes, header} when header == :snapshot or is_binary(header) ->
        ExAgent.Store.Inventory.decode(key, bytes, namespace)

      _ ->
        {:error, :invalid_snapshot}
    end)
  rescue
    ArgumentError -> {:error, :unavailable}
  end

  defp inventory_guards(:all, _key), do: []

  defp inventory_guards(nil, key) do
    prefix = RuntimeIdentity.reserved_prefix()
    size = byte_size(prefix)

    unreserved =
      {:orelse, {:<, {:byte_size, key}, size}, {:"=/=", {:binary_part, key, 0, size}, prefix}}

    [{:orelse, {:not, {:is_binary, key}}, unreserved}]
  end

  defp inventory_guards(namespace, key) do
    prefix = RuntimeIdentity.namespace_prefix(namespace)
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
        with {:ok, encoded} <- RuntimeIdentity.key(namespace, :agent, id) do
          GenServer.call(owner, {:turn_admission, {:admission, encoded}, key, action})
        end
    end
  end

  @doc false
  def follow_ups(table, namespace, action) do
    case record_owner(table) do
      nil -> {:error, :unsupported_store_capability}
      owner -> GenServer.call(owner, {:follow_ups, namespace, action})
    end
  end

  @impl true
  @doc false
  def retention_subject(table, key, :status) do
    with {:ok, {_, id}} <- Subject.physical(key),
         {:ok, {_, raw}} <- subject_marker(table, id) do
      marker = Forks.marker(raw)
      info = Subject.fence_info(marker, marker_phase(marker))
      {:ok, if(Forks.fork?(raw, id), do: Map.put(info, :fork?, true), else: info)}
    end
  end

  def retention_subject(table, key, :inventory) do
    with {:ok, physical} <- Subject.physical(key) do
      case record_owner(table) do
        nil -> retain_subject(table, nil, key, physical, :inventory)
        owner -> GenServer.call(owner, {:retention_subject, key, physical, :inventory})
      end
    end
  end

  def retention_subject(table, key, action) do
    with owner when is_pid(owner) <- record_owner(table),
         {:ok, physical} <- Subject.physical(key) do
      GenServer.call(owner, {:retention_subject, key, physical, action})
    else
      nil -> {:error, :unsupported_store_capability}
      {:error, _} = error -> error
    end
  end

  @impl true
  def transition(table, key, expected, command) do
    case record_owner(table) do
      nil -> {:error, :unsupported_store_capability}
      owner -> GenServer.call(owner, {:transition, key, expected, command})
    end
  end

  @impl true
  def recovery_clock(table) do
    case record_owner(table) do
      nil -> {:error, :unsupported_store_capability}
      owner -> GenServer.call(owner, :recovery_clock)
    end
  end

  @impl true
  def scan_recovery(table, namespace, limit, position, include_ready?) do
    case record_owner(table) do
      nil -> {:error, :unsupported_store_capability}
      owner -> GenServer.call(owner, {:scan_recovery, namespace, limit, position, include_ready?})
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
    with owner when is_pid(owner) <- :ets.info(table, :owner),
         :ordered_set <- :ets.info(table, :type) do
      case :ets.info(table, :name) do
        @isolated_table when is_reference(table) ->
          if :proc_lib.translate_initial_call(owner) == {__MODULE__, :init, 1}, do: owner

        name ->
          if Process.whereis(name) == owner, do: owner
      end
    else
      _ -> nil
    end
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
    with {:ok, {limit, cursor, projection}} <- Storage.scan_query(namespace, query) do
      prefix = RuntimeIdentity.namespace_prefix(namespace)
      "agent:" <> id = cursor || "agent:" <> prefix
      scan_page(table, namespace, {:agent, id}, limit, prefix, projection)
    end
  end

  defp scan_page(table, namespace, after_key, limit, prefix, :records) do
    with {:ok, rows, next} <- scan(table, after_key, limit, [], prefix, :records),
         do: Storage.page(rows, namespace, next)
  end

  defp scan_page(table, namespace, after_key, limit, prefix, :headers) do
    if record_owner(table) do
      with {:ok, rows, next} <- scan(table, after_key, limit, [], prefix, :headers),
           do: Storage.header_page(rows, namespace, next)
    else
      {:error, :unsupported_store_capability}
    end
  end

  @doc """
  Rebuild continuation run headers from validated journals in the owned table.
  Run after importing legacy rows. Each row is processed by the table owner.
  The operation can be retried. It leaves journal bytes unchanged.
  """
  @spec rebuild_run_headers(atom() | :ets.tid()) :: :ok | {:error, term()}
  def rebuild_run_headers(table), do: maintain_run_headers(table, :rebuild)

  @doc """
  Verify continuation run headers against the journals without writing.
  Inspect one scoped agent row at a time and stop at the first failure.
  A journal without a header returns
  `{:error, {:run_header_missing, %{namespace: namespace, id: id}}}`.
  The identity comes from the validated journal key.
  """
  @spec verify_run_headers(atom() | :ets.tid()) :: :ok | {:error, term()}
  def verify_run_headers(table), do: maintain_run_headers(table, :verify)

  defp maintain_run_headers(table, mode) do
    ExAgent.Store.protect(
      fn ->
        case record_owner(table) do
          nil ->
            {:error, :unsupported_store_capability}

          owner ->
            maintain_run_headers(table, owner, {:agent, RuntimeIdentity.reserved_prefix()}, mode)
        end
      end,
      :save
    )
  end

  defp maintain_run_headers(table, owner, previous, mode) do
    case :ets.next(table, previous) do
      {:agent, id} = physical when is_binary(id) ->
        if RuntimeIdentity.reserved?(id) do
          with :ok <- GenServer.call(owner, {:maintain_run_header, physical, mode}),
               do: maintain_run_headers(table, owner, physical, mode)
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  @impl true
  def handle_call(:isolated_table, _from, {table, _, _} = state), do: {:reply, table, state}

  def handle_call({:actor_checkpoint, key, expected, writer, body}, _from, {table, _, _} = state) do
    reply =
      case {expected, load_actor_checkpoint(table, key)} do
        {:absent, :not_found} when is_binary(body) ->
          :ets.insert(table, {{:actor_checkpoint, key}, 1, writer, body})
          :ok

        {{rev, token}, {:ok, rev, token, previous}} ->
          bytes = if body == :claim, do: previous, else: body
          :ets.insert(table, {{:actor_checkpoint, key}, rev + 1, writer, bytes})
          :ok

        {_, {:error, _} = error} ->
          error

        _ ->
          {:error, :conflict}
      end

    {:reply, reply, state}
  end

  def handle_call(
        {:turn_admission, {:admission, id} = physical, key, action},
        _from,
        {table, _headers, _clock} = state
      ) do
    reply =
      with :ok <- Subject.allow(subject_phase(table, id), {:admission, action}),
           do: Admissions.access(table, physical, key, action)

    {:reply, reply, state}
  end

  def handle_call({:follow_ups, namespace, action}, _from, {table, _, clock} = state) do
    {:reply, follow_up_action(table, namespace, action, clock.()), state}
  end

  def handle_call({:retention_subject, key, physical, action}, _from, {table, headers, _} = state) do
    reply =
      ExAgent.Store.protect(
        fn -> retain_subject(table, headers, key, physical, action) end,
        :load
      )

    {:reply, reply, state}
  end

  def handle_call(
        {:headers, namespace, after_key, count},
        _from,
        {_table, headers, _clock} = state
      ) do
    # Numbers sort before binary IDs, including the empty ID.
    rows = read_headers(headers, namespace, {namespace, after_key || 0}, count)
    {:reply, {:ok, rows}, state}
  end

  def handle_call(:recovery_clock, _from, {_, _, clock} = state),
    do: {:reply, {:ok, clock.()}, state}

  def handle_call({:finalize_format, change}, _from, {table, _, clock} = state) do
    with {:ok, level} <- format_level(table),
         {:ok, receipt} <- Format.finalized(change, level, clock.()) do
      :ets.insert(table, [{:format_level, change.to}, {{:format_audit, change.to}, receipt}])
      {:reply, {:ok, receipt}, state}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:scan_recovery, namespace, limit, position, include_ready?},
        _from,
        {table, headers, clock} = state
      ) do
    {at, key} = RecoveryIndex.start(position, include_ready?)
    now = clock.()
    rows = recovery_rows(headers, table, {namespace, at, key}, now, limit + 1)
    {:reply, RecoveryIndex.page(rows, namespace, limit, now), state}
  end

  def handle_call(
        {:maintain_run_header, {:agent, id} = physical, mode},
        _from,
        {table, headers, _clock} = state
      ) do
    reply =
      ExAgent.Store.protect(
        fn ->
          case RuntimeIdentity.decode(id) do
            {:ok, {namespace, :agent, _} = key} ->
              bytes = lookup(table, physical)

              with {:ok, {expected, record}} <-
                     Storage.run_header_and_record(bytes, key, id, false) do
                stored = List.first(lookup_run_header(table, physical))

                if mode == :rebuild do
                  if stored != expected, do: write(table, physical, bytes, expected)

                  update_recovery(headers, namespace, physical, nil, record)
                  :ok
                else
                  RunHeader.verify(stored, expected, key)
                end
              end

            _ ->
              :ok
          end
        end,
        :save
      )

    {:reply, reply, state}
  end

  def handle_call({:legacy, key, binary, revision}, _from, {table, headers, _clock} = state) do
    reply =
      ExAgent.Store.protect(
        fn ->
          with :ok <- snapshot_subject(table, key),
               :ok <- snapshot_writable(lookup(table, key), binary) do
            write(table, key, binary, if(match?({:agent, _}, key), do: :snapshot))
            update_header(headers, key, revision)
            :ok
          end
        end,
        :save
      )

    {:reply, reply, state}
  end

  def handle_call(
        {:transition, {namespace, _, _} = key, expected, command},
        _from,
        {table, headers, clock} = state
      ) do
    reply =
      ExAgent.Store.protect(
        fn ->
          with {:ok, physical} <- Record.key(key),
               {:agent, id} = physical,
               :ok <-
                 Subject.allow(
                   subject_phase(table, id),
                   {:transition, Subject.operation(command)}
                 ),
               {:ok, level} <- format_level(table),
               :ok <- Format.readable(:store, level, Format.latest()),
               {:ok, current} <- transition_record(table, physical, key, expected, command),
               now = clock.(),
               {:ok, {result, binary}} <-
                 Transition.apply_checked(
                   current,
                   key,
                   expected,
                   command,
                   now
                 ),
               :ok <- consume_follow_up(table, namespace, id, command, result.replayed, now) do
            unless result.replayed do
              header = if result.record, do: RunHeader.encode(result.record, false)
              write(table, physical, binary, header)

              update_recovery(
                headers,
                namespace,
                physical,
                if(match?(%Record.Checked{}, current), do: current.record),
                result.record
              )
            end

            {:ok, result}
          end
        end,
        :load
      )

    {:reply, reply, state}
  end

  defp consume_follow_up(_, _, _, _, true, _), do: :ok

  defp consume_follow_up(table, namespace, subject, command, false, now),
    do: Scheduled.consume(table, namespace, subject, FollowUps.consumption(command), now)

  defp follow_up_action(
         table,
         namespace,
         {:schedule, id, ref, at, topic, source, cap, delays},
         now
       ) do
    key = {namespace, :agent, id}

    with {:ok, {:agent, subject} = physical} <- Record.key(key),
         :ok <- Subject.allow(subject_phase(table, subject), :follow_up),
         {:ok, record} <- Storage.record(lookup(table, physical), key),
         :ok <- FollowUps.check_source(record, source, now),
         {:ok, row} <- FollowUps.row(namespace, subject, ref, at, topic) do
      Scheduled.access(table, namespace, {:schedule, row, cap, delays}, now)
    end
  end

  defp follow_up_action(table, namespace, {op, id}, now) when op in [:list, :cancel_all] do
    with {:ok, subject} <- FollowUps.subject(namespace, id),
         :ok <- Subject.allow(subject_phase(table, subject), :follow_up) do
      Scheduled.access(table, namespace, {op, subject}, now)
    end
  end

  defp follow_up_action(table, namespace, {:cancel, id, ref, source}, now) do
    key = {namespace, :agent, id}

    with {:ok, {:agent, subject} = physical} <- Record.key(key),
         :ok <- Subject.allow(subject_phase(table, subject), :follow_up),
         {:ok, record} <- Storage.record(lookup(table, physical), key),
         :ok <- FollowUps.check_source(record, source, now) do
      Scheduled.access(table, namespace, {:cancel, subject, ref}, now)
    end
  end

  defp follow_up_action(table, namespace, action, now),
    do: Scheduled.access(table, namespace, action, now)

  defp snapshot_subject(table, {kind, id}) when kind in [:agent, :session],
    do: Subject.allow(subject_phase(table, id), Subject.snapshot_operation(kind))

  defp snapshot_subject(_, _), do: :ok

  defp transition_record(table, {:agent, id} = physical, key, expected, command) do
    fork? =
      Map.has_key?(command["payload"], "fork_seed") and
        case subject_marker(table, id) do
          {:ok, {_, raw}} -> Forks.fork?(raw, id)
          _ -> false
        end

    Fork.transition_record(
      lookup(table, physical),
      key,
      expected,
      command,
      fork?
    )
  end

  defp subject_phase(table, id) do
    case subject_marker(table, id) do
      {:ok, {_, raw}} -> marker_phase(Forks.marker(raw))
      _ -> :invalid
    end
  end

  defp marker_phase({:fork, _, _}), do: :linked
  defp marker_phase(raw), do: Subject.phase(Forks.marker(raw), System.system_time(:millisecond))

  defp subject_marker(table, id) do
    raw = marker(table, id)

    with {:ok, {root, raw, _}} <-
           Forks.resolve(raw, marker_phase(raw), id, fn root ->
             family = marker(table, root)
             {:ok, {family, marker_phase(family)}}
           end) do
      {:ok, {root, raw}}
    end
  end

  defp marker(table, {:hash, _} = ref), do: :ets.lookup_element(table, marker_key(ref), 2, :open)

  defp marker(table, id) do
    if RuntimeIdentity.reserved?(id) do
      :ets.lookup_element(table, marker_key(id), 2, :open)
    else
      :open
    end
  end

  defp retain_subject(table, _, key, {_, id} = physical, :inventory) do
    with {:ok, {root, raw}} <- subject_marker(table, id),
         :ok <- Forks.check_kind(raw, key),
         documents = Forks.documents(key, physical, root, raw),
         {:ok, items} <- Forks.inventory(documents, &{:ok, lookup(table, &1)}) do
      {:ok, Enum.sort(Enum.uniq(items ++ Scheduled.inventory(table, documents)))}
    end
  end

  defp retain_subject(table, _, {namespace, _, _} = key, {_, id} = physical, :fence) do
    with {:ok, {root, raw}} <- subject_marker(table, id),
         :ok <- Forks.check_kind(raw, key),
         :ok <- Subject.check_kind(lookup(table, physical), key, id) do
      previous = Forks.marker(raw)
      marker = Subject.fence(previous, marker_phase(previous))
      put_marker(table, root, Forks.replace(raw, marker))

      follow_ups = Scheduled.erase(table, namespace, Forks.documents(key, physical, root, raw))
      info = Subject.fence_info(marker, Subject.phase(marker, 0))
      info = Forks.owners(info, namespace, root, Forks.children(raw))
      {:ok, Map.put(info, :follow_ups, follow_ups)}
    end
  end

  defp retain_subject(table, headers, key, {_, id} = physical, {:erase, fence, expiring?}) do
    with {:ok, {root, raw}} <- subject_marker(table, id),
         :ok <- Forks.check_kind(raw, key),
         previous = Forks.marker(raw),
         :ok <- Subject.check_fence(previous, marker_phase(previous), fence),
         documents = Forks.documents(key, physical, root, raw),
         {:ok, {outcome, phase, copies, present?}} <-
           Forks.erasure(documents, &{:ok, lookup(table, &1)}) do
      if outcome == :deleted do
        for {member, {_, member_id} = physical} <- documents do
          {:ok, data} = Subject.read(lookup(table, physical), member, member_id)
          :ets.delete(table, physical)
          erase_indexes(table, headers, member, physical, data)
        end
      end

      marker = Subject.finish_marker(previous, if(present?, do: true), outcome, phase, expiring?)
      put_marker(table, root, Forks.finish(raw, marker, outcome))

      {:ok,
       %{
         phase: phase,
         outcome: outcome,
         provider_copies: copies,
         seal: Subject.seal_token(marker)
       }}
    end
  end

  defp retain_subject(table, _, _, {_, id}, {:arm, token, ttl}) do
    with {:ok, {root, raw}} <- subject_marker(table, id) do
      case Forks.marker(raw) do
        {:sealed, ^token, :pending} ->
          marker = {:sealed, token, System.system_time(:millisecond) + ttl}
          put_marker(table, root, Forks.replace(raw, marker))
          {:ok, :sealed}

        {:sealed, ^token, expiry} when is_integer(expiry) ->
          {:ok, :sealed}

        _ ->
          {:error, :missing_fence}
      end
    end
  end

  defp retain_subject(
         table,
         headers,
         {namespace, :agent, _} = key,
         {:agent, id} = physical,
         {:fork, destination, cut}
       ) do
    with {:ok, target} <- RuntimeIdentity.key(namespace, :agent, destination),
         nil <- lookup(table, {:agent, target}),
         nil <- lookup(table, {:admission, target}),
         {:ok, {_, target_raw}} <- subject_marker(table, target),
         :ok <- Forks.empty_destination?(target_raw),
         :ok <- Subject.allow(marker_phase(target_raw), :fork),
         {:ok, {root, raw}} <- subject_marker(table, id),
         :ok <- Subject.allow(marker_phase(Forks.marker(raw)), :fork),
         {:ok, family} <- Forks.add(raw, root, target),
         {:ok, seed, receipt, prompt} <-
           Fork.build(lookup(table, physical), key, id, destination, cut),
         {:ok, binary} <- Storage.encode_snapshot(%{seed | agent_id: target}),
         :ok <- ExAgent.Retention.check_bytes(byte_size(binary), Record.max_bytes(), :history) do
      :ets.insert(table, [
        {{:agent, target}, binary, :snapshot},
        {marker_key(target), Forks.link(family)},
        {marker_key(root), family}
      ])

      update_header(headers, {:agent, target}, seed.revision)
      {:ok, {receipt, prompt, Forks.generation(family)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :destination_exists}
    end
  end

  defp retain_subject(
         table,
         headers,
         {namespace, :agent, _} = key,
         {:agent, id} = physical,
         {:discard_fork, generation}
       ) do
    with {:ok, {root, raw}} <- subject_marker(table, id),
         :ok <- Subject.allow(marker_phase(Forks.marker(raw)), :fork),
         {:ok, remaining} <- Forks.remove(raw, id, generation),
         true <- is_nil(lookup(table, {:admission, id})) or {:error, :fork_in_use},
         documents = Forks.documents(namespace, root, raw),
         :ok <-
           Fork.check_unused_seed(lookup(table, physical), key, physical, documents, fn member ->
             {:ok, lookup(table, member)}
           end) do
      :ets.insert(table, [{marker_key(id), :sealed}, {marker_key(root), remaining}])
      :ets.delete(table, physical)
      update_header(headers, physical, nil)
      {:ok, :sealed}
    end
  end

  defp marker_key({:hash, hash}), do: {:retention, hash}
  defp marker_key(id), do: {:retention, Subject.key(id)}

  defp put_marker(table, id, phase),
    do: :ets.insert(table, {marker_key(id), phase})

  defp erase_indexes(table, headers, {namespace, _, _}, {:agent, id} = physical, data) do
    Admissions.erase(table, id)
    update_header(headers, physical, nil)
    record = if match?(%Record.Checked{}, data), do: data.record
    update_recovery(headers, namespace, physical, record, nil)
  end

  defp erase_indexes(_, _, _, _, _), do: :ok

  defp update_header(headers, {:agent, key}, revision) do
    case RuntimeIdentity.decode(key) do
      {:ok, {namespace, :agent, _}} ->
        put_header(headers, {namespace, key}, revision)

      _ ->
        unless RuntimeIdentity.reserved?(key),
          do: put_header(headers, {nil, key}, revision)
    end
  end

  defp update_header(_, {:session, _}, _), do: :ok

  defp put_header(headers, key, nil), do: :ets.delete(headers, key)

  defp put_header(headers, key, revision),
    do: :ets.insert(headers, {key, revision, DateTime.utc_now()})

  # Recovery positions have arity three. Snapshot header positions have
  # arity two, and live in their own ordered range in the same private table.
  defp update_recovery(headers, namespace, physical, previous, current) do
    old_at = RecoveryIndex.at(previous)
    new_at = RecoveryIndex.at(current)

    if old_at != new_at do
      key = Storage.physical(physical)
      if old_at, do: :ets.delete(headers, {namespace, old_at, key})
      if new_at, do: :ets.insert(headers, {{namespace, new_at, key}})
    end
  end

  defp recovery_rows(_, _, _, _, 0), do: []

  defp recovery_rows(headers, table, {namespace, _, _} = position, now, left) do
    case :ets.next(headers, position) do
      {^namespace, at, "agent:" <> id = key} = next when at <= now ->
        header = List.first(lookup_run_header(table, {:agent, id}))
        [{at, key, header} | recovery_rows(headers, table, next, now, left - 1)]

      _ ->
        []
    end
  end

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

  defp lookup(table, key), do: :ets.lookup_element(table, key, 2, nil)

  defp write(table, key, nil, _), do: :ets.delete(table, key)
  defp write(table, key, binary, nil), do: :ets.insert(table, {key, binary})
  defp write(table, key, binary, header), do: :ets.insert(table, {key, binary, header})

  defp lookup_run_header(table, key) do
    # A single key-bound lookup distinguishes a deleted row from a legacy
    # row without copying the journal in either case.
    :ets.select(table, [{{key, :_, :"$1"}, [], [:"$1"]}, {{key, :_}, [], [nil]}])
  end

  defp next_candidate(table, previous, :records), do: :ets.next_lookup(table, previous)
  defp next_candidate(table, previous, :headers), do: {:ets.next(table, previous), nil}

  defp scan_field(table, key, _, :headers) do
    case lookup_run_header(table, key) do
      [header] -> {:ok, header}
      [] -> :skip
    end
  end

  defp scan_field(_, key, [{key, bytes}], :records), do: {:ok, bytes}

  defp scan_field(_, key, [{key, bytes, header}], :records)
       when header == :snapshot or is_binary(header),
       do: {:ok, bytes}

  defp scan_field(_, _, _, :records), do: {:error, :invalid_record}

  defp scan(table, previous, left, acc, prefix, projection) do
    case next_candidate(table, previous, projection) do
      {{:agent, id} = key, rows} when is_binary(id) ->
        cond do
          not String.starts_with?(id, prefix) ->
            {:ok, Enum.reverse(acc), nil}

          left == 0 and projection == :records ->
            {:ok, Enum.reverse(acc), Storage.physical(previous)}

          true ->
            case scan_field(table, key, rows, projection) do
              :skip ->
                scan(table, key, left, acc, prefix, projection)

              {:ok, _} when left == 0 ->
                [{cursor, _} | _] = acc
                {:ok, Enum.reverse(acc), cursor}

              {:ok, field} ->
                scan(
                  table,
                  key,
                  left - 1,
                  [{Storage.physical(key), field} | acc],
                  prefix,
                  projection
                )

              {:error, _} = error ->
                error
            end
        end

      _ ->
        {:ok, Enum.reverse(acc), nil}
    end
  end
end
