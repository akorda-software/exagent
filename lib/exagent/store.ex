defmodule ExAgent.Store do
  @moduledoc stability: :stable
  @moduledoc """
  Behaviour for persisting agent/session snapshots and optional atomic records.

  **Stability — Stable.**

  ExAgent delegates persistence to the configured Store. `ExAgent.Store.ETS`
  keeps snapshots in ETS for development and tests. `ExAgent.Store.Postgres`
  uses the application's Repo and requires Store SQL migration 4 for
  continuation writes and run pages, and migration 5 for keyed admission.
  The optional actor checkpoint callbacks back
  `ExAgent.Coordination.Actors.CheckpointStore.store/2`. PostgreSQL actor
  checkpoints require unified schema version 2.

  Atomic continuation operations are optional and data-only. They require a
  trusted `scoped/2` descriptor and explicit durability admission. Legacy
  snapshot operations reject a continuation envelope; legacy lists omit it,
  preventing an unintegrated runtime from executing its embedded snapshot.

  Use the bundled ETS or PostgreSQL Store for atomic continuations. Their
  journal schema, reducer and receipts are internal. For operator reads, use
  `ExAgent.Continuation.get/3` with `diagnostics: true` to include the journal
  body or `ExAgent.Server.continuation/2` for a live Server.

  ## The contract (what a store must do)

    * `save_agent_snapshot/2`   — persist a snapshot, keyed by its `agent_id`.
    * `load_agent_snapshot/2`   — fetch a snapshot by `agent_id`.
    * `list_agent_snapshots/1`  — list all persisted agent snapshots.
    * `delete_agent_snapshot/2` — remove a snapshot by `agent_id`.
    * `save_session_snapshot/2` / `load_session_snapshot/2` — the session
      counterparts used by `ExAgent.Session`.

  ## Portability rule

  Implement the snapshot callbacks for a custom Store. Configure it as
  `{MyStore, config}`. Keep the supplied ID verbatim as the storage key, including
  its namespace encoding. Round-trip snapshots through the public JSON codecs
  `ExAgent.Server.Snapshot.serialize/1` and `ExAgent.Server.Snapshot.deserialize/1`,
  or `ExAgent.Session.Snapshot.serialize/1` and `ExAgent.Session.Snapshot.deserialize/1`.
  Use the matching `ExAgent.Server.Snapshot.validate/2` or
  `ExAgent.Session.Snapshot.validate/2` to check a decoded snapshot against its
  storage key. JSON preserves application strings, including secrets.
  Use `ExAgent.Store.ContractCase` to check the snapshot contract in ExUnit.

   The bundled ETS and Postgres adapters validate the serialized candidate
   with their snapshot reader before replacing the stored revision.
   Stores advertising `snapshot_cas: true` accept an absent key, the immediate
   successor revision or an exact byte-for-byte retry. A stale or divergent
   candidate returns `{:error, :superseded}`.
   Save replaces one complete snapshot atomically. Save and delete return
   `:ok` only after backend confirmation. After an error or timeout the change
   may still take effect. Reconcile the stored state before repeating it and
   keep one logical writer per key throughout recovery. This contract does not
   provide distributed locking or replay of external effects. Adapter IO must
   be bounded: a synchronous blocked adapter also blocks its runtime owner.

  A store is referenced as `{module, config}` (for example, with an ETS table
  name). `normalize/1` resolves friendly forms and validates the bundled
  PostgreSQL descriptor. Custom Store config is opaque. `nil` means "no store".
  """

  alias ExAgent.Server.Snapshot
  alias ExAgent.Session.Snapshot, as: SessionSnapshot
  alias ExAgent.Store.{Cursor, Format, Postgres, Scope}
  alias ExAgent.RuntimeIdentity
  alias ExAgent.Continuation.{Lease, Record, RecoveryIndex, RunHeader, Storage, Transition}

  @type agent_snapshot :: Snapshot.t()
  @type session_snapshot :: SessionSnapshot.t()
  @type t :: {module(), term()} | scoped()
  @opaque scoped :: %Scope{store: {module(), term()}, namespace: String.t()}
  @typedoc "An opaque position in a page query. Pass it back to the same Store and query."
  @opaque cursor :: binary()
  @type page(item) :: %{items: [item], cursor: cursor() | nil}

  @doc "Persist an agent snapshot, keyed by its `agent_id`."
  @callback save_agent_snapshot(config :: term(), snapshot :: agent_snapshot()) ::
              :ok | {:error, term()}

  @doc "Load an agent snapshot by `agent_id`, or `{:error, :not_found}`."
  @callback load_agent_snapshot(config :: term(), agent_id :: String.t()) ::
              {:ok, agent_snapshot()} | {:error, :not_found | term()}

  @doc """
  List all agent snapshots with their physical IDs. Verify each snapshot against
  its storage key. Return `{:ok, []}` for a successful empty inventory and
  `{:error, reason}` when a row or the backend cannot be read.
  """
  @callback list_agent_snapshots(config :: term()) :: {:ok, [agent_snapshot()]} | {:error, term()}

  @type agent_header :: %{
          agent_id: String.t(),
          revision: non_neg_integer(),
          updated_at: DateTime.t()
        }
  @type header_page :: page(agent_header())

  @doc """
  Optional body-free read. Return at most `count` agent headers from the requested
  namespace in ascending **physical ID byte order**, strictly after the supplied
  physical ID (nil starts the scan). Include the physical ID in each header.
  Use `agent_key_in_namespace?/2` to match the callback's namespace against
  an ID previously passed to the adapter. Omit continuations and internal
  records. Return a tagged backend error on failure.
  """
  @callback list_agent_headers(term(), String.t() | nil, String.t() | nil, pos_integer()) ::
              {:ok, [agent_header()]} | {:error, term()}

  @doc """
  Match a physical agent snapshot ID against the requested namespace.

  Pass the ID supplied to the snapshot callbacks, before adding any
  adapter-specific key prefix. Pass `nil` to match unscoped IDs.
  """
  @doc stability: :candidate
  @spec agent_key_in_namespace?(String.t(), String.t() | nil) :: boolean()
  def agent_key_in_namespace?(physical_id, namespace)
      when is_binary(physical_id) and (is_nil(namespace) or is_binary(namespace)) do
    match?({:ok, _}, ExAgent.Store.Inventory.logical_id(namespace, physical_id))
  end

  def agent_key_in_namespace?(_, _), do: false

  @doc "Delete an agent snapshot by `agent_id`."
  @callback delete_agent_snapshot(config :: term(), agent_id :: String.t()) ::
              :ok | {:error, term()}

  @doc "Persist a session snapshot, keyed by `session_id`."
  @callback save_session_snapshot(config :: term(), snapshot :: session_snapshot()) ::
              :ok | {:error, term()}

  @doc "Load a session snapshot by `session_id`."
  @callback load_session_snapshot(config :: term(), session_id :: String.t()) ::
              {:ok, session_snapshot()} | {:error, :not_found | term()}

  @doc "Delete a session snapshot by `session_id`."
  @callback delete_session_snapshot(config :: term(), session_id :: String.t()) ::
              :ok | {:error, term()}

  @optional_callbacks [
    load_actor_checkpoint: 2,
    cas_actor_checkpoint: 5,
    list_agent_headers: 4,
    save_session_snapshot: 2,
    load_session_snapshot: 2,
    delete_session_snapshot: 2,
    capabilities: 1,
    load_record: 2,
    transition: 4,
    turn_admission: 4,
    retention_subject: 3,
    scan_records: 3,
    scan_recovery: 5,
    recovery_clock: 1,
    format_level: 1,
    finalize_format: 2
  ]

  @doc "Read actor checkpoint bytes, revision and writer token for the supplied opaque key."
  @doc stability: :candidate
  @callback load_actor_checkpoint(term(), binary()) ::
              {:ok, pos_integer(), binary(), binary()} | :not_found | {:error, term()}

  @doc """
  Create an absent actor checkpoint or atomically compare both revision and token.
  Success increments the revision and installs the supplied writer. A `:claim`
  preserves the previous bytes. Return `:ok` only after commit, or
  `{:error, :conflict}` if the expected row no longer matches.
  """
  @doc stability: :candidate
  @callback cas_actor_checkpoint(
              term(),
              binary(),
              :absent | {pos_integer(), binary()},
              binary(),
              binary() | :claim
            ) ::
              :ok | {:error, term()}

  @typedoc false
  @type record_key :: {String.t(), :agent, String.t()}
  @callback capabilities(term()) :: %{
              optional(:snapshot_cas) => boolean(),
              continuation: :atomic | :none,
              durability: :ephemeral | :durable
            }
  @doc false
  @callback load_record(term(), record_key()) :: {:ok, map()} | {:error, term()}

  # Apply against the Store clock. Commit journal changes atomically with the
  # outcome, including the expiry watermark and pruning on :idempotency_expired.
  # A cancel compares the original admission identity and returns the retained
  # terminal row. Use Admission.apply_action/4 to arbitrate under the same lock
  # as claims.
  @doc false
  @callback turn_admission(term(), {String.t(), String.t()}, {integer(), binary()}, term()) ::
              {:ok, {:new | :existing, map()}} | {:error, term()}

  @doc """
  Implement the candidate subject protocol for `ExAgent.Retention`.
  `:status` reads the phase and fence token. `:fence` commits a closing tombstone
  before replying with that token. It refuses new execution and admissions while
  allowing already admitted work to finish. `:inventory` reads retained references.
  A fence that deletes pending follow-ups returns their IDs in `:follow_ups`.
  `{:erase, fence, expiring?}` checks the token and the journal, then removes
  the snapshot, journal, segments and turn receipts atomically.
  It returns the provider references it observed, and may return an opaque seal token
  for `{:arm, token, ttl_ms}` to start the expiry after dependent stores confirm.
  Active claims and unconfirmed effects keep their evidence. A sealed subject
  allows only administrative reconciliation and closure.
  """
  @doc stability: :candidate
  @callback retention_subject(
              term(),
              {String.t(), ExAgent.Retention.subject_kind(), String.t()},
              :status
              | :fence
              | :inventory
              | {:erase, String.t() | nil, boolean()}
              | {:arm, String.t(), pos_integer()}
            ) ::
              {:ok,
               %{
                 required(:phase) => :open | :closing | :sealed,
                 required(:fence) => String.t() | nil,
                 optional(:follow_ups) => [String.t()]
               }}
              | {:ok, :sealed}
              | {:ok, [ExAgent.Retention.inventory_entry()]}
              | {:ok,
                 %{
                   phase: :closing | :sealed,
                   outcome: ExAgent.Retention.outcome(),
                   provider_copies: [ExAgent.Retention.provider_copy()],
                   seal: String.t() | nil
                 }}
              | {:error, term()}

  # Confirm both the record and the receipt in one transaction. Each advances
  # the expected revision by one. Replay returns the original receipt and the
  # current record. Delete acknowledges only the removal of the expected row.
  # A fresh relative claim acknowledges the horizon and its remaining duration
  # at the Store's clock sample. A replay confirms only the former commit.
  # renew_lease compares the epoch and horizon and acknowledges the new grant
  # without changing the semantic revision or receipts.
  # For renew_lease, :unavailable confirms that no transaction committed.
  @doc false
  @callback transition(term(), record_key(), :absent | pos_integer(), map()) ::
              {:ok, map()} | {:error, term()}

  @doc false
  # The query defaults to full records. With projection: :headers it returns
  # the committed summaries under :headers for the same physical page.
  # The deployment census counts a summary without :references as unclassified.
  # A journal missing its entire header returns {:error, :run_header_missing}.
  @callback scan_records(term(), String.t(), map()) :: {:ok, map()} | {:error, term()}

  @doc false
  @callback scan_recovery(
              term(),
              String.t(),
              pos_integer(),
              {integer(), String.t()} | nil,
              boolean()
            ) ::
              {:ok, map()} | {:error, term()}

  @doc false
  @callback recovery_clock(term()) :: {:ok, non_neg_integer()} | {:error, term()}

  @doc false
  @callback format_level(term()) :: {:ok, pos_integer()} | {:error, term()}

  @doc false
  @callback finalize_format(term(), map()) :: {:ok, map()} | {:error, term()}

  @doc stability: :candidate
  @doc """
  Read the active write format level of a Store. The level applies to the entire
  backing table, including every namespace. Level 1 covers the 3.0.0 format.
  Readers support every format their binary knows, independently of the write level.
  """
  @spec format_level(t()) :: {:ok, pos_integer()} | {:error, term()}
  def format_level(store) do
    case format_call(store, :format_level, []) do
      {:ok, level} when is_integer(level) and level > 0 ->
        with :ok <- Format.readable(:store, level, Format.latest()), do: {:ok, level}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_store_return}
    end
  end

  @doc stability: :candidate
  @doc """
  Advance the Store by one format level after all replica readers support it.
  ExAgent 3.0.0 supports level 1. This operation becomes available when a
  future release adds the next level.

  The Store compares the expected level and atomically records the new level
  and an audit receipt with `:from`, `:to`, `:actor` and the Store's UTC
  millisecond timestamp `:at`. A concurrent or repeated finalization returns
  `{:error, {:format_level_conflict, current_level}}`.
  The host supplies the authorized operator or deployment identity. PostgreSQL
  requires enrollment through `ExAgent.Migration`. Finalization has no inverse.
  """
  @spec finalize_format(t(), keyword()) :: {:ok, map()} | {:error, term()}
  def finalize_format(store, opts) do
    change = Format.change!(opts)
    format_call(store, :finalize_format, [change])
  end

  defp format_call(store, operation, args) do
    target =
      case normalize(store) do
        %Scope{store: descriptor} -> descriptor
        descriptor -> descriptor
      end

    with {mod, config} <- target,
         {:module, ^mod} <- Code.ensure_loaded(mod),
         true <- function_exported?(mod, operation, length(args) + 1) do
      protect(fn -> apply(mod, operation, [config | args]) end, :load)
    else
      _ -> {:error, :unsupported_store_capability}
    end
  end

  @doc "Optional atomic capability; unknown or malformed declarations fail closed."
  def capabilities(%Scope{store: store}), do: capabilities(store)

  def capabilities({mod, config}) do
    _ = Code.ensure_loaded(mod)

    if function_exported?(mod, :capabilities, 1) do
      case protect(fn -> {:ok, mod.capabilities(config)} end, :load) do
        {:ok, %{continuation: :atomic, durability: durability} = caps}
        when durability in [:ephemeral, :durable] ->
          if Enum.all?([load_record: 2, transition: 4, scan_records: 3], fn {f, a} ->
               function_exported?(mod, f, a)
             end), do: caps, else: %{continuation: :none, durability: :unknown}

        {:ok, %{snapshot_cas: true}} ->
          %{snapshot_cas: true, continuation: :none, durability: :unknown}

        _ ->
          %{continuation: :none, durability: :unknown}
      end
    else
      %{continuation: :none, durability: :unknown}
    end
  end

  def capabilities(_), do: %{continuation: :none, durability: :unknown}

  @doc false
  def require_continuation(%Scope{} = store, durability)
      when durability in [:ephemeral, :durable] do
    case capabilities(store) do
      %{continuation: :atomic, durability: actual} when actual == durability -> :ok
      _ -> {:error, :unsupported_store_capability}
    end
  end

  def require_continuation(_, _), do: {:error, :unsupported_store_capability}

  @doc false
  def load_record(scope, kind, id) do
    with {:ok, {mod, config, key}} <- record_target(scope, kind, id),
         {:ok, record} <- protect(fn -> mod.load_record(config, key) end, :load),
         :ok <- Record.validate(record, key) do
      {:ok, record}
    end
  end

  @doc false
  def transition(scope, kind, id, expected, command) do
    with {:ok, {mod, config, key}} <- record_target(scope, kind, id),
         true <- expected == :absent or Record.positive?(expected),
         {:ok, command} <- Transition.command(command),
         {:ok, reply} <- protect(fn -> mod.transition(config, key, expected, command) end, :load),
         :ok <- validate_reply(reply, key, expected, command) do
      {:ok, reply}
    else
      false -> {:error, :invalid_revision}
      {:error, _} = error -> error
    end
  end

  @doc false
  def scan_records(scope, opts, query), do: scan(scope, opts, query, :records)

  @doc false
  def scan_run_headers(scope, opts, query), do: scan(scope, opts, query, :headers)

  @doc false
  def scan_recovery(
        %Scope{store: {mod, config} = store, namespace: namespace} = scope,
        limit,
        cursor,
        include_ready? \\ false
      )
      when limit in 1..100 and is_boolean(include_ready?) do
    query = {:continuation_recovery_v1, include_ready?}

    with %{continuation: :atomic} <- capabilities(scope),
         true <-
           function_exported?(mod, :scan_recovery, 5) or {:error, :unsupported_store_capability},
         {:ok, position} <- Cursor.decode(cursor, store, namespace, query),
         {:ok, after_key} <- RecoveryIndex.decode(position, namespace),
         {:ok, %{items: items, cursor: next, now: now} = page} <-
           protect(
             fn -> mod.scan_recovery(config, namespace, limit, after_key, include_ready?) end,
             :load
           ),
         true <- is_list(items) and length(items) <= limit,
         issues = Map.get(page, :issues, []),
         true <- is_list(issues) and length(issues) <= limit + 1,
         {schema_issues, row_issues} <-
           Enum.split_with(issues, &(&1 == RecoveryIndex.timer_schema_issue())),
         true <- length(schema_issues) <= 1 and length(items) + length(row_issues) <= limit,
         true <- RecoveryIndex.position?(next, namespace),
         true <- is_nil(next) or (is_nil(after_key) or next > after_key),
         true <- Record.timestamp?(now),
         true <- Enum.all?(items, &RunHeader.valid_recovery_header?/1),
         true <- Enum.all?(issues, &RecoveryIndex.valid_issue?(&1, namespace)) do
      cursor = Cursor.encode(RecoveryIndex.encode(next), store, namespace, query)
      {:ok, %{items: items, issues: issues, cursor: cursor, now: now}}
    else
      {:error, _} = error -> error
      %{continuation: :none} -> {:error, :unsupported_store_capability}
      _ -> {:error, :invalid_store_return}
    end
  end

  @doc false
  def recovery_clock(%Scope{store: {mod, config}} = scope) do
    with %{continuation: :atomic} <- capabilities(scope),
         true <- function_exported?(mod, :recovery_clock, 1),
         {:ok, now} <- protect(fn -> mod.recovery_clock(config) end, :load) do
      if Record.timestamp?(now), do: {:ok, now}, else: {:error, :invalid_store_clock}
    else
      {:error, _} = error -> error
      _ -> {:error, :unsupported_store_capability}
    end
  end

  defp scan(
         %Scope{store: {mod, config} = store, namespace: namespace} = scope,
         opts,
         query,
         projection
       ) do
    limit = opts[:limit]

    with {:ok, after_key} <- scan_position(opts[:after], store, namespace, query),
         %{continuation: :atomic} <- capabilities(scope),
         params = scan_params(limit, after_key, projection),
         {:ok, %{^projection => items, :cursor => position}} <-
           protect(
             fn -> mod.scan_records(config, namespace, params) end,
             :load
           ),
         true <- is_list(items) and length(items) <= limit,
         true <- Storage.scan_position?(position, namespace),
         true <- is_nil(position) or is_nil(after_key) or position > after_key,
         true <- Enum.all?(items, &valid_scanned?(&1, namespace, projection)) do
      {:ok, %{items: items, cursor: Cursor.encode(position, store, namespace, query)}}
    else
      {:error, _} = error -> error
      %{continuation: :none} -> {:error, :unsupported_store_capability}
      _ -> {:error, :invalid_store_return}
    end
  end

  defp scan(_, _, _, _), do: {:error, :invalid_scan}

  defp scan_params(limit, after_key, :records), do: %{limit: limit, after: after_key}

  defp scan_params(limit, after_key, :headers),
    do: %{limit: limit, after: after_key, projection: :headers}

  defp scan_position(cursor, store, namespace, query) do
    with {:ok, position} <- Cursor.decode(cursor, store, namespace, query),
         true <- Storage.scan_position?(position, namespace) do
      {:ok, position}
    else
      _ -> {:error, :invalid_scan}
    end
  end

  defp valid_scanned?(%{"key" => [namespace, "agent", id]} = r, namespace, :records),
    do: Record.validate(r, {namespace, :agent, id}) == :ok

  defp valid_scanned?(header, _, :headers), do: RunHeader.valid_header?(header)
  defp valid_scanned?(_, _, _), do: false

  defp record_target(%Scope{store: {mod, config}, namespace: namespace} = store, kind, id) do
    with %{continuation: :atomic} <- capabilities(store),
         {:ok, _} <- Record.key({namespace, kind, id}) do
      {:ok, {mod, config, {namespace, kind, id}}}
    else
      {:error, _} = error -> error
      _ -> {:error, :unsupported_store_capability}
    end
  end

  defp record_target(_, _, _), do: {:error, :unsupported_store_capability}

  defp validate_reply(%{record: nil, receipt: nil, replayed: false}, _, expected, %{
         "operation" => "delete"
       })
       when is_integer(expected),
       do: :ok

  defp validate_reply(_, _, _, %{"operation" => "delete"}), do: {:error, :invalid_store_return}

  defp validate_reply(reply, _, _, %{
         "operation" => "renew_lease",
         "payload" => p
       }) do
    if Lease.renewed?(p, reply), do: :ok, else: {:error, :invalid_store_return}
  end

  defp validate_reply(
         %{record: record, receipt: receipt, replayed: replayed} = reply,
         key,
         expected,
         command
       )
       when is_boolean(replayed) do
    committed_revision = if expected == :absent, do: 1, else: expected + 1

    with :ok <- Record.validate(record, key),
         {:ok, digest} <- Transition.digest(key, expected, command),
         true <-
           is_map(receipt) and record["receipts"][command["operation_id"]] == receipt and
             receipt["digest"] == digest and record["record_id"] == command["record_id"],
         true <- receipt["revision"] === committed_revision,
         true <- replayed or record["revision"] === committed_revision,
         true <- valid_claim_grant?(reply, command) do
      :ok
    else
      _ -> {:error, :invalid_store_return}
    end
  end

  defp validate_reply(_, _, _, _), do: {:error, :invalid_store_return}

  defp valid_claim_grant?(%{replayed: false, record: record} = reply, %{
         "operation" => "claim",
         "payload" => %{"lease_ms" => duration} = p
       }) do
    now = record["updated_at"]

    with %{"state" => "claimed", "lease_until" => until_ms} = execution <- record["execution"],
         true <-
           execution["owner_id"] === p["owner_id"] and execution["attempt_id"] === p["attempt_id"],
         true <- Lease.duration?(duration) and not Map.has_key?(p, "lease_until"),
         true <- until_ms > now and until_ms === Lease.claim_until(p, execution, now) do
      Map.take(reply, [:lease_until, :lease_remaining_ms]) ===
        Lease.acknowledgement(until_ms, now)
    else
      _ -> false
    end
  end

  defp valid_claim_grant?(_, _), do: true

  @doc """
  Resolve a store option into a `{module, config}` tuple, or `nil` for "no store".

    * `nil`        → `nil` (no persistence — default).
    * `:ets`       → `{ExAgent.Store.ETS, ExAgent.Store.ETS}` (default table).
    * `{mod, cfg}` → as-is. PostgreSQL checks Repo shape, table name and options
      before any IO. An invalid descriptor raises `ArgumentError`.
    * `mod`        → `{mod, []}`.
  """
  @spec normalize(term()) :: t() | nil
  def normalize(nil), do: nil

  def normalize(%Scope{store: {Postgres, config}} = scope) do
    Postgres.validate_config!(config)
    scope
  end

  def normalize(%Scope{} = scope), do: scope
  def normalize(:ets), do: {ExAgent.Store.ETS, ExAgent.Store.ETS}

  def normalize({Postgres, config} = store) do
    Postgres.validate_config!(config)
    store
  end

  def normalize(Postgres), do: normalize({Postgres, []})
  def normalize({mod, config}) when is_atom(mod), do: {mod, config}
  def normalize(mod) when is_atom(mod), do: {mod, []}

  @doc """
  Scope snapshot operations to an application-supplied namespace (nonempty UTF-8
  string). Nil preserves legacy keys. Use the same namespace on Server/Session
  and Event topic helpers; never obtain it from untrusted stored data.

  Existing snapshot callbacks receive versioned encoded IDs. Loads verify the
  exact stored ID before restoring its logical value; no legacy fallback occurs.
  Lists omit other namespaces and report unreadable snapshots in scope. Direct backend calls bypass
  this dispatch boundary. This provides neither distributed claims nor access
  control against the application itself.
  """
  @spec scoped(term(), String.t() | nil) :: t() | nil
  def scoped(store, namespace) do
    case {RuntimeIdentity.validate(namespace, ""), normalize(store)} do
      {:ok, %Scope{namespace: ^namespace} = scope} -> scope
      {:ok, %Scope{}} -> raise ArgumentError, "store namespace mismatch"
      {:ok, nil} -> nil
      {:ok, normalized} when is_nil(namespace) -> normalized
      {:ok, normalized} -> %Scope{store: normalized, namespace: namespace}
      _ -> raise ArgumentError, "invalid namespace"
    end
  end

  @doc """
  Return the effective namespace of a Store scoped with a non-nil namespace
  by `scoped/2`. An unscoped Store or `nil` raises `FunctionClauseError`.
  """
  @spec namespace(scoped()) :: String.t()
  def namespace(%Scope{namespace: namespace}), do: namespace

  @doc false
  @spec scope_parts(term()) :: {:ok, scoped(), {module(), term()}, String.t()} | :error
  def scope_parts(%Scope{store: store, namespace: namespace} = scope),
    do: {:ok, scope, store, namespace}

  def scope_parts(_), do: :error

  @doc "Persist an agent snapshot via the resolved `{module, config}` tuple."
  @spec save_agent_snapshot(t(), Snapshot.t()) :: :ok | {:error, term()}
  def save_agent_snapshot(%Scope{} = scope, %Snapshot{} = snapshot),
    do: Scope.save(scope, :agent, snapshot)

  def save_agent_snapshot({mod, config}, %Snapshot{} = snapshot) do
    with :ok <- RuntimeIdentity.validate(nil, snapshot.agent_id),
         do: protect(fn -> mod.save_agent_snapshot(config, snapshot) end, :save)
  end

  @doc "Load an agent snapshot via the resolved tuple."
  @spec load_agent_snapshot(t(), String.t()) ::
          {:ok, Snapshot.t()} | {:error, term()}
  def load_agent_snapshot(%Scope{} = scope, agent_id), do: Scope.load(scope, :agent, agent_id)

  def load_agent_snapshot({mod, config}, agent_id) do
    with :ok <- RuntimeIdentity.validate(nil, agent_id),
         do: protect(fn -> mod.load_agent_snapshot(config, agent_id) end, :load)
  end

  @doc """
  List all agent snapshots in the requested namespace (or all unscoped snapshots
  for a plain tuple). A successful empty inventory returns `{:ok, []}`.
  An unreadable backend or snapshot returns `{:error, reason}`.
  """
  @spec list_agent_snapshots(t()) :: {:ok, [Snapshot.t()]} | {:error, term()}
  def list_agent_snapshots(%Scope{store: store, namespace: namespace}),
    do: protect(fn -> Scope.list(store, namespace) end, :load)

  def list_agent_snapshots({_mod, _config} = store),
    do: protect(fn -> Scope.list(store, nil) end, :load)

  @doc """
  Page standalone agent snapshot IDs, revisions and store update times.
  The page omits session snapshots and continuation records, including those
  written by a Server configured with `:continuation`.
  Use `limit: 1..100` and `after: cursor` in a keyword list. The default limit
  is 50. Pass the opaque cursor back to the same Store and namespace. Rows follow
  physical key order. Changes between pages are visible.

  Returns `{:ok, %{items: headers, cursor: cursor_or_nil}}` or `{:error, reason}`.
  Invalid options raise `ArgumentError`. A malformed cursor or a cursor from
  a different query returns `{:error, :invalid_scan}`.
  A store without this optional read returns `:unsupported_store_capability`.
  Use `list_agent_snapshots/1` for a full integrity check.
  """
  @spec list_agent_headers(t(), keyword()) :: {:ok, header_page()} | {:error, term()}
  def list_agent_headers(store, opts \\ []) do
    opts = Cursor.options!(opts, "Store.list_agent_headers")

    case store do
      %Scope{store: adapter, namespace: namespace} -> Scope.headers(adapter, namespace, opts)
      {_mod, _config} -> Scope.headers(store, nil, opts)
    end
  end

  @doc "Delete an agent snapshot via the resolved tuple."
  @spec delete_agent_snapshot(t(), String.t()) :: :ok | {:error, term()}
  def delete_agent_snapshot(%Scope{} = scope, agent_id), do: Scope.delete(scope, :agent, agent_id)

  def delete_agent_snapshot({mod, config}, agent_id) do
    with :ok <- RuntimeIdentity.validate(nil, agent_id),
         do: protect(fn -> mod.delete_agent_snapshot(config, agent_id) end, :save)
  end

  @doc "Persist a session snapshot via the resolved tuple."
  @spec save_session_snapshot(t(), SessionSnapshot.t()) :: :ok | {:error, term()}
  def save_session_snapshot(%Scope{} = scope, %SessionSnapshot{} = snapshot),
    do: Scope.save(scope, :session, snapshot)

  def save_session_snapshot({mod, config}, %SessionSnapshot{} = snapshot) do
    with :ok <- RuntimeIdentity.validate(nil, snapshot.session_id),
         do: protect(fn -> mod.save_session_snapshot(config, snapshot) end, :save)
  end

  @doc "Load a session snapshot via the resolved tuple."
  @spec load_session_snapshot(t(), String.t()) ::
          {:ok, SessionSnapshot.t()} | {:error, term()}
  def load_session_snapshot(%Scope{} = scope, session_id),
    do: Scope.load(scope, :session, session_id)

  def load_session_snapshot({mod, config}, session_id) do
    with :ok <- RuntimeIdentity.validate(nil, session_id),
         do: protect(fn -> mod.load_session_snapshot(config, session_id) end, :load)
  end

  @doc "Delete a session snapshot via the resolved tuple."
  @spec delete_session_snapshot(t(), String.t()) :: :ok | {:error, term()}
  def delete_session_snapshot(%Scope{} = scope, session_id),
    do: Scope.delete(scope, :session, session_id)

  def delete_session_snapshot({mod, config}, session_id) do
    with :ok <- RuntimeIdentity.validate(nil, session_id),
         do: protect(fn -> mod.delete_session_snapshot(config, session_id) end, :save)
  end

  @doc false
  def protect(fun, operation) do
    case fun.() do
      :ok when operation == :save -> :ok
      {:ok, _} = result when operation == :load -> result
      {:error, _} = error -> error
      _ -> {:error, :invalid_store_return}
    end
  rescue
    exception -> {:error, {:exception, exception}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
