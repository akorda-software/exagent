defmodule ExAgent.Server do
  @moduledoc stability: :stable
  @moduledoc """
  Supervised owner of conversational history, model state and accumulated usage.

  **Stability — Stable.**

  Runs execute in owned supervised tasks. Stopping or killing the Server kills
  its active worker; external effects and detached user processes cannot be undone.
  After admission, `chat/3` waits for the run outcome. `send_message/3` and
  `steer/3` return an admission receipt with the reserved run and request IDs.
  Both accept an optional `:idempotency_key` for retry and `receipt/2` lookup
  after a lost reply. A receipt acknowledges admission. Execution and
  completion have their own outcomes.
  Each request function accepts only its own options, as a keyword list with
  known, unique keys. Invalid options raise `ArgumentError` before submission.
  A malformed prompt fails admission with `{:error, :invalid_prompt}` or
  `{:error, {:invalid_prompt_part, index}}` before it can occupy a queue slot.

  ## States

  `health/1` reports one of these statuses:

    * `:idle`: no run is active; queued turns start in order.
    * `:running`: one owned worker executes a run. `chat/3`, `set_model/3` and
      `reset/2` return `{:error, :busy}`. `send_message/3` and `steer/3` queue
      by default. Pass `queue: false` to `send_message/3` to require an idle Server.
    * `:paused`: a durable continuation waits for `decide/4` or
      `supply_result/4`, then `resume/3` with the decision's reference.
      Use `abort_run/3` to cancel it.
    * `:blocked`: the durable continuation needs recovery because its record is
      claimed or uncertain, its last save is unconfirmed, or a continuation run
      failed. Confirm the pending checkpoint, reconcile an outstanding effect
      or resume a ready record. For an interrupted claim, use `abort/2` after
      the stored lease expires.
    * `:reset_required`: the restored history ends in an unanswered tool batch.
      `reset/2` clears the history and leaves this state.

  In `:paused`, `:blocked` and `:reset_required`, `chat/3` and `set_model/3`
  return `{:error, :continuation_pending}` and queued turns wait. A blocked
  owner also returns that error for fresh asynchronous turns.
  `reset/2` returns the same error in `:paused` and `:blocked`.

  ## Persistence

  With an opt-in Store, terminal success follows a confirmed checkpoint. A failed
  save returns `ExAgent.CheckpointError`, preserving the execution outcome and
  new state in memory. Until `checkpoint/2` confirms it, mutations return
  `{:error, :checkpoint_pending}` and queued turns wait. A queued turn may still
  be removed by its receipt with `abort_run/3`. `checkpoint/2` retries only saving.
  Adapter IO is synchronous and must be bounded by the adapter.
  Recovery restores conversation data, never replays tools or queued work.

  `health/1` and terminal event payloads carry the same `:persistence` map:
  `%{mode: :disabled | :snapshot | :atomic, status: :confirmed | :unconfirmed,
  revision: non_neg_integer() | nil, error: map() | nil}`.
  Health reports the owner's revision. A terminal event reports the revision
  it acknowledges. While `status` is `:unconfirmed`, the Store may hold an
  earlier revision and `error` describes the failed save.
  A C7 SQL 4 error appears as `{:store_migration_required, 4}` in
  `ExAgent.CheckpointError` and as a bounded `"store_migration_required"`
  diagnostic with `version: 4` in health and terminal events. Apply the
  migration, rebuild existing run headers, then retry `checkpoint/2`.

  ## Calls without a reply

  `{:error, :unavailable}` means dispatch could not reach an owner or the
  stopping owner explicitly acknowledged that it discarded the request unread.
  `{:error, {:delivery_unconfirmed, request_id}}` means admission could not
  be confirmed. The ID was assigned before sending.
  `{:error, :result_unconfirmed}` means a request was sent and its effect may
  have happened. Reads return `{:ok, value}` or `{:error, :unavailable}` on
  loss of the owner or timeout (default 5000 ms). Cursor and Store errors retain their reasons.

  ## Events

  Events (`ExAgent.Event`, envelope version 2) use the agent topic and a `seq`
  local to `emitter_id`. A run's elements are the same as `ExAgent.run_stream/3`
  (`Event.payload/2`); pass `stream_text: true` for `:text_delta` and
  `tool_call_deltas: true` for `:tool_call_delta`, and `child_events: :all` for
  the elements of children started with `ExAgent.run_child/4`. Frame3
  delegation emits its live start and stop with the child's lineage. The
  candidate `:child_run_stopped` event carries the observed status. UI readers
  use `attach/3` with `delivery: :demand` and
  read a bounded batch with `events_since/3`. After applying it, acknowledge
  its notice and cursor with `ack_events/4`. Each attached reader has at most
  one pending notice. Read `history_page/2` and check
  `receipt/2` for any unconfirmed submission when a cursor expires.

  Each event is published synchronously to the optional `:pubsub` and kept
  in the bounded event buffer. PubSub sends full events without a per-reader
  bound and is intended for hosts that control how they consume them. It also
  carries transient tool data, which is excluded from replay and demand reads.
  With `event_buffer: false` and no `:pubsub`, events are discarded.
  """
  use GenServer
  require Logger
  import ExAgent.RuntimeIdentity, only: [generate_id: 1]

  alias ExAgent.{
    CallTimeout,
    Catalog,
    CheckpointError,
    Event,
    PubSub,
    Retention,
    RunEvent,
    RunError,
    RuntimeCheckpoint,
    ServerCall,
    Store
  }

  alias ExAgent.Continuation.{Checkpoint, Record, RunHeader, ScopeLedger, ToolEvidence}
  alias ExAgent.Message.Usage
  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.{Options, UsageCoverage}
  alias ExAgent.Event.Buffer
  alias ExAgent.Store.FollowUps
  alias ExAgent.Server.{AcceptedRows, Admission, Draft, Fork, HistoryPage, Snapshot}
  alias ExAgent.Observability.OpenTelemetry, as: Observability

  @start_options ~w(agent agent_id name store pubsub namespace metadata max_pending
                    max_input_bytes max_pending_bytes max_history_bytes continuation catalog observability
                    event_buffer idle_timeout hibernate_after missing max_admission_receipts)a
  @forwarded_request_options ~w(deps model_settings stream_text tool_call_deltas child_events
                                estimate_cost deadline max_concurrent_requests max_concurrent_tools permissions
                                approve usage_limits)a
  @request_base @forwarded_request_options ++ ~w(observability trace_context)a
  @chat_options @request_base ++ ~w(message_history timeout request_id)a
  @submit_options @chat_options ++ [:idempotency_key]
  @send_options [:queue | @submit_options]
  @resume_options @request_base ++ ~w(timeout)a
  @request_candidate_options [:observability, :usage_limits]
  @payload_limits [:max_input_bytes, :max_pending_bytes, :max_history_bytes]
  @empty_usage Usage.sum([])

  defmodule State do
    @moduledoc false
    # Crash reports print callback arguments, including this state, in the stacktrace.
    @derive {Inspect, only: [:agent_id, :namespace, :status, :revision]}
    defstruct agent: nil,
              model: nil,
              history: [],
              history_index: nil,
              guarded_history?: false,
              definition_output_guarded?: false,
              output_guarded?: false,
              usage: Usage.sum([]),
              status: :idle,
              last_failure: nil,
              current: nil,
              last_activity: nil,
              idle_timeout: :infinity,
              idle_timer: nil,
              attachments: %{},
              event_waiters: MapSet.new(),
              event_readers: %{},
              pending: :queue.new(),
              pending_cancellations: MapSet.new(),
              max_pending: 8,
              max_admission_receipts: Admission.default_limit(),
              admissions: Admission.blank(),
              pending_bytes: 0,
              max_input_bytes: 1_048_576,
              max_pending_bytes: 8_388_608,
              max_history_bytes: 8_388_608,
              pubsub: {ExAgent.PubSub.None, []},
              store: nil,
              topic: nil,
              agent_id: nil,
              namespace: nil,
              seq: 0,
              metadata: %{},
              snapshot_metadata: nil,
              emitter_id: nil,
              revision: 0,
              snapshot_fence: :absent,
              checkpoint_snapshot: nil,
              checkpoint_error: nil,
              continuation_config: nil,
              catalog: nil,
              continuation_reference: nil,
              continuation_request_id: nil,
              continuation_checkpoint: nil,
              continuation_checkpoint_error: nil,
              continuation_abort: nil,
              continuation_watch: nil,
              conversation_gate: nil,
              conversation_drain: [],
              # a cluster registry kept another owner while a run was active
              superseded_by: nil,
              stopped?: false,
              observability: nil,
              # bounded replay buffer of published events (nil when disabled)
              event_buffer: nil,
              events: Buffer.empty(),
              event_count: 0,
              event_bytes: 0,
              # seq of the newest event no longer buffered
              event_floor: 0
  end

  @doc validated_options: {@start_options, [:agent]},
       candidate_options: [:catalog, :observability]
  @doc """
  Start with `:agent` and optional `:agent_id`, `:name`, `:store`, `:pubsub`,
  `:namespace` (trusted application string, nil for legacy), `:metadata`,
  `:max_pending` (8), `:observability`, `:continuation` and `:event_buffer`.

  `:event_buffer` bounds the events kept for `events_since/2`:
  `[max_events: 1024, max_bytes: 524_288]` by default (`max_events` in
  1..65536, `max_bytes` in 1..67108864, measured as Erlang external term size
  of each event), or `false` to keep none. The oldest events leave first, and
  an event larger than `max_bytes` is never kept.

  Option values are validated before starting the process. A malformed list,
  an unknown or duplicate key or an invalid value raises `ArgumentError` naming
  the key, never its value. With a Store, `:metadata` must encode as a JSON
  object. `:continuation` follows the agent configuration in the durability
  guide; the Server supplies its `:store` and `:id`.
  A continuation definition with CodeMode returns
  `{:error, {:unsupported, {:code_mode, :continuation}}}` at startup.

  Only Store `:not_found` starts a new conversation. A Store load failure or an
  invalid or incompatible snapshot returns `{:error, {:restore_failed, reason}}`.
  The candidate `:catalog` option supplies historical agent
  definitions for a Server with continuations. New turns use the configured
  agent and binding. An open record from another version restores and resumes
  using its exact catalogue entry. To start new turns after reading a settled
  record from another version, adopt the current binding with
  `ExAgent.Continuation.adopt/4` and reopen the owner.

  Set `missing: :error` to return `{:error, :not_found}` for an absent conversation.
  A finite `:idle_timeout` requires a Store. After the last activity, eviction
  waits for confirmed persistence, empty work, an empty mailbox and no attached
  processes. `GenServer.stop/2` reports the dropped work as `ExAgent.Conversations.stop/3` does.
  `:hibernate_after` controls OTP hibernation. Both timeouts default to infinity.

  Payload admission options are `:max_input_bytes` (1MiB), `:max_pending_bytes`
  and `:max_history_bytes` (8MiB each), all integers from 1 byte to 64MiB.
  Sizes use uncompressed Erlang external term format (ETF), including option,
  dependency and callback terms where measured. Queued work rechecks input
  and history when dequeued. Pending count or bytes can return `:queue_full`.
  Health exposes charged pending bytes.

  `:max_admission_receipts` (256 by default, in 1..256) bounds live keyed
  receipts per conversation. Submissions and Jobs notices share this window.
  A new key at capacity returns `{:error, :receipt_limit}`. Live receipts keep
  their original expiries and remain readable and retryable at capacity.

  The owner checks existing or supplied history at admission and restore.
  The run uses the smaller of the Server and agent history limits. A
  `RunError` with `{:retention_limit_exceeded, details}` reports `boundary: :input`
  when the initial run history, including the new prompt, exceeds the cap.
  It reports `boundary: :history` when retaining new messages would exceed it.
  Canonical history is never silently truncated. These checks apply to
  already materialized terms. Caller timeout does not cancel work.
  """
  def start_link(opts), do: start_managed_link(opts, nil)

  @doc false
  def start_managed_link(opts, gate) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Server options must be a keyword list")

    {name, opts} =
      case Keyword.validate(opts, @start_options) do
        {:ok, validated} ->
          Keyword.pop(validated, :name)

        {:error, keys} ->
          raise ArgumentError, "unknown or duplicate Server options: #{inspect(keys)}"
      end

    hibernate = ExAgent.CallTimeout.validate!(Keyword.get(opts, :hibernate_after, :infinity))
    prepared = opts |> prepare!() |> Map.put(:conversation_gate, gate)

    with :ok <- continuation_definition(prepared.agent, prepared.continuation),
         do: GenServer.start_link(__MODULE__, prepared, name: name, hibernate_after: hibernate)
  end

  @doc """
  Child specification with id `{:exagent_server, agent_id}` (or the `:name`),
  restarted only after an abnormal exit. A missing `:agent_id` is generated once
  so that supervisor restarts restore the same conversation.
  """
  def child_spec(opts) do
    start_opts = ExAgent.RuntimeIdentity.with_child_id(opts, :agent_id, "agent_")

    %{
      id: {:exagent_server, opts[:agent_id] || opts[:name] || make_ref()},
      start: {__MODULE__, :start_link, [start_opts]},
      restart: :transient
    }
  end

  @doc validated_options: {@chat_options, []}, candidate_options: @request_candidate_options
  @doc """
  Execute a run and wait for its outcome. Options are `:deps`, `:model_settings`, `:stream_text`,
  `:tool_call_deltas`, `:child_events`, `:estimate_cost`, `:deadline`, `:max_concurrent_requests`,
  `:max_concurrent_tools`, `:permissions`,
  `:approve`, `:observability`, `:trace_context`, `:message_history`, `:timeout`,
  and `:request_id`. A `%ExAgent.UsageLimits{}` in the candidate `:usage_limits` option
  tightens the agent's limits for this turn. The smaller threshold wins for
  each field, and strict accounting wins when both policies are supplied.
  Explicit `:message_history` overrides accumulated context. The Server owns
  the run ID, event and progress callbacks, and instruction management.

  Jobs start a host turn with an explicit `ExAgent.Message.Part.JobNotice`.
  Ordinary text and multimodal prompts are user input. The Server never infers
  host activity from the contents of a prompt.

  Invalid option values raise `ArgumentError` in the caller, as in `ExAgent.run/3`.
  A Server started with `:continuation` persists `:ask` decisions for `decide/4`,
  so it also rejects an `:approve` callback that way.

  `:timeout` bounds the caller's wait. Pass `:infinity` (the default) or an
  integer in `0..4_294_967_295` milliseconds. An invalid wait raises
  `ArgumentError` before sending the chat request.
  If the call exits without a reply, returns `{:error, :result_unconfirmed}`.
  The Server may still complete the turn. A supplied `:request_id` lets the
  caller correlate its events after a timeout.

  Use `send_message/3` with `queue: false` for a recoverable admission that
  also requires an idle Server. See `receipt/2` for the retention boundary.
  """
  @spec chat(GenServer.server(), term(), keyword()) ::
          {:ok, ExAgent.Result.t()} | {:error, term()}
  def chat(server, prompt, opts \\ []) do
    opts = request_options!(opts, @chat_options)
    timeout = ExAgent.CallTimeout.validate!(Keyword.get(opts, :timeout, :infinity))
    call!(server, {:chat, prompt, opts}, timeout, :result_unconfirmed)
  end

  @typedoc "Immutable UTC expiry in milliseconds (0..9223372036854775807) and a UTF-8 client ID of 1..512 bytes."
  @type admission_key :: {non_neg_integer(), String.t()}
  @typedoc "Confirmed cancellation of a keyed queued turn within its receipt window."
  @type cancelled_admission_receipt :: %{
          run_id: String.t(),
          request_id: String.t(),
          namespace: String.t() | nil,
          status: :cancelled_before_start,
          reason: :cancelled | :stopped | :superseded,
          persistence: %{
            mode: :disabled | :atomic,
            status: :confirmed,
            revision: pos_integer(),
            error: nil
          }
        }

  @typedoc "Admission of a turn or its confirmed cancellation before start."
  @type admission_receipt ::
          %{run_id: String.t(), request_id: String.t(), status: :admitted}
          | cancelled_admission_receipt()

  @typedoc "Content-free metadata for a turn observed by the live conversation owner."
  @type turn :: %{
          run_id: String.t(),
          request_id: String.t() | nil,
          admission_key: admission_key() | nil,
          status: :running | :paused | :blocked | :queued | :cancellation_unconfirmed
        }

  @doc """
  Mint a key before sending a logical turn. Call `new_admission_key()` for the
  default 15-minute window or pass an integer TTL in `1..4_294_967_295`
  milliseconds directly, for example `new_admission_key(60_000)`.
  A new receipt requires an expiry
  at most `4_381_367_295` milliseconds ahead of the admission clock (the Store
  clock for C7). A later expiry returns `{:error, :idempotency_expiry_out_of_range}`.
  """
  @spec new_admission_key(pos_integer()) :: admission_key()
  def new_admission_key(ttl_ms \\ 900_000), do: Admission.new_key(ttl_ms)

  @doc """
  Encode a turn's admission key as a URL-safe string for HTTP clients.
  Keep the encoded key unchanged across retries. It is scoped by the Server on
  receipt, has the original expiry and grants no authorization.
  """
  @spec encode_admission_key(admission_key()) :: String.t()
  defdelegate encode_admission_key(key), to: Admission, as: :encode_key

  @doc """
  Decode a key created by `encode_admission_key/1`. This checks the encoding;
  the Server checks expiry, scope and admission state when the key is used.
  """
  @spec decode_admission_key(term()) :: {:ok, admission_key()} | {:error, :invalid_admission_key}
  defdelegate decode_admission_key(encoded), to: Admission, as: :decode_key

  @doc """
  Read the admission receipt within this conversation. Status `:admitted`
  confirms the reserved run ID. That run may still be queued or require
  reconciliation. Status `:cancelled_before_start` confirms the queued turn's
  outcome and carries its receipt revision.
  Before returning `{:error, :idempotency_expired}`, admission records the clock
  watermark and prunes expired receipts. Reconcile the original turn before
  submitting it with a new key.

  C7 Servers retain receipts in the scoped atomic Store. A lookup with no
  matching live receipt there returns `{:error, :not_found}`. Recovery across
  owner replacement requires that the same Store and its data survive.
  PostgreSQL receipt operations require Store migration 5.

  Without C7, receipts last for the lifetime of the Server process, including
  when snapshot persistence is enabled. A missing receipt in this mode returns
  `{:error, :receipt_not_durable}`. Reconcile an unconfirmed turn after owner
  replacement before resubmitting, even with the same key.

  `:timeout` bounds the lookup (5,000 ms by default). An absent owner or a
  lookup that could not obtain a reply returns `{:error, :unavailable}`.
  """
  @spec receipt(GenServer.server(), admission_key(), keyword()) ::
          {:ok, admission_receipt()} | {:error, term()}
  def receipt(server, key, opts \\ []) do
    Admission.validate_key!(key)
    read(server, {:receipt, key}, opts)
  end

  @doc validated_options: {@send_options, []}, candidate_options: @request_candidate_options
  @doc """
  Submit a turn and acknowledge admission before waiting for completion.

  Accepts the options of `chat/3`, plus `:idempotency_key` and
  `:queue` (default `true`). The receipt always includes the reserved run ID
  and request ID. A continuation Server claims a keyed receipt in the scoped
  Store before dispatch. A retry with the same key, admission mode and input
  returns the retained receipt. Without a continuation, the key only
  deduplicates within the same Server process. With `queue: false`, a fresh
  submission follows the idle-only admission rules of `chat/3`.

  A blocked owner refuses fresh submissions with
  `{:error, :continuation_pending}`, or `:checkpoint_pending` while it has
  an unconfirmed checkpoint. Existing admission receipts remain readable.
  With an infinite `:idle_timeout`, a paused or reset-required
  continuation Server reads its fence before admitting a queued turn.
  It stops and returns `{:error, :superseded}` if another writer advanced it.

  `:timeout` bounds the admission wait (5,000 ms by default). It accepts
  `:infinity` or an integer in `0..4_294_967_295` milliseconds. It is
  independent of the run's `:deadline` and is excluded from keyed admission.

  A missing `:request_id` is generated before sending, so a call that
  exits without a reply returns `{:error, {:delivery_unconfirmed, request_id}}`.
  An unconfirmed Store admission uses the same reply. Check `receipt/2` with
  the original key or correlate events for that request. `{:error, :unavailable}`
  means there was no reachable owner or the owner rejected the request
  before admitting it. An invalid `:request_id` returns
  `{:error, :invalid_request_id}` without sending.
  """
  @spec send_message(GenServer.server(), term(), keyword()) ::
          {:ok, admission_receipt()} | {:error, term()}
  def send_message(server, prompt, opts \\ []) do
    opts = request_options!(opts, @send_options)
    {queue?, opts} = Keyword.pop(opts, :queue, true)
    Options.check!(is_boolean(queue?), "Server.send_message", :queue, "a boolean")
    submit(server, if(queue?, do: :send_message, else: :send_if_idle), prompt, opts)
  end

  @doc false
  def send_follow_up(server, store, %JobNotice{} = notice, opts) do
    opts = Keyword.put(request_options!(opts, @request_base), :request_id, notice.job_id)

    call!(
      server,
      {:activity, {:follow_up_notice, store, notice, opts}},
      CallTimeout.default(),
      {:delivery_unconfirmed, notice.job_id}
    )
  end

  @doc stability: :candidate
  @doc candidate_variants: [:fork_limit]
  @doc """
  Fork before a settled user turn and submit its original prompt to the branch.

  Set `destination: {manager, new_id}` for a Conversations manager that restores
  the same scoped Store. By default this selects the latest user turn. Pass its
  root run ID as `:at` to select explicitly and `:prompt` to submit an edit.
  `:run_options` are the options of `send_message/3` for the new turn, except for
  history override and queueing. An optional `:admit` function receives the
  branch key and validated prompt after branch creation and before the send.
  Return `:ok` to proceed or `{:error, reason}` to refuse admission. Use
  `:timeout` for fork acknowledgement and destination activation.

  On success the result includes `:branch` and the normal admission receipt.
  A missing destination manager uses no family slot. A refused admission
  releases and seals the branch ID if it is still eligible for
  `ExAgent.Conversations.discard_fork/2`. A family capped at 64 branches
  returns `{:error, :fork_limit}`. Release unused slots with
  `ExAgent.Conversations.discard_fork/2`.

  An error with a retained branch is `{:error, {:branch_created, branch, reason}}`.
  Use the same destination ID and an admission key to look up delivery if
  the result was unconfirmed.
  The host authorizes the source and owns the destination's application row.
  """
  @spec regenerate(GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def regenerate(server, opts) do
    opts =
      Options.validate!(
        opts,
        "Server.regenerate",
        [
          :destination,
          at: :last_user,
          prompt: nil,
          run_options: [],
          admit: nil,
          timeout: CallTimeout.default()
        ],
        [:destination]
      )

    {manager, new_id} =
      case opts[:destination] do
        {manager, id} when is_atom(manager) and not is_nil(manager) -> {manager, id}
        _ -> Options.invalid!("Server.regenerate", :destination, "{manager, new_id}")
      end

    Options.check!(
      Record.text?(new_id),
      "Server.regenerate",
      :destination,
      "a manager and a destination ID of 1–512 UTF-8 bytes"
    )

    timeout = CallTimeout.validate!(opts[:timeout])
    at = opts[:at]

    Options.check!(
      at == :last_user or Record.text?(at),
      "Server.regenerate",
      :at,
      "a root run ID or :last_user"
    )

    admit = opts[:admit]

    Options.check!(
      is_nil(admit) or is_function(admit, 2),
      "Server.regenerate",
      :admit,
      "a binary function"
    )

    run = request_options!(opts[:run_options], @submit_options -- [:message_history])

    with :ok <- valid_request_id(run[:request_id]),
         :ok <- validate_replacement(opts[:prompt]),
         :ok <- ExAgent.Conversations.admission_open(manager),
         {:ok, {branch, original, store, generation}} <-
           ExAgent.Conversations.branch(server, new_id, {:before, at}, timeout) do
      key = {branch.namespace, new_id}
      prompt = opts[:prompt] || original

      result =
        with {:ok, _} <- ExAgent.Message.Part.User.normalize_content(prompt),
             :ok <- admit_branch(admit, key, prompt) do
          case ExAgent.Conversations.call(
                 manager,
                 key,
                 fn pid ->
                   case ServerCall.read(pid, {:fork_store, store, key}, timeout) do
                     :ok -> send_message(pid, prompt, Keyword.put(run, :queue, false))
                     {:error, _} = error -> error
                   end
                 end,
                 create: false,
                 timeout: timeout
               ) do
            {:error, reason}
            when reason in [:unavailable, :not_found, :destination_store_mismatch] ->
              {:discard, reason}

            result ->
              result
          end
        else
          {:error, reason} -> {:discard, reason}
        end

      case result do
        {:ok, receipt} ->
          {:ok, Map.put(receipt, :branch, branch)}

        {:discard, reason} ->
          case Fork.discard(store, new_id, generation) do
            :ok -> {:error, reason}
            {:error, _} -> {:error, {:branch_created, branch, reason}}
          end

        {:error, reason} ->
          {:error, {:branch_created, branch, reason}}
      end
    end
  end

  defp validate_replacement(nil), do: :ok

  defp validate_replacement(prompt) do
    with {:ok, _} <- ExAgent.Message.Part.User.normalize_content(prompt), do: :ok
  end

  defp admit_branch(nil, _, _), do: :ok

  defp admit_branch(fun, key, prompt) do
    case fun.(key, prompt) do
      :ok -> :ok
      {:error, _} = error -> error
      _ -> {:error, :admission_policy}
    end
  end

  @doc stability: :candidate
  @doc """
  Read the latest user turn's root run ID and prompt from an idle owner.
  Use the returned ID as `:at` when staging an edit in a trusted host.
  """
  @spec regeneration_target(GenServer.server(), keyword()) :: {:ok, map()} | {:error, term()}
  def regeneration_target(server, opts \\ []), do: read(server, :regeneration_target, opts)

  @doc validated_options: {@submit_options, []}, candidate_options: @request_candidate_options
  @doc """
  Submit a turn at the front of the queue. Accepts the same options as
  `send_message/3` except `:queue` and returns the same admission receipt.
  """
  @spec steer(GenServer.server(), term(), keyword()) ::
          {:ok, admission_receipt()} | {:error, term()}
  def steer(server, prompt, opts \\ []),
    do: submit(server, :steer, prompt, request_options!(opts, @submit_options))

  @doc stability: :candidate
  @doc """
  Correct the volatile root run identified by its `:run_started` event.
  Waits until a fresh model request takes the correction or the run ends.
  Returns the same receipt or refusal as `ExAgent.Steering.correct/2`.
  A different or finished run returns `{:error, :run_not_active}`.
  Continuation Servers return `{:error, {:unsupported, :continuation_steering}}`.
  """
  @spec steer_run(GenServer.server(), String.t(), String.t()) ::
          {:ok, ExAgent.Steering.receipt()} | {:error, term()}
  def steer_run(server, run_id, text) when is_binary(text) do
    request = {:steering_handle, run_id, Retention.bytes(text)}

    with {:ok, handle} <- ServerCall.read(server, request, :infinity),
         do: ExAgent.Steering.correct(handle, text)
  end

  def steer_run(_, _, _), do: {:error, :invalid_prompt}

  defp submit(server, kind, prompt, opts) do
    {timeout, opts} = Keyword.pop(opts, :timeout, CallTimeout.default())
    timeout = CallTimeout.validate!(timeout)
    id = request_id(opts)

    if ExAgent.Continuation.Record.text?(id) do
      request = turn_request(kind, prompt, Keyword.put(opts, :request_id, id))
      call!(server, request, timeout, {:delivery_unconfirmed, id})
    else
      {:error, :invalid_request_id}
    end
  end

  defp turn_request(kind, prompt, opts) do
    if Keyword.has_key?(opts, :idempotency_key),
      do: {:keyed, kind, prompt, opts},
      else: {kind, prompt, opts}
  end

  @abort_options [timeout: 5_000, cancel_follow_ups: false]
  @doc candidate_options: [:cancel_follow_ups]
  @doc """
  Cancel the Server's current work, including a pending durable continuation.
  `:timeout` (5000 ms) bounds the caller's wait, including Store IO.
  A call that exits without a reply returns `{:error, :result_unconfirmed}`.
  Repeating this call can cancel the next queued run once it starts.
  An observed C7 pause uses the same cancellation as `abort_run/3`.
  On a blocked continuation, `:ok` can confirm a fence while an outstanding
  effect keeps the Server blocked. Inspect it with `continuation/2`.
  After a lease failure, wait for the stored horizon before aborting.
  Use `abort_run/3` to target a specific turn.

  Pass candidate `:cancel_follow_ups` as true when ending a conversation
  with scheduled follow-ups. The call also clears its pending jobs in the
  conversation's ETS or PostgreSQL Store. A Store error leaves that cleanup
  unconfirmed even if the turn cancellation committed.
  """
  def abort(server, opts \\ []) do
    opts = Options.validate!(opts, "Server.abort", @abort_options)
    timeout = CallTimeout.validate!(opts[:timeout])

    Options.check!(
      is_boolean(opts[:cancel_follow_ups]),
      "Server.abort",
      :cancel_follow_ups,
      "a boolean"
    )

    command = if opts[:cancel_follow_ups], do: :abort_conversation, else: :abort
    ServerCall.call(server, {:activity, command}, timeout, :result_unconfirmed)
  end

  @doc """
  Cancel a queued, active, paused or interrupted turn by `run_id`. Use
  the ID from its admission receipt, run event or continuation details.

  Removing a queued turn releases its bytes and emits
  `:server_request_cancelled` with status `:cancelled_before_start`.
  For a live admission key, the Server first confirms the outcome in the
  receipt. In C7 the event acknowledges that receipt's atomic revision.
  An ambiguous Store acknowledgement can return `:result_unconfirmed`. The
  owner keeps the turn fenced from dispatch and checks the receipt. Retry
  this call with the same run ID, or read the receipt with the original key.
  After the key expires, the live owner can still cancel the queued turn
  with process-local evidence.

  An active or paused cancellation also uses `payload.status`, with
  `:cancelled` for a settled cancellation. `payload.partial` includes the
  accounting observed by a live worker or confirmed by the C7 journal.
  A restored owner uses the same journal evidence as the original owner.

  A paused C7 turn uses the Server's observed record lifetime and revision.
  A resumed C7 turn keeps its run ID and uses the observed revision or the
  resumed worker's claim. The journal orders an active abort against finish.
  A blocked C7 owner can cancel its observed claim by ID, including when a
  replacement owner has just restored it.
  A committed finish keeps its usual terminal and the abort returns
  `{:error, :run_not_active}`.
  A competing transition returns `{:error, :continuation_abort_conflict}`.
  After the Store confirms the cancellation, the Server emits
  `:server_request_cancelled` with the original run and request IDs.
  A lost model response leaves its intent in the journal and its cost unknown.
  `payload.status` is `:uncertain` when a tool or callback still needs reconciliation.
  Both confirmed cancellation states return `:ok`. If the save is
  unconfirmed, retry it with `checkpoint/2`.
  That retry emits the event once it confirms the original transition.
  The snapshot keeps the preceding history and drops the unfinished turn.
  Existing effects remain in the journal. The next queued turn can start
  once the cancellation and any required reconciliation are confirmed.

  Returns `{:error, :run_not_active}` when the ID has no cancellable turn.
  Accepts `:timeout` and the same delivery receipts as `abort/2`.
  """
  @spec abort_run(GenServer.server(), String.t(), keyword()) :: :ok | {:error, term()}
  def abort_run(server, run_id, opts \\ []) do
    timeout = control_timeout!(opts, 5_000)

    ServerCall.call(
      server,
      {:activity, {:abort_run, run_id}},
      timeout,
      :result_unconfirmed
    )
  end

  @doc """
  Replace the model in the running Server. Supply the desired model again after restart.
  `:timeout` (5000 ms) bounds the caller's wait, including model resolution.
  A call that exits without a reply returns `{:error, :result_unconfirmed}`.
  """
  def set_model(server, model, opts \\ []) do
    timeout = control_timeout!(opts, 5_000)

    ServerCall.call(
      server,
      {:activity, {:set_model, model}},
      timeout,
      :result_unconfirmed
    )
  end

  @doc "Read history from the Server with an optional caller timeout."
  @spec history(GenServer.server(), keyword()) ::
          {:ok, [ExAgent.Message.t()]} | {:error, :unavailable}
  def history(server, opts \\ []), do: read(server, :history, opts)

  @doc """
  Read the newest window, or the window ending just before a returned `:before`
  cursor. Supply the last page’s `:head` as `:since` to fetch just the newest
  changes within the window. If its start exceeds the old count, reload the
  window. Items are chronological. `:start` is the first zero-based offset,
  `:total` the current count and `:revision` stays valid across appends. Reset,
  replacement, a change to the public projection of existing rows or owner
  restart expires previous cursors with `{:error, :cursor_expired}`.

  `:limit` defaults to 40 (1..1024) and `:max_bytes` to 65536 (64..67108864).
  The byte limit covers the uncompressed ETF items list. An item too large
  for an empty page becomes `:omitted` at its original position.

  `:projection` defaults to `:messages`. With `:visible_text` each item is
  display text, nil (hidden) or `:omitted`. Structured output, a stream or
  final-output guardrail, an output validator or a handoff catalog sets the page's
  `:output_guarded?` flag. Display successful final output and provisional
  deltas marked `:stream_checked?` for these agents. The owner retains
  these values up to `:max_history_bytes` in UTF-8 bytes, evicting oldest first,
  and includes them in the same checkpoint as the conversation when a Store is set.
  The continuation writer can omit these values to fit its checkpoint limits.
  Structured values use the terminal event's JSON projection and run payload
  byte limit. The owner hides values that fail this projection.
  After restart, protected history and history from snapshots with no recorded
  policy hide assistant text without acceptance evidence, even with a plain
  agent definition. Confirming a failed snapshot save can reveal an existing
  row and expire old cursors.
  The `:chat` projection returns `{:job_notice, %ExAgent.Message.Part.JobNotice{}}`
  for host activity and a `:failure` field with the owner's last turn
  diagnostic. The page reports the owner, event cursor and status at the same instant.

  The page includes `:active_run_id` for `projection: :chat` or
  `include_draft: true`. Its value is the active root run's ID while running
  and `nil` otherwise. With `include_draft: true` the page also returns
  `:draft`, `:commentary`, `:stream_checked?` and `:draft_limit`.
  The drafts contain the active root run's answer and narration respectively,
  including deltas evicted from the event buffer. For guarded output the draft
  includes only deltas passed by a stream guard. The flag identifies a
  reviewed draft. Both channels are `nil` outside an active run or with
  replay disabled. Each channel has a 1 MiB
  byte limit and becomes `:omitted` on overflow. The page also reports
  `:checkpoint_pending?` when a mutation must wait for a confirmed save.
  """
  @spec history_page(GenServer.server(), keyword()) ::
          {:ok, map()} | {:error, :unavailable | :cursor_expired}
  def history_page(server, opts \\ []) do
    {timeout, options} = HistoryPage.options!(opts)
    ServerCall.read(server, {:history_page, options}, timeout)
  end

  @doc "Read usage from the Server with an optional caller timeout."
  @spec usage(GenServer.server(), keyword()) :: {:ok, Usage.t()} | {:error, :unavailable}
  def usage(server, opts \\ []), do: read(server, :usage, opts)

  @doc """
  Keep this Server active while the attached process lives (up to 1024 distinct pids).

  With `delivery: :demand`, the process receives
  `{:exagent_events_ready, server_pid, notice}` when there is activity to read.
  Pass the reference as `notice:` to `events_since/3` to read a bounded batch.
  After applying the batch, call `ack_events/4` with the notice and applied
  cursor. Only that acknowledgement rearms the reader. Demand requires an
  enabled event buffer.

  Attach before reading the initial history page so later events can wake the
  reader. Repeated attachments are idempotent. Use `detach/2` to stop receiving
  notices before the reader exits.

  The relative `:timeout` (5,000 ms by default) includes owner lookup. Expiry
  before dispatch returns `{:error, :unavailable}`. Losing the acknowledgement
  after dispatch returns `{:error, :result_unconfirmed}`.
  """
  @spec attach(GenServer.server(), pid(), keyword()) ::
          :ok
          | {:error,
             :event_buffer_disabled | :too_many_attachments | :unavailable | :result_unconfirmed}
  def attach(server, pid, opts \\ []) when is_pid(pid) do
    label = "Server.attach"
    opts = Options.validate!(opts, label, delivery: :none, timeout: CallTimeout.default())
    delivery = opts[:delivery]
    Options.check!(delivery in [:none, :demand], label, :delivery, ":none or :demand")
    request = if delivery == :demand, do: {:attach, pid, :demand}, else: {:attach, pid}
    ServerCall.call(server, request, CallTimeout.validate!(opts[:timeout]), :result_unconfirmed)
  end

  @doc """
  Remove a process attachment and its demand subscription. Repeated detachments
  are harmless. A notice already sent can still be in the reader's mailbox.
  The `:timeout` option and acknowledgement rules are the same as for `attach/3`.
  """
  @spec detach(GenServer.server(), pid(), keyword()) ::
          :ok | {:error, :unavailable | :result_unconfirmed}
  def detach(server, pid, opts \\ []) when is_pid(pid) do
    timeout = CallTimeout.from_opts!(opts, "Server.detach")
    ServerCall.call(server, {:detach, pid}, timeout, :result_unconfirmed)
  end

  @doc "Report the server's agent ID, namespace, emitter, queue and persistence status."
  @spec health(GenServer.server(), keyword()) :: {:ok, map()} | {:error, :unavailable}
  def health(server, opts \\ []), do: read(server, :health, opts)

  @doc """
  Read the live turn and queue from the conversation owner in one call.

  Returns the running, paused or blocked turn first, followed by queued turns in
  dispatch order. The list is bounded by `:max_pending` plus one. Each item
  contains only IDs, the original admission key when known, and its status.
  A restored, paused or resumed turn has no live admission key. A queued turn with
  `:cancellation_unconfirmed` is held from dispatch while its cancellation
  is unresolved.

  The queue is process-local. Use the `:run_id` with `abort_run/3` and keep
  the key for `receipt/3` after reconnecting. A receipt can confirm a
  queued cancellation after the owner changes. Authorize access to the
  conversation before exposing turn metadata.

  Accepts `:timeout` (5,000 ms by default). The read uses no Store IO.
  """
  @spec turns(GenServer.server(), keyword()) :: {:ok, [turn()]} | {:error, :unavailable}
  def turns(server, opts \\ []), do: read(server, :turns, opts)

  @doc """
  Replay the buffered events published after `cursor` (`ExAgent.Event.cursor/1`).

  Returns `{:ok, %{items: events, cursor: cursor}}` with events in `seq` order.
  An empty page advances to the emitter's head. A `nil` cursor starts at the
  oldest retained event. The default read returns all remaining buffered events.

  Pass `limit:` (1..65536 events) and `max_bytes:` (64..67108870 bytes) to
  bound a batch. The byte limit covers the uncompressed ETF items list. When
  the first event cannot fit, the read returns `{:error, {:event_too_large, bytes}}`
  with the minimum required size. Retry with a larger limit or rebuild from history.

  For a demand attachment, use `notice: notice` after receiving the ready
  message. The default batch then holds up to 64 events and 262144 bytes.
  An obsolete notice or a notice for another reader returns
  `{:error, :stale_notice}`. A read leaves the notice pending regardless of its
  result. Retry from the last applied cursor after a timeout. When a batch
  applies, use `ack_events/4` with its notice and cursor.

  A cursor of another emitter (the Server restarted), one ahead of the Server
  or one older than the buffer returns `{:error, {:cursor_expired, current}}`
  with the current cursor. Rebuild with `history_page/2` and resume from the
  page's `:event_cursor`. Returns `{:error, :unavailable}` if the Server does not
  reply within `:timeout` (5000 ms by default). A malformed cursor raises
  `ArgumentError` in the caller.
  """
  @spec events_since(GenServer.server(), Event.cursor() | nil, keyword()) ::
          {:ok, %{items: [Event.t()], cursor: Event.cursor()}}
          | {:error,
             {:cursor_expired, Event.cursor()}
             | {:event_too_large, pos_integer()}
             | :stale_notice
             | :unavailable}
  def events_since(server, cursor, opts \\ []) do
    label = "Server.events_since"
    opts = Options.validate!(opts, label, [:limit, :max_bytes, :notice, timeout: 5_000])
    notice = opts[:notice]

    for {key, range} <- [limit: 1..65_536, max_bytes: 64..67_108_870],
        Keyword.has_key?(opts, key) do
      value = opts[key]
      Options.check!(is_integer(value) and value in range, label, key, inspect(range))
    end

    if Keyword.has_key?(opts, :notice),
      do: Options.check!(is_reference(notice), label, :notice, "a notice reference")

    parsed = if is_nil(cursor), do: nil, else: parse_event_cursor!(cursor)
    limit = opts[:limit] || if(notice, do: 64)
    max_bytes = opts[:max_bytes] || if(notice, do: 262_144)
    timeout = ExAgent.CallTimeout.validate!(opts[:timeout])
    ServerCall.read(server, {:events_since, parsed, limit, max_bytes, notice}, timeout)
  end

  @doc """
  Acknowledge the calling reader's outstanding notice up to an applied cursor.

  Use the cursor returned by an applied batch or a rebuilt history page.
  The Server sends a fresh notice if events remain beyond that cursor.
  If the acknowledgement reply is lost, retry the same notice and cursor
  without applying the batch again. The reader's most recent acknowledgement
  can be repeated without rearming delivery twice.

  An obsolete or foreign notice returns `{:error, :stale_notice}`. A cursor
  from another emitter, ahead of the head or behind the last acknowledged
  cursor returns `{:error, {:cursor_expired, head}}`. The caller's wait is
  bounded by the relative `:timeout` (5,000 ms by default), including owner lookup.
  """
  @spec ack_events(GenServer.server(), reference(), Event.cursor(), keyword()) ::
          :ok
          | {:error,
             {:cursor_expired, Event.cursor()}
             | :stale_notice
             | :unavailable
             | :result_unconfirmed}
  def ack_events(server, notice, cursor, opts \\ []) do
    Options.check!(is_reference(notice), "Server.ack_events", :notice, "a notice reference")
    request = {:ack_events, notice, parse_event_cursor!(cursor)}
    timeout = CallTimeout.from_opts!(opts, "Server.ack_events")
    ServerCall.call(server, request, timeout, :result_unconfirmed)
  end

  defp parse_event_cursor!(cursor) do
    case Event.parse_cursor(cursor) do
      :error -> raise ArgumentError, "invalid event cursor"
      parsed -> parsed
    end
  end

  @doc """
  Query the persisted continuation independently of PubSub delivery.
  For a `:ready` or `:approved` run, `:continuation` is the exact revision's
  resume reference. In other states it is `nil`. The claim's `:lease_until`
  is a UTC timestamp in milliseconds, or `nil` without a claim.
  Pass `diagnostics: true` to include the stored body as in
  `ExAgent.Continuation.get/3`. The `:timeout` option bounds the read.
  Returns `{:error, :unavailable}` if the Server does not reply.
  """
  @spec continuation(GenServer.server(), keyword()) ::
          {:ok, ExAgent.Continuation.run_details()} | {:error, term()}
  def continuation(server, opts \\ []) do
    opts = Options.validate!(opts, "Server.continuation", [:diagnostics, :timeout])
    {diagnostics, control} = Keyword.split(opts, [:diagnostics])

    Options.check!(
      diagnostics[:diagnostics] in [nil, true, false],
      "Server.continuation",
      :diagnostics,
      "a boolean"
    )

    read(server, {:continuation, diagnostics}, control)
  end

  @doc """
  Read the review inbox of the Server's continuation: the
  `%ExAgent.Continuation.ApprovalRequest{}` and `%ExAgent.Continuation.DeferredCall{}`
  items of `ExAgent.Continuation.pending/2`, read from one revision.
  Returns `{:error, :unavailable}` if the Server does not reply.
  """
  @spec pending(GenServer.server(), keyword()) :: {:ok, list()} | {:error, term()}
  def pending(server, opts \\ []), do: read(server, :pending, opts)

  @doc candidate_options: [:catalog]
  @doc """
  Persist a host-authorized decision without resuming the run.

  `target` is an item from `pending/1` with the decisions and options of
  `ExAgent.Continuation.decide/4`, or `:run` for `:cancel` and `:expire` with
  the binding options of its logical-ID form. The Server's configured
  `:catalog` takes precedence when validating a fresh approval and supplies
  the tool for an edit.
  Invalid options raise
  `ArgumentError` in the caller. An item of another agent or namespace returns
  `{:error, :stale_request}` before any IO. Returns the
  `t:ExAgent.Continuation.admin_reply/0` and, unless replayed, broadcasts
  `:approval_decided`. A call that exits without a reply returns
  `{:error, :result_unconfirmed}`: repeat the same item and decision to resolve
  the outcome.
  """
  def decide(server, target, decision, opts) do
    # The owner's catalogue can supply the tool for an edited approval.
    ExAgent.Continuation.decide_options!(target, decision, opts, false)

    case ServerCall.call(
           server,
           {:activity, {:decide, target, decision, opts}},
           :infinity,
           :result_unconfirmed
         ) do
      {:invalid, error} -> raise error
      reply -> reply
    end
  end

  @doc """
  Record the result of a `%ExAgent.Continuation.DeferredCall{}` from `pending/1`
  without resuming the run, as `ExAgent.Continuation.supply_result/4` does.
  Invalid options raise `ArgumentError` in the caller; an item of another agent
  or namespace returns `{:error, :stale_request}` before any IO. Unless
  replayed, broadcasts `:deferred_result_supplied`. If that write settles an
  uncertain cancellation, it then broadcasts `:server_request_cancelled`
  with `status: :cancelled` and the reconciliation revision. A call that
  exits without a reply returns `{:error, :result_unconfirmed}`.
  """
  def supply_result(server, call, supplied, opts) do
    ExAgent.Continuation.supply_options!(opts)

    ServerCall.call(
      server,
      {:activity, {:supply_result, call, supplied, opts}},
      :infinity,
      :result_unconfirmed
    )
  end

  @doc validated_options: {@resume_options, []}, candidate_options: @request_candidate_options
  @doc """
  Resume the exact ready revision identified by `reference` in a new owned worker.

  Pass the `:continuation` from `decide/4` or `supply_result/4`. For an
  explicit recovery, use the reference from the revision verified by the host
  with `continuation/2`. Delayed callers must keep the original reference.
  An invalid reference or a different record, run or revision returns
  `{:error, :continuation_conflict}`. A matching record that cannot resume
  returns `{:error, {:continuation_not_ready, status}}`. A matching reference
  can return `{:error, :busy}` while a worker is active. If the owner loses its
  write fence before the claim commits, the call can return `:superseded`.

  Options are `:deps`, `:model_settings`, `:stream_text`, `:tool_call_deltas`,
  `:child_events`, `:estimate_cost`, `:deadline`, `:max_concurrent_requests`,
  `:max_concurrent_tools`, `:permissions`, `:observability`, `:trace_context`,
  `:usage_limits` and `:timeout` (`:infinity` by default). The run keeps its
  persisted history and request ID. The limits from the agent, saved run
  and this call all apply. The per-call `:usage_limits` option is candidate.

  If the call exits without a reply, returns `{:error, :result_unconfirmed}`.
  Check the outcome of the referenced revision before retrying it.
  """
  @spec resume(GenServer.server(), ExAgent.Continuation.continuation_reference(), keyword()) ::
          {:ok, ExAgent.Result.t()} | {:error, term()}
  def resume(server, reference, opts \\ []) do
    opts = request_options!(opts, @resume_options)
    timeout = ExAgent.CallTimeout.validate!(Keyword.get(opts, :timeout, :infinity))

    if Record.runtime_reference?(reference) do
      call!(server, {:activity, {:resume, reference, opts}}, timeout, :result_unconfirmed)
    else
      {:error, :continuation_conflict}
    end
  end

  defp request_options!(opts, allowed) do
    unless Keyword.keyword?(opts), do: raise(ArgumentError, "run options must be a keyword list")

    case Keyword.validate(opts, allowed) do
      {:ok, _} ->
        :ok

      {:error, invalid} ->
        raise ArgumentError, "unknown or duplicate Server request options: #{inspect(invalid)}"
    end

    # Values follow the run boundary. :timeout and :request_id belong to the
    # call, and a nil :message_history keeps the accumulated conversation.
    if Keyword.has_key?(opts, :idempotency_key),
      do: Admission.validate_key!(opts[:idempotency_key])

    run = Keyword.drop(opts, [:timeout, :request_id, :idempotency_key, :queue])

    if Keyword.get(run, :message_history, []) == nil,
      do: ExAgent.run_options!(Keyword.delete(run, :message_history)),
      else: ExAgent.run_options!(run)

    Observability.options(opts)
  end

  # A continuation Server persists :ask decisions for decide/4, so a callback
  # is a configuration error of the call, raised in the caller like the others.
  defp approve_admission(state, opts) do
    cond do
      conversation_draining?(state) ->
        {:error, :unavailable}

      not is_nil(state.continuation_config) and not is_nil(opts[:approve]) ->
        {:error, :approve_with_continuation}

      true ->
        Retention.Subject.open?(state.store, state.agent_id)
    end
  end

  defp conversation_draining?(state),
    do:
      state.conversation_drain != [] or
        ExAgent.Conversations.Activation.draining?(state.conversation_gate)

  defp call!(server, request, timeout, unconfirmed) do
    case ServerCall.call(server, request, timeout, unconfirmed) do
      {:error, :approve_with_continuation} ->
        Options.invalid!(
          "run",
          :approve,
          "no callback on a Server with :continuation, which persists :ask decisions for decide/4"
        )

      reply ->
        reply
    end
  end

  defp read(server, request, opts),
    do: ServerCall.read(server, request, control_timeout!(opts, CallTimeout.default()))

  defp control_timeout!(opts, default),
    do: CallTimeout.from_opts!(opts, "Server control", default)

  @doc """
  Clear the conversation history and usage.
  `:timeout` (5000 ms) bounds the caller's wait, including Store IO.
  A call that exits without a reply returns `{:error, :result_unconfirmed}`.
  Check the history and revision before repeating the reset.
  """
  def reset(server, opts \\ []) do
    request = {:observed, :reset, Observability.capture_context()}
    ServerCall.call(server, request, control_timeout!(opts, 5_000), :result_unconfirmed)
  end

  @doc """
  Retry an unconfirmed save only, without repeating execution, in both
  persistence modes. Returns `:ok` once nothing is pending,
  `{:error, %ExAgent.CheckpointError{}}` if the save fails again and
  `{:error, :busy}` while a run is active. `:timeout` defaults to `:infinity`.
  A call that exits without a reply returns `{:error, :result_unconfirmed}`.
  """
  def checkpoint(server, opts \\ []) do
    request = {:observed, :checkpoint, Observability.capture_context()}

    ServerCall.call(
      server,
      request,
      control_timeout!(opts, :infinity),
      :result_unconfirmed
    )
  end

  # Values are validated in the caller, so configuration errors raise before a
  # process exists; init only performs Store IO and restore validation.
  defp prepare!(opts) do
    agent = opts[:agent]
    unless match?(%ExAgent{}, agent), do: invalid!(:agent, "must be an %ExAgent{} struct")
    namespace = opts[:namespace]
    id = generated_id(opts[:agent_id], "agent_")

    case ExAgent.RuntimeIdentity.validate(namespace, id) do
      :ok -> :ok
      {:error, :invalid_namespace} -> invalid!(:namespace, "must be nil or a UTF-8 string")
      {:error, _} -> invalid!(:agent_id, "must be a UTF-8 string without the reserved prefix")
    end

    store = scoped_store!(opts[:store], namespace)
    idle_timeout = ExAgent.CallTimeout.validate!(Keyword.get(opts, :idle_timeout, :infinity))

    if idle_timeout != :infinity and is_nil(store),
      do: invalid!(:idle_timeout, "requires a Store")

    missing = Keyword.get(opts, :missing, :create)
    unless missing in [:create, :error], do: invalid!(:missing, "must be :create or :error")
    metadata = Keyword.get(opts, :metadata, %{})
    unless is_map(metadata), do: invalid!(:metadata, "must be a map")

    snapshot_metadata =
      case ExAgent.SnapshotData.prepare_metadata(store, metadata) do
        {:ok, prepared} -> prepared
        {:error, _} -> invalid!(:metadata, "must encode as a JSON object with a Store")
      end

    max_pending = Keyword.get(opts, :max_pending, 8)

    unless is_integer(max_pending) and max_pending >= 0,
      do: invalid!(:max_pending, "must be a non-negative integer")

    limits =
      Map.new(@payload_limits, fn key ->
        value = Keyword.get(opts, key, Map.fetch!(%State{}, key))

        unless is_integer(value) and value in 1..67_108_864,
          do: invalid!(key, "must be an integer in 1..67108864")

        {key, value}
      end)

    observability = Keyword.get(opts, :observability, agent.observability)
    event_buffer = Buffer.options!(Keyword.get(opts, :event_buffer, []), "Server")
    catalog = opts[:catalog]
    continuation = continuation!(opts[:continuation], store, id)

    unless observability in [nil, false] or is_struct(observability, Observability),
      do: invalid!(:observability, "must be nil, false or an observability configuration")

    unless is_nil(catalog) or (is_struct(catalog, Catalog) and not is_nil(continuation)),
      do: invalid!(:catalog, "requires a catalogue and :continuation")

    %{
      agent: agent,
      agent_id: id,
      namespace: namespace,
      store: store,
      idle_timeout: idle_timeout,
      missing: missing,
      pubsub: pubsub!(opts[:pubsub]),
      metadata: metadata,
      snapshot_metadata: snapshot_metadata,
      max_pending: max_pending,
      max_admission_receipts:
        Admission.limit!(Keyword.get(opts, :max_admission_receipts, Admission.default_limit())),
      limits: limits,
      observability: observability,
      event_buffer: event_buffer,
      continuation: continuation,
      catalog: catalog
    }
  end

  defp generated_id(value, prefix) when value in [nil, false], do: generate_id(prefix)
  defp generated_id(value, _), do: value

  defp scoped_store!(store, namespace) do
    Store.scoped(store, namespace)
  rescue
    FunctionClauseError -> invalid!(:store, "must be nil, :ets, a module or {module, config}")
  end

  defp pubsub!(pubsub) do
    PubSub.normalize(pubsub)
  rescue
    FunctionClauseError ->
      invalid!(:pubsub, "must be nil, :none, :local, a module or {module, config}")
  end

  defp continuation!(nil, _, _), do: nil

  defp continuation!(config, store, id) when is_map(config) and not is_struct(config) do
    reserved = [:store, :id | ExAgent.Continuation.Writer.runtime_keys()]

    if Enum.any?(reserved, &Map.has_key?(config, &1)),
      do: invalid!(:continuation, "must not set :store, :id or Server-owned run keys")

    case ExAgent.Continuation.Writer.config(config |> Map.put(:store, store) |> Map.put(:id, id)) do
      {:ok, config} -> config
      {:error, reason} -> invalid!(:continuation, continuation_expectation(config, reason))
    end
  end

  defp continuation!(_, _, _), do: invalid!(:continuation, "must be nil or a map")

  defp continuation_expectation(%{model_codec: codec}, :invalid_continuation_configuration)
       when is_non_struct_map(codec) and not is_map_key(codec, :dump),
       do: ":model_codec is missing :dump"

  defp continuation_expectation(%{model_codec: codec}, :invalid_continuation_configuration)
       when is_non_struct_map(codec) and not is_map_key(codec, :load),
       do: ":model_codec is missing :load"

  defp continuation_expectation(_, reason), do: "is invalid (#{inspect(reason)})"

  defp invalid!(key, expectation),
    do: raise(ArgumentError, "invalid Server option #{inspect(key)}: #{expectation}")

  @impl true
  def init(prepared) do
    %{store: store, agent_id: id, agent: agent, limits: limits} = prepared
    # Retention can enumerate this owner before its first durable read. An
    # initializer registered after the fence refuses to load the subject.
    :ok = ExAgent.Runtime.Index.track_owner(:agent, prepared.namespace, id)

    with :ok <- Retention.Subject.open?(store, id),
         {:ok, restored} <-
           load_runtime_state(
             store,
             id,
             prepared.continuation,
             agent,
             prepared.catalog
           ),
         false <- prepared.missing == :error and Map.get(restored, :absent, false),
         :ok <- size_limit(restored.history, limits.max_history_bytes, :history_too_large),
         :ok <- ExAgent.Retention.check(restored.usage, ExAgent.Retention.usage_bytes(), :usage) do
      :ok = ExAgent.Runtime.Index.register(:server, prepared.namespace, id)

      guards = ExAgent.Run.Capabilities.guardrails!(agent.capabilities)

      definition_output_guarded? =
        AcceptedRows.guarded_definition?(agent) or
          Enum.any?(guards, &(&1.stage in [:stream, :output])) or
          (not is_nil(prepared.continuation) and
             ExAgent.Continuation.GuardrailEvidence.guarded?(guards))

      history = Retention.detach_slices(restored.history)

      {:ok,
       %State{
         agent: agent,
         model: Map.get(restored, :model, agent.model),
         agent_id: id,
         namespace: prepared.namespace,
         history: history,
         history_index:
           HistoryPage.new(history, restored_rows(restored, limits.max_history_bytes)),
         guarded_history?: guards != [] or agent.handoffs != [],
         definition_output_guarded?: definition_output_guarded?,
         output_guarded?: definition_output_guarded? or HistoryPage.restored_guarded?(restored),
         usage: restored.usage,
         revision: restored.revision,
         snapshot_fence: Map.get(restored, :snapshot_fence, :absent),
         status: Map.get(restored, :status, :idle),
         continuation_config: prepared.continuation,
         catalog: prepared.catalog,
         conversation_gate: prepared.conversation_gate,
         continuation_reference: Map.get(restored, :continuation),
         continuation_request_id: Map.get(restored, :continuation_request_id),
         topic: Event.agent_topic(id, prepared.namespace),
         pubsub: prepared.pubsub,
         store: store,
         idle_timeout: prepared.idle_timeout,
         observability: prepared.observability,
         max_pending: prepared.max_pending,
         max_admission_receipts: prepared.max_admission_receipts,
         max_input_bytes: limits.max_input_bytes,
         max_pending_bytes: limits.max_pending_bytes,
         max_history_bytes: limits.max_history_bytes,
         metadata: prepared.metadata,
         snapshot_metadata: Fork.lineage(prepared.snapshot_metadata, restored[:metadata]),
         event_buffer: prepared.event_buffer,
         emitter_id: generate_id("emitter_")
       }
       |> activity()}
    else
      true -> {:stop, :not_found}
      {:error, reason} -> {:stop, {:restore_failed, reason}}
    end
  end

  @impl true
  def handle_call({:observed, command, context}, from, state) do
    Observability.with_context(context, fn -> handle_call(command, from, activity(state)) end)
  end

  def handle_call({:activity, command}, from, state),
    do: handle_call(command, from, activity(state))

  def handle_call(:conversation_drain, from, state) do
    if conversation_draining?(state) do
      start_drain(state, from)
    else
      {:reply, {:error, :unsupported_request}, state}
    end
  end

  def handle_call({:retention_drain, kind, store, id, fence}, from, state) do
    if kind == :agent and state.namespace == store.namespace and state.agent_id == id and
         Retention.Subject.same_store?(state.store, store) do
      if Retention.Subject.current_fence?(store, kind, id, fence),
        do: start_drain(state, from),
        else: {:reply, {:error, :missing_fence}, state}
    else
      {:reply, :different_owner, state}
    end
  end

  def handle_call({:attach, pid}, from, state) when is_pid(pid),
    do: handle_call({:attach, pid, :none}, from, state)

  def handle_call({:attach, _pid, :demand}, _from, %{event_buffer: nil} = state),
    do: {:reply, {:error, :event_buffer_disabled}, state}

  def handle_call({:attach, pid, delivery}, _from, state)
      when is_pid(pid) and delivery in [:none, :demand] do
    cond do
      Map.has_key?(state.attachments, pid) ->
        {:reply, :ok, attach_reader(state, pid, delivery)}

      map_size(state.attachments) >= 1024 ->
        {:reply, {:error, :too_many_attachments}, state}

      true ->
        attachments = Map.put(state.attachments, pid, Process.monitor(pid))
        state = activity(%{state | attachments: attachments})
        {:reply, :ok, attach_reader(state, pid, delivery)}
    end
  end

  def handle_call({:detach, pid}, _from, state) do
    case Map.pop(state.attachments, pid) do
      {nil, _} ->
        {:reply, :ok, state}

      {ref, attachments} ->
        Process.demonitor(ref, [:flush])
        {:reply, :ok, drop_attachment(state, pid, attachments)}
    end
  end

  def handle_call({:runtime_info, limit, cursor}, _from, state) do
    reply =
      with {:ok, events} <- Buffer.page(state, cursor, limit) do
        current =
          if cur = state.current do
            %{
              request_id: cur.request_id,
              run_id: cur.run_id,
              kind: cur.kind,
              started_at: cur.started_at,
              step: Map.get(cur.progress, :run_step)
            }
          end

        role =
          case List.last(state.history) do
            %ExAgent.Message.Request{} -> :request
            %ExAgent.Message.Response{} -> :response
            _ -> nil
          end

        {:ok,
         %{
           version: 1,
           kind: :server,
           status: state.status,
           agent_id: state.agent_id,
           namespace: state.namespace,
           emitter_id: state.emitter_id,
           persistence: ExAgent.Runtime.hide_causes(persistence(state)),
           continuation: state.continuation_reference,
           current: current,
           usage: Usage.for_export(state.usage),
           pending: %{count: :queue.len(state.pending), bytes: state.pending_bytes},
           history: %{
             count: length(state.history),
             bytes: Retention.bytes(state.history),
             last_role: role
           },
           events: events,
           process: ExAgent.Runtime.process_stats(),
           idle_ms: idle_ms(state),
           attachments: map_size(state.attachments)
         }}
      end

    {:reply, reply, state}
  end

  def handle_call({:history_page, opts}, _from, state),
    do: {:reply, HistoryPage.read(state, opts), state}

  def handle_call(:history, _from, state), do: {:reply, {:ok, state.history}, state}
  def handle_call(:usage, _from, state), do: {:reply, {:ok, state.usage}, state}

  def handle_call(:regeneration_target, _from, state) do
    if state.status == :idle and is_nil(state.checkpoint_error) and
         is_nil(state.continuation_checkpoint) do
      {:reply, Fork.target(state.history), state}
    else
      {:reply, {:error, :turn_not_closed}, state}
    end
  end

  def handle_call({:fork_history, new_id, cut}, _from, state) do
    result =
      cond do
        conversation_draining?(state) ->
          {:error, :unavailable}

        state.checkpoint_error || state.continuation_checkpoint ->
          {:error, :checkpoint_pending}

        cut == {:before, :last_user} and state.current ->
          {:error, :busy}

        true ->
          with {:ok, {receipt, prompt, generation}} <-
                 Fork.create(state.store, state.agent_id, new_id, cut),
               do: {:ok, {receipt, prompt, state.store, generation}}
      end

    {:reply, result, state}
  end

  def handle_call({:fork_store, store, key}, _from, state) do
    if key == {state.namespace, state.agent_id} and
         Retention.Subject.same_store?(state.store, store),
       do: {:reply, :ok, state},
       else: {:reply, {:error, :destination_store_mismatch}, state}
  end

  def handle_call(:turns, _from, state) do
    queued =
      for {{_, opts}, _, run_id} <- :queue.to_list(state.pending) do
        status =
          if MapSet.member?(state.pending_cancellations, run_id),
            do: :cancellation_unconfirmed,
            else: :queued

        turn(run_id, opts[:request_id], opts[:idempotency_key], status)
      end

    {:reply, {:ok, live_turn(state) ++ queued}, state}
  end

  def handle_call({:receipt, key}, _from, state) do
    case Admission.lookup(state, key) do
      {{:ok, {:existing, row}}, state} ->
        {:reply, {:ok, Admission.receipt(state, row)}, state}

      {{:error, :not_found}, %{continuation_config: nil} = state} ->
        {:reply, {:error, :receipt_not_durable}, state}

      {error, state} ->
        {:reply, error, state}
    end
  end

  # Check for a retry before busy, checkpoint and queue gates. A positive
  # result never authorizes dispatch. Fresh claims below recheck atomically.
  def handle_call({:keyed, kind, prompt, opts}, from, state)
      when kind in [:send_message, :send_if_idle, :steer] do
    with :ok <- valid_request_id(opts[:request_id]),
         :ok <- size_limit({prompt, opts}, state.max_input_bytes, :input_too_large) do
      digest = Admission.fingerprint(kind, prompt, opts)

      case Admission.lookup(state, opts[:idempotency_key]) do
        {{:ok, {:existing, %{"fingerprint" => ^digest} = row}}, state} ->
          {:reply, {:ok, Admission.receipt(state, row)}, state}

        {{:ok, {:existing, _}}, state} ->
          {:reply, {:error, :idempotency_conflict}, state}

        {{:error, :not_found}, state} ->
          opts =
            opts
            |> Keyword.put(:request_id, request_id(opts))
            |> Keyword.put(:admission_intent, {digest, generate_id("run_")})

          handle_call({kind, prompt, opts}, from, state)

        {{:error, :unavailable}, state} ->
          {:reply, {:error, {:delivery_unconfirmed, request_id(opts)}}, state}

        {error, state} ->
          {:reply, error, state}
      end
    else
      error -> {:reply, error, state}
    end
  end

  def handle_call(
        {:continuation_writer, run_id, token, writer},
        _from,
        %{current: %{run_id: run_id, owner_token: token} = current} = state
      )
      when is_pid(writer) do
    if is_nil(current.writer) or current.writer == writer,
      do: {:reply, :ok, %{state | current: %{current | writer: writer}}},
      else: {:reply, :stale, state}
  end

  def handle_call({:continuation_writer, _, _, _}, _from, state), do: {:reply, :stale, state}

  def handle_call(:health, _from, state) do
    {:reply,
     {:ok,
      %{
        status: state.status,
        pending: :queue.len(state.pending),
        pending_bytes: state.pending_bytes,
        persistence: persistence(state),
        agent_id: state.agent_id,
        emitter_id: state.emitter_id,
        namespace: state.namespace,
        continuation: state.continuation_reference
      }}, state}
  end

  def handle_call({:events_since, cursor, limit, max_bytes, notice}, {pid, _}, state) do
    if is_nil(notice) or match?({^notice, _}, state.event_readers[pid]) do
      {:reply, Buffer.page(state, cursor, limit || state.event_count, max_bytes), state}
    else
      {:reply, {:error, :stale_notice}, state}
    end
  end

  def handle_call({:ack_events, notice, cursor}, {pid, _}, state),
    do: acknowledge_events(state, pid, notice, cursor)

  def handle_call(:checkpoint, _from, %{current: current} = state) when not is_nil(current),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:continuation, _}, _from, %{continuation_config: nil} = state),
    do: {:reply, {:error, :continuation_not_configured}, state}

  def handle_call({:continuation, opts}, _from, state),
    do: {:reply, ExAgent.Continuation.get(state.store, state.agent_id, opts), state}

  def handle_call(:pending, _from, %{continuation_config: nil} = state),
    do: {:reply, {:error, :continuation_not_configured}, state}

  def handle_call(:pending, _from, state),
    do: {:reply, ExAgent.Continuation.pending(state.store, state.agent_id), state}

  def handle_call({operation, _, _, _}, _from, %{continuation_config: nil} = state)
      when operation in [:decide, :supply_result],
      do: {:reply, {:error, :continuation_not_configured}, state}

  def handle_call({operation, _, _, _}, _from, %{continuation_checkpoint: token} = state)
      when operation in [:decide, :supply_result] and not is_nil(token),
      do: {:reply, {:error, :checkpoint_pending}, state}

  def handle_call({:decide, target, decision, opts}, _from, state) do
    internal = Keyword.put(opts, :diagnostics, true)

    result =
      with :ok <- own_item(state, target) do
        case target do
          :run ->
            ExAgent.Continuation.decide(state.store, state.agent_id, decision, internal)

          request ->
            internal =
              if state.catalog do
                internal
                |> Keyword.delete(:tool)
                |> Keyword.put(:catalog, state.catalog)
              else
                internal
              end

            decide_approval(state.store, request, decision, internal)
        end
      end

    administered(state, result, opts, fn record ->
      {:approval_decided, decided_payload(record, target, decision)}
    end)
  end

  def handle_call({:supply_result, call, supplied, opts}, _from, state) do
    internal = Keyword.put(opts, :diagnostics, true)

    result =
      with :ok <- own_item(state, call),
           do: ExAgent.Continuation.supply_result(state.store, call, supplied, internal)

    administered(state, result, opts, fn record ->
      execution = record["execution"]
      intent = execution["effects"][call.deferral_id]["intent"]
      {_, call_ref} = ToolEvidence.effect_call_identity(execution, call.deferral_id, intent)

      {:deferred_result_supplied,
       %{
         deferral_id: call.deferral_id,
         call_ref: call_ref,
         tool: intent["payload"]["tool_name"],
         status: elem(supplied, 0)
       }}
    end)
  end

  def handle_call({:resume, _, _}, _from, %{continuation_config: nil} = state),
    do: {:reply, {:error, :continuation_not_configured}, state}

  def handle_call({:resume, %{id: id}, _}, _from, %{agent_id: own_id} = state) when id != own_id,
    do: {:reply, {:error, :continuation_conflict}, state}

  def handle_call({:resume, _, _}, _from, %{continuation_checkpoint: token} = state)
      when not is_nil(token),
      do: {:reply, {:error, :checkpoint_pending}, state}

  def handle_call({:resume, reference, opts}, from, state) do
    case prepare_resume(state, reference, opts) do
      {:ok, state, opts, run} ->
        # The journal and its validation buffers are no longer needed once
        # admission has produced the run options.
        :erlang.garbage_collect()
        {:noreply, start_run(state, nil, opts, {:call, from}, run)}

      {:error, :superseded} ->
        stop_superseded(state)

      {:error, _} = error ->
        {:reply, error, state}

      {:reply, _, _} = reply ->
        reply
    end
  end

  def handle_call(
        :checkpoint,
        _from,
        %{continuation_config: config, checkpoint_error: nil} = state
      )
      when not is_nil(config) do
    case state.continuation_checkpoint do
      nil ->
        {:reply, :ok, state}

      token ->
        case ExAgent.Continuation.retry_checkpoint(state.store, token) do
          {:ok, %{record: record, receipt: receipt}} ->
            state = publish_cancellation(state, record, cancellation_receipt(token, receipt))

            state =
              state_from_record(
                %{
                  state
                  | continuation_checkpoint: nil,
                    continuation_checkpoint_error: nil,
                    continuation_abort: nil
                },
                record
              )

            {:reply, :ok, state |> watch_continuation() |> drain()}

          {:error, reason} ->
            error = checkpoint_error(token, reason)
            {:reply, {:error, error}, %{state | continuation_checkpoint_error: error}}
        end
    end
  end

  def handle_call(:checkpoint, _from, state) do
    rows =
      case state.checkpoint_snapshot do
        %Snapshot{accepted_rows: saved} ->
          saved || []

        nil ->
          HistoryPage.candidate(state, state.checkpoint_error && state.checkpoint_error.result)
      end

    {result, state} = RuntimeCheckpoint.retry(state, &snapshot(&1, rows))

    state =
      if result == :ok, do: HistoryPage.publish(state, rows, length(state.history)), else: state

    snapshot_reply(result, drain(state))
  end

  def handle_call({:abort_run, id}, from, %{current: %{run_id: id}} = state) when is_binary(id),
    do: handle_call(:abort, from, state)

  def handle_call({:abort_run, id}, _from, state) when is_binary(id) do
    case cancel_queued(state, id) do
      {:ok, state} -> {:reply, :ok, drain(state)}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
      :not_found -> abort_stored(state, id)
    end
  end

  def handle_call({:abort_run, _}, _from, state),
    do: {:reply, {:error, :run_not_active}, state}

  def handle_call({:open_steering, handle}, {pid, _}, %{current: %{pid: pid} = cur} = state),
    do: {:reply, :ok, %{state | current: Map.put(cur, :steering, handle)}}

  def handle_call({:steering_handle, _, _}, _, %{continuation_config: config} = state)
      when not is_nil(config),
      do: {:reply, ExAgent.Continuation.Capabilities.reject(:steering), state}

  def handle_call(
        {:steering_handle, id, bytes},
        _,
        %{current: %{run_id: id, steering: handle}} = state
      ) do
    reply =
      cond do
        conversation_draining?(state) -> {:error, :unavailable}
        bytes <= state.max_input_bytes -> {:ok, handle}
        true -> {:error, {:input_too_large, %{bytes: bytes, limit: state.max_input_bytes}}}
      end

    {:reply, reply, state}
  end

  def handle_call({:steering_handle, _, _}, _, state),
    do: {:reply, {:error, :run_not_active}, state}

  def handle_call(:abort, _from, %{continuation_checkpoint: token} = state)
      when not is_nil(token), do: {:reply, {:error, :checkpoint_pending}, state}

  def handle_call(
        :abort,
        _from,
        %{current: nil, status: status, continuation_reference: %{run_id: id}} = state
      )
      when status in [:paused, :blocked],
      do: abort_stored(state, id)

  def handle_call(:abort, _from, %{continuation_config: config} = state)
      when not is_nil(config) do
    if state.current && state.current.progress[:continuation_checkpoint] do
      {:reply, {:error, :checkpoint_pending}, state}
    else
      abort_continuation(state)
    end
  end

  def handle_call(:abort_conversation, from, state) do
    case handle_call(:abort, from, state) do
      {:reply, result, state} when result in [:ok, {:error, :run_not_active}] ->
        reply =
          with {:ok, _} <- FollowUps.access(state.store, {:cancel_all, state.agent_id}), do: :ok

        {:reply, reply, state}

      result ->
        result
    end
  end

  def handle_call(:abort, _from, %{current: nil} = state), do: {:reply, :ok, state}

  def handle_call(:abort, _from, state) do
    cur = state.current
    _ = Task.Supervisor.terminate_child(ExAgent.TaskSupervisor, cur.pid)
    {:error, error} = result = failure(cur, :cancelled, :cancelled)
    state = finish(state, result, {:cancelled, cancellation_error(error)}, :last_progress)

    cond do
      state.status == :superseded ->
        {:stop, {:shutdown, :superseded}, {:error, state.checkpoint_error}, state}

      superseded?(state) ->
        {:stop, {:shutdown, :superseded}, :ok, state}

      true ->
        {:reply, :ok, state}
    end
  end

  # Read/control remain available while the last complete revision is unconfirmed.
  def handle_call(_mutation, _from, %{continuation_checkpoint: token} = state)
      when not is_nil(token),
      do: {:reply, {:error, :checkpoint_pending}, state}

  def handle_call(_mutation, _from, %{checkpoint_error: error} = state) when not is_nil(error),
    do: {:reply, {:error, :checkpoint_pending}, state}

  def handle_call({:follow_up_notice, store, notice, opts}, _from, state) do
    with %{store: scoped} <-
           state.continuation_config || {:error, :follow_up_requires_conversation},
         true <-
           (store.namespace == state.namespace and Retention.Subject.same_store?(scoped, store)) or
             {:error, :wrong_follow_up_store},
         true <- state.status == :idle or {:error, :busy},
         true <- JobNotice.valid?(notice) or {:error, :invalid_prompt},
         :ok <- approve_admission(state, opts),
         :ok <- admission(state, notice, opts),
         {:ok, row} <- FollowUps.access(store, {:find, notice.job_id}),
         true <-
           (row.conversation == state.agent_id and row.topic == notice.follow_up) or
             {:error, :wrong_follow_up_store} do
      run = {:admitted, FollowUps.run_id(notice.job_id)}
      {:reply, :ok, start_run(state, notice, opts, :event, run)}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({kind, _, _}, _from, %{status: :running} = state)
      when kind in [:chat, :send_if_idle],
      do: {:reply, {:error, :busy}, state}

  def handle_call({kind, _, _} = request, from, %{status: status} = state)
      when (kind in [:chat, :send_if_idle] and status in [:paused, :blocked, :reset_required]) or
             (kind in [:send_message, :steer] and status == :blocked) do
    case fenced_record(state) do
      {:error, :superseded} -> stop_superseded(state)
      {:ok, _, %{status: status} = adopted} -> continuation_wait(request, from, status, adopted)
      _ -> {:reply, {:error, :continuation_pending}, state}
    end
  end

  def handle_call({:set_model, _}, _from, %{status: status} = state)
      when status in [:paused, :blocked, :reset_required],
      do: {:reply, {:error, :continuation_pending}, state}

  def handle_call(:reset, _from, %{status: status} = state) when status in [:paused, :blocked],
    do: {:reply, {:error, :continuation_pending}, state}

  def handle_call({:chat, prompt, opts}, from, state) do
    case request_admission(state, {prompt, opts}, opts[:request_id]) do
      :ok ->
        {:noreply, start_run(state, prompt, opts, {:call, from})}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({kind, prompt, opts}, _from, %{status: :idle} = state)
      when kind in [:send_message, :send_if_idle, :steer] do
    case request_admission(state, {prompt, opts}, opts[:request_id]) do
      :ok ->
        reserve_turn(state, opts, fn state, receipt ->
          state = start_run(state, prompt, opts, :event, {:admitted, receipt.run_id})
          {:reply, {:ok, receipt}, state}
        end)

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({kind, prompt, opts}, from, state) when kind in [:send_message, :steer] do
    id = request_id(opts)
    queued_opts = Keyword.put(opts, :request_id, id)
    entry = {prompt, queued_opts}
    bytes = :erlang.external_size(entry)

    with :ok <- request_admission(state, entry, opts[:request_id]) do
      cond do
        :queue.len(state.pending) >= state.max_pending or
            state.pending_bytes + bytes > state.max_pending_bytes ->
          {:reply, {:error, :queue_full}, state}

        # Without an idle timer to recheck the fence, a waiting Server reads it
        # before admitting a turn that could otherwise never start.
        state.idle_timeout == :infinity and continuation_wait?(state) ->
          case fenced_record(state) do
            {:error, :superseded} ->
              stop_superseded(state)

            {:ok, _, %{status: status} = adopted} when status != state.status ->
              handle_call({kind, prompt, opts}, from, adopted)

            {:ok, _, adopted} ->
              queue_request(adopted, kind, prompt, queued_opts, bytes)

            _ ->
              queue_request(state, kind, prompt, queued_opts, bytes)
          end

        true ->
          queue_request(state, kind, prompt, queued_opts, bytes)
      end
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call({:set_model, _}, _from, %{status: :running} = state),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:set_model, spec}, _from, state) do
    case resolve_model(spec) do
      {:ok, model} -> {:reply, :ok, %{state | model: model, agent: %{state.agent | model: model}}}
      {:error, _} = error -> {:reply, error, state}
    end
  end

  def handle_call(:reset, _from, %{status: :running} = state),
    do: {:reply, {:error, :busy}, state}

  def handle_call(:reset, _from, %{continuation_config: config} = state)
      when not is_nil(config) do
    case fenced_record(state) do
      {:error, :superseded} ->
        stop_superseded(state)

      {:error, :not_found} ->
        {:reply, :ok, clear_history(state)}

      {:seed, _} ->
        reset_snapshot(state)

      {:ok, %{"execution" => %{"state" => terminal}} = record, state}
      when terminal in ~w(completed failed denied expired cancelled) ->
        candidate = %{clear_history(state) | revision: record["snapshot"]["revision"] + 1}

        command = %{
          "record_id" => record["record_id"],
          "operation" => "reset_snapshot",
          "operation_id" => generate_id("reset_"),
          "actor_id" => "exagent-server",
          "payload" => %{
            "snapshot" => ExAgent.Continuation.Record.snapshot_data(snapshot(candidate))
          }
        }

        token =
          Checkpoint.token(config.store.namespace, state.agent_id, record["revision"], command)

        limit = Map.get(config, :max_checkpoint_bytes, ExAgent.Continuation.Record.max_bytes())

        case ExAgent.Retention.check(token, limit, :checkpoint) do
          :ok ->
            case ExAgent.Continuation.retry_checkpoint(state.store, token) do
              {:ok, %{record: saved}} ->
                {:reply, :ok,
                 drain(state_from_record(%{state | history_index: HistoryPage.new([])}, saved))}

              {:error, reason} ->
                error = checkpoint_error(token, reason)

                {:reply, {:error, error},
                 %{
                   state
                   | continuation_checkpoint: token,
                     continuation_checkpoint_error: error,
                     status: :blocked
                 }}
            end

          {:error, _} = error ->
            {:reply, error, state}
        end

      {:ok, record, state} ->
        {:reply, {:error, :continuation_pending}, state_from_record(state, record)}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call(:reset, _from, state), do: reset_snapshot(state)

  def handle_call(
        {:run_progress_ack, run_id, progress},
        _from,
        %{current: %{run_id: run_id} = cur} = state
      ),
      do: {:reply, :ok, %{state | current: %{cur | progress: progress}}}

  def handle_call({:run_event_ack, event}, _from, state) do
    {:noreply, state} = handle_info({:run_event, event}, state)
    {:reply, :ok, state}
  end

  def handle_call({:run_progress_ack, _, _}, _from, state), do: {:reply, :stale, state}

  # A function_clause crash would put the private state in the crash report's stacktrace.
  def handle_call(_request, _from, state), do: {:reply, {:error, :unsupported_request}, state}

  @impl true
  def handle_info(
        {:snapshot_fence, token, fence, projection},
        %{current: %{owner_token: token}} = state
      ),
      do:
        {:noreply,
         %{
           state
           | snapshot_fence: fence,
             current: Map.put(state.current, :projection, projection)
         }}

  def handle_info({ref, result}, %{current: %{ref: ref}} = state),
    do: finish_info(finish_run(state, result, :confirmed))

  def handle_info({:DOWN, ref, :process, _, reason}, %{current: %{ref: ref} = cur} = state),
    do: finish_info(finish_run(state, failure(cur, {:crashed, reason}, :failed), :last_progress))

  def handle_info({:stale_lease, token}, %{current: %{owner_token: token}} = state) do
    case external_cancellation(state) do
      {:ok, cancellation} ->
        {_result, state} = stop_cancelled_worker(state, {:ok, cancellation})
        finish_info(state)

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(
        {:timeout, ref, {:continuation_watch, delay}},
        %{continuation_watch: ref} = state
      ) do
    state = %{state | continuation_watch: nil}

    if watch_continuation?(state) do
      case external_cancellation(state) do
        {:ok, cancellation} ->
          finish_info(drain(reconcile_abort(state, {:ok, cancellation})))

        _ ->
          {:noreply, watch_continuation(state, min(delay * 2, 5_000))}
      end
    else
      {:noreply, state}
    end
  end

  def handle_info({:run_progress, run_id, progress}, %{current: %{run_id: run_id} = cur} = state)
      when is_map(progress) do
    # This is a run subtotal, not an increment. Only terminal integration adds it.
    {:noreply, %{state | current: %{cur | progress: progress}}}
  end

  def handle_info(
        {:run_event, %RunEvent{type: :child, data: %{event: inner}}},
        %{current: %{run_id: run_id} = cur} = state
      )
      when inner.root_run_id == run_id do
    {:noreply, publish_run_event(state, cur, inner)}
  end

  def handle_info(
        {:run_event, %RunEvent{run_id: run_id} = event},
        %{current: %{run_id: run_id} = cur} = state
      ) do
    {:noreply, publish_run_event(state, cur, event)}
  end

  # A cluster registry kept another owner after a partition healed. A run in
  # progress finishes, since its effects may have happened; queued turns are
  # cancelled, never started, and the Server stops so callers reach the owner
  # that was kept. The Store keeps arbitrating what each of them confirmed.
  def handle_info({:exagent_conversation_superseded, kept}, %{current: nil} = state)
      when is_pid(kept),
      do: {:stop, {:shutdown, :superseded}, cancel_superseded(state)}

  def handle_info({:exagent_conversation_superseded, kept}, state) when is_pid(kept),
    do: {:noreply, %{state | superseded_by: kept}}

  def handle_info({:DOWN, ref, :process, pid, _}, %{attachments: attachments} = state)
      when :erlang.map_get(pid, attachments) == ref do
    {:noreply, drop_attachment(state, pid, Map.delete(attachments, pid))}
  end

  def handle_info(:conversation_drained, %{current: nil, conversation_drain: waiters} = state)
      when waiters != [] do
    {state, cancellations} = cancel_queue(state, :stopped)
    result = with :ok <- cancellations, do: drain_persistence(state)
    state = stopped(state, :stopped)
    Enum.each(waiters, &GenServer.reply(&1, result))
    {:stop, {:shutdown, :drained}, state}
  end

  def handle_info({:timeout, ref, :idle}, %{idle_timer: ref} = state) do
    state = %{state | idle_timer: nil}
    remaining = state.idle_timeout - idle_ms(state)

    cond do
      conversation_draining?(state) ->
        {:noreply, state}

      # Queued turns wait for a decision; recheck that this Server still owns them.
      continuation_wait?(state) and not :queue.is_empty(state.pending) ->
        case fenced_record(state) do
          {:error, :superseded} ->
            {:stop, {:shutdown, :superseded}, cancel_superseded(state)}

          {:ok, _, adopted} ->
            {:noreply, rearm_idle(drain(adopted))}

          _ ->
            {:noreply, rearm_idle(state)}
        end

      state.status not in [:idle, :paused] or state.current != nil or
        not :queue.is_empty(state.pending) or map_size(state.attachments) > 0 or
        state.checkpoint_error != nil or state.continuation_checkpoint != nil ->
        {:noreply, state}

      remaining > 0 ->
        {:noreply, schedule_idle(state, remaining)}

      # A request already in the mailbox is activity: read it before deciding.
      match?({:message_queue_len, n} when n > 0, Process.info(self(), :message_queue_len)) ->
        {:noreply, schedule_idle(state, 0)}

      true ->
        {:stop, {:shutdown, :idle}, stopped(state, :idle)}
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  defp idle_ms(state), do: System.monotonic_time(:millisecond) - state.last_activity

  defp activity(state) do
    state = watch_continuation(%{state | last_activity: System.monotonic_time(:millisecond)})

    if state.idle_timer == nil and state.idle_timeout != :infinity,
      do: schedule_idle(state, state.idle_timeout),
      else: state
  end

  defp schedule_idle(state, delay),
    do: %{state | idle_timer: :erlang.start_timer(delay, self(), :idle)}

  defp rearm_idle(%{idle_timer: nil} = state), do: schedule_idle(state, state.idle_timeout)
  defp rearm_idle(state), do: state

  defp watch_continuation(state, delay \\ 250) do
    if state.continuation_watch == nil and watch_continuation?(state) do
      %{
        state
        | continuation_watch: :erlang.start_timer(delay, self(), {:continuation_watch, delay})
      }
    else
      state
    end
  end

  defp watch_continuation?(state) do
    state.status == :blocked and state.current == nil and
      state.continuation_checkpoint == nil and state.continuation_reference != nil
  end

  defp stopped(state, reason),
    do:
      broadcast(%{state | stopped?: true}, :server_stopped, %{request_id: nil}, %{reason: reason})

  defp start_drain(state, from) do
    {:noreply,
     await_turn_boundary(%{state | conversation_drain: [from | state.conversation_drain]})}
  end

  defp await_turn_boundary(%{current: nil, conversation_drain: waiters} = state)
       when waiters != [] do
    send(self(), :conversation_drained)
    state
  end

  defp await_turn_boundary(state), do: state

  defp drain_persistence(%{checkpoint_error: error, continuation_checkpoint: token})
       when not is_nil(error) or not is_nil(token),
       do: {:error, :result_unconfirmed}

  defp drain_persistence(%{continuation_config: config, status: :blocked} = state)
       when not is_nil(config) do
    case Store.load_record(state.store, :agent, state.agent_id) do
      {:ok, %{"execution" => %{"state" => "claimed"}}} -> {:error, :result_unconfirmed}
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      {:error, _} -> {:error, :result_unconfirmed}
    end
  end

  defp drain_persistence(_), do: :ok

  defp finish_info(state) do
    if superseded?(state),
      do: {:stop, {:shutdown, :superseded}, state},
      else: {:noreply, state}
  end

  defp superseded?(state), do: state.status == :superseded or is_pid(state.superseded_by)

  defp prepare_resume(state, reference, opts) do
    with :ok <- approve_admission(state, opts),
         {:ok, record, state} <- fenced_record(state, reference) do
      prepare_owned_resume(state, record, reference, opts)
    end
  end

  defp prepare_owned_resume(state, record, reference, opts) do
    %{continuation_config: config, catalog: catalog} = state

    with :ok <- Record.resume_ready(record),
         {:ok, historical} <- historical_definition(config, catalog, record) do
      execution = record["execution"]

      base =
        case execution["progress"]["conversation_usage"] do
          nil -> Usage.sum([])
          data -> Usage.from_map!(data)
        end

      opts = Keyword.put(opts, :request_id, execution["request_id"])
      run = {:resume, reference, base, execution["pause_trace"], historical}
      {:ok, state, opts, run}
    else
      {:error, _} = error -> {:reply, error, state}
    end
  end

  defp start_run(state, prompt, opts, reply_to, run \\ :new) do
    state = activity(state)
    prompt = detach_prompt(prompt)
    id = request_id(opts)

    {reference, run_id, base_usage, pause_trace, historical} =
      case run do
        :new ->
          {nil, generate_id("run_"), state.usage, nil, nil}

        {:admitted, run_id} ->
          {nil, run_id, state.usage, nil, nil}

        {:resume, ref, base, pause_trace, historical} ->
          {ref, ref.run_id, base, pause_trace, historical}
      end

    parent = self()
    owner_token = make_ref()
    # A claim can commit before the Server receives its revision from the writer.
    attempt_id = if state.continuation_config, do: ExAgent.Run.new_id("attempt")

    {agent, continuation} =
      historical || {%{state.agent | model: state.model}, state.continuation_config}

    config = Observability.configuration(state.observability, opts)

    operation =
      if config do
        Observability.start(
          config,
          :run,
          Map.merge(
            Observability.ids(%{
              run_id: run_id,
              root_run_id: run_id,
              agent_id: state.agent_id,
              request_id: id
            }),
            Observability.agent_attributes(agent.name)
          ),
          opts[:trace_context],
          pause_trace
        )
      end

    run_opts =
      build_run_opts(state, run_id, opts)
      |> Keyword.put(:observability, config)
      |> Keyword.put(:observability_operation, operation)
      |> Keyword.put(:trace_context, Observability.context(operation))

    run_opts =
      if continuation do
        config =
          continuation
          |> Map.put(:snapshot_fence, state.snapshot_fence)
          |> Map.put(:on_snapshot_fence, fn fence, projection ->
            send(parent, {:snapshot_fence, owner_token, fence, projection})
          end)
          |> Map.put(:on_stale_lease, fn -> send(parent, {:stale_lease, owner_token}) end)
          |> Map.put(:snapshot_base_usage, base_usage)
          |> Map.put(:snapshot_metadata, ExAgent.SnapshotData.snapshot_metadata(state))
          |> Map.put(:snapshot_output_guarded, state.output_guarded?)
          |> Map.put(:snapshot_history_limit, state.max_history_bytes)
          |> Map.put(:request_id, id)
          |> Map.put(:attempt_id, attempt_id)
          |> Map.put(:on_writer, fn writer ->
            GenServer.call(parent, {:continuation_writer, run_id, owner_token, writer}, :infinity)
          end)

        Keyword.put(run_opts, :continuation, config)
      else
        Keyword.put(run_opts, :on_steering, fn handle ->
          GenServer.call(parent, {:open_steering, handle}, :infinity)
        end)
      end

    admission = admission(state, prompt, opts)
    catalog = state.catalog

    partial = %{
      output: nil,
      messages: run_opts[:message_history],
      new_messages: [],
      usage: @empty_usage,
      model: agent.model,
      run_step: 0,
      run_id: run_id,
      root_run_id: run_id,
      status: :running,
      usage_status: :unknown
    }

    task =
      ExAgent.RuntimeTask.start(fn ->
        case admission do
          {:error, reason} ->
            {:error,
             %RunError{
               reason: reason,
               partial: ExAgent.Result.from_terminal(%{partial | status: :failed})
             }}

          :ok ->
            cond do
              reference ->
                agent
                |> ExAgent.resume_internal(reference, run_opts)
                |> Catalog.classify(catalog)

              is_struct(prompt, JobNotice) ->
                ExAgent.run_internal(
                  agent,
                  JobNotice.text(prompt),
                  Keyword.put(run_opts, :job_notice, prompt)
                )

              true ->
                ExAgent.run_internal(agent, prompt, run_opts)
            end
        end
      end)

    %{
      state
      | status: :running,
        last_failure: nil,
        current: %{
          ref: task.ref,
          kind:
            cond do
              reference -> :resume
              reply_to == :event -> :message
              true -> :chat
            end,
          started_at: System.system_time(:millisecond),
          pid: task.pid,
          writer: nil,
          resume_reference: reference,
          historical_definition?: not is_nil(historical),
          attempt_id: attempt_id,
          owner_token: owner_token,
          reply_to: reply_to,
          request_id: id,
          run_id: run_id,
          admission_key: turn_key(opts[:idempotency_key]),
          progress: partial,
          draft: %Draft{},
          commentary: %Draft{},
          stream_checked?: false,
          base_usage: base_usage,
          observation: operation,
          observability: config
        }
    }
  end

  defp build_run_opts(state, run_id, opts) do
    parent = self()
    history = Keyword.get(opts, :message_history) || state.history

    opts
    |> Keyword.take(@forwarded_request_options)
    |> Keyword.merge(
      message_history: history,
      prepend_instructions: history == [],
      run_id: run_id,
      runtime_namespace: state.namespace,
      max_history_bytes: min(state.max_history_bytes, state.agent.max_history_bytes),
      on_event: fn event -> GenServer.call(parent, {:run_event_ack, event}, :infinity) end,
      on_progress: fn progress ->
        GenServer.call(parent, {:run_progress_ack, run_id, progress}, :infinity)
      end
    )
  end

  defp failure(cur, reason, status, accounting \\ nil) do
    # The last progress message may predate admission of in-flight work. Keep
    # its observed subtotals if there is no accounting from the Store.
    accounting = accounting || UsageCoverage.incomplete(cur.progress.usage)

    partial =
      cur.progress
      |> Map.merge(accounting)
      |> Map.put(:status, status)

    {:error,
     %RunError{
       reason: ExAgent.Retention.reason(reason),
       partial: ExAgent.Result.from_terminal(partial)
     }}
  end

  defp finish_run(state, {:error, %RunError{reason: :follow_up_not_pending}} = result, source),
    do: finish(state, result, :no_event, source)

  defp finish_run(%{current: %{writer: writer}} = state, {:error, _} = result, source)
       when is_pid(writer) do
    case external_cancellation(state) do
      {:ok, cancellation} ->
        {_result, state} = stop_cancelled_worker(state, {:ok, cancellation})
        state

      _ ->
        finish(state, result, nil, source)
    end
  end

  defp finish_run(state, result, source), do: finish(state, result, nil, source)

  defp finish(state, outcome, terminal, observation_source, reconcile \\ &Function.identity/1) do
    Observability.within(state.current.observation, fn ->
      finish_observed(state, outcome, terminal, observation_source, reconcile)
    end)
  end

  defp finish_observed(state, outcome, terminal, observation_source, reconcile) do
    cur = state.current
    Process.demonitor(cur.ref, [:flush])

    {outcome, observation_source} =
      case outcome do
        {:ok, result} when is_map(result) -> {{:ok, result}, observation_source}
        {:error, _} = error -> {error, observation_source}
        _ -> {failure(cur, :missing_terminal_result, :failed), :last_progress}
      end

    {outcome, state, status} = apply_run_outcome(state, outcome, observation_source)
    state = activity(reconcile.(%{state | current: nil, status: status}))

    Observability.run_result(cur.observation, outcome, observation_source)
    Observability.finish(cur.observation, outcome)

    state = finish_event(state, cur, terminal, outcome)

    if match?({:call, _}, cur.reply_to) do
      {:call, from} = cur.reply_to

      reply =
        if status == :superseded and match?({:error, %RunError{}}, outcome),
          do: {:error, :superseded},
          else: outcome

      GenServer.reply(from, reply)
    end

    if superseded?(state), do: cancel_superseded(state), else: drain(state)
  end

  defp finish_event(state, _cur, :no_event, _outcome), do: state

  defp finish_event(state, cur, {:cancelled, payload}, _outcome),
    do: broadcast_cancellation(state, cur, :cancelled, persistence(state), payload)

  defp finish_event(state, cur, nil, outcome) do
    {type, payload} =
      case outcome do
        {:ok, %{status: :paused} = result} -> {:run_paused, Event.result_payload(result)}
        {:ok, result} -> {:run_finished, Event.result_payload(result)}
        {:error, reason} -> {:run_failed, Event.error_payload(reason)}
      end

    state =
      if type == :run_failed,
        do: %{state | last_failure: ExAgent.Chat.failure(cur.run_id, payload)},
        else: state

    broadcast(state, type, cur, Map.put(payload, :persistence, persistence(state)))
  end

  defp snapshot_reply({:error, %CheckpointError{reason: :superseded}} = error, state),
    do: {:stop, {:shutdown, :superseded}, error, cancel_superseded(state)}

  defp snapshot_reply(:ok, %{snapshot_fence: {:fork_seed, _}} = state),
    do: {:reply, :ok, %{state | snapshot_fence: Fork.seed_fence(snapshot(state))}}

  defp snapshot_reply(result, state), do: {:reply, result, state}

  defp reset_snapshot(state) do
    {result, state} = RuntimeCheckpoint.commit(clear_history(state), :agent, :ok, &snapshot/1)
    snapshot_reply(result, state)
  end

  defp stop_superseded(state),
    do: {:stop, {:shutdown, :superseded}, {:error, :superseded}, cancel_superseded(state)}

  defp queue_request(state, kind, prompt, queued_opts, bytes) do
    reserve_turn(state, queued_opts, fn state, receipt ->
      enqueue(state, kind, prompt, queued_opts, bytes, receipt)
    end)
  end

  defp reserve_turn(state, opts, dispatch) do
    if opts[:admission_intent] do
      case Admission.claim(state, opts) do
        {{:ok, {:new, row}}, state} -> dispatch.(state, Admission.receipt(state, row))
        {{:ok, {:existing, row}}, state} -> {:reply, {:ok, Admission.receipt(state, row)}, state}
        {error, state} -> {:reply, error, state}
      end
    else
      dispatch.(state, Admission.admitted(generate_id("run_"), request_id(opts)))
    end
  end

  defp live_turn(%{current: %{run_id: id, request_id: request_id} = current}),
    do: [turn(id, request_id, current[:admission_key], :running)]

  defp live_turn(%{status: status, continuation_reference: %{run_id: id}} = state)
       when status in [:paused, :blocked],
       do: [turn(id, state.continuation_request_id, nil, status)]

  defp live_turn(_), do: []

  defp turn(run_id, request_id, key, status) do
    %{
      run_id: run_id,
      request_id: Retention.detach_binary(request_id),
      admission_key: turn_key(key),
      status: status
    }
  end

  defp turn_key({expires, id}), do: {expires, Retention.detach_binary(id)}
  defp turn_key(nil), do: nil

  defp enqueue(state, kind, prompt, queued_opts, bytes, receipt) do
    entry = {{detach_prompt(prompt), queued_opts}, bytes, receipt.run_id}

    {pending, position} =
      if kind == :steer,
        do: {:queue.in_r(entry, state.pending), :front},
        else: {:queue.in(entry, state.pending), :back}

    state = activity(%{state | pending: pending, pending_bytes: state.pending_bytes + bytes})
    state = broadcast(state, :server_request_queued, receipt, %{position: position})
    {:reply, {:ok, receipt}, state}
  end

  defp continuation_wait(request, from, status, state)
       when status not in [:paused, :blocked, :reset_required],
       do: handle_call(request, from, state)

  defp continuation_wait(_request, _from, _status, state),
    do: {:reply, {:error, :continuation_pending}, state}

  defp cancel_superseded(state) do
    {state, _} = cancel_queue(state, :superseded)
    stopped(state, :superseded)
  end

  defp cancel_queued(state, run_id) do
    case Enum.split_while(:queue.to_list(state.pending), fn {_, _, id} -> id != run_id end) do
      {before, [entry | rest]} ->
        case resolve_queued_cancellation(state, entry, :cancelled) do
          {:ok, payload, state} ->
            state = %{state | pending: :queue.from_list(before ++ rest)}
            {:ok, finish_queued_cancellation(state, entry, payload)}

          {:error, reason, state} ->
            pending = MapSet.put(state.pending_cancellations, run_id)
            {:error, reason, %{state | pending_cancellations: pending}}
        end

      {_, []} ->
        :not_found
    end
  end

  defp cancel_queue(state, reason) do
    {state, result} =
      Enum.reduce(:queue.to_list(state.pending), {state, :ok}, fn {_, _, run_id} = entry,
                                                                  {state, result} ->
        reason =
          if MapSet.member?(state.pending_cancellations, run_id), do: :cancelled, else: reason

        case resolve_queued_cancellation(state, entry, reason) do
          {:ok, payload, state} ->
            {finish_queued_cancellation(state, entry, payload), result}

          {:error, error, state} ->
            persistence = unconfirmed_cancellation(persistence(state).mode, error)
            payload = queued_cancellation(reason, persistence)
            {finish_queued_cancellation(state, entry, payload), {:error, :result_unconfirmed}}
        end
      end)

    {%{state | pending: :queue.new()}, result}
  end

  defp resolve_queued_cancellation(state, {{_, opts}, _, _}, reason) do
    volatile = %{mode: :disabled, status: :confirmed, revision: 0, error: nil}

    case opts[:idempotency_key] && Admission.cancel(state, opts, reason) do
      {{:ok, {:existing, row}}, state} ->
        receipt = Admission.receipt(state, row)
        {:ok, queued_cancellation(receipt.reason, receipt.persistence), state}

      {{:error, :idempotency_expired}, state} ->
        {:ok, queued_cancellation(reason, volatile), state}

      {{:error, reason}, state} ->
        {:error, reason, state}

      nil ->
        {:ok, queued_cancellation(reason, volatile), state}
    end
  end

  defp queued_cancellation(reason, persistence),
    do: cancellation_payload(Event.error_payload(reason), :cancelled_before_start, persistence)

  defp finish_queued_cancellation(state, {{_, opts}, bytes, run_id}, payload) do
    state = %{
      state
      | pending_bytes: state.pending_bytes - bytes,
        pending_cancellations: MapSet.delete(state.pending_cancellations, run_id)
    }

    request = %{run_id: run_id, request_id: opts[:request_id]}
    broadcast(state, :server_request_cancelled, request, payload)
  end

  @impl true
  def terminate({ServerCall, :stop, reason, ref}, state) when is_reference(ref) do
    result = stop_and_reject_unread(state)
    send(ref, {ServerCall, :stopped, ref, result})
    exit_stopped(reason)
  end

  def terminate(_reason, state) do
    stop_and_reject_unread(state)
    :ok
  end

  # Preserve the public exit reason after consuming the system stop token.
  # An exit exception for a normal shutdown is logged as a callback failure.
  defp exit_stopped(reason)
       when reason in [:normal, :shutdown] or
              (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown) do
    Process.flag(:trap_exit, false)
    Process.exit(self(), reason)
  end

  defp exit_stopped(reason), do: exit(reason)

  defp stop_and_reject_unread(state) do
    result = if state.stopped?, do: :ok, else: stop_work(state)
    # A marker bounds the drain even when new callers keep arriving. Later
    # calls only observe death and therefore remain unconfirmed.
    marker = make_ref()
    send(self(), marker)
    reject_unread(marker)
    result
  end

  defp stop_work(state) do
    {state, active_result} = stop_active(state, state.current)
    {state, queue_result} = cancel_queue(state, :stopped)
    stopped(state, :stopped)

    with :ok <- active_result, do: queue_result
  end

  defp stop_active(state, nil), do: {state, :ok}

  defp stop_active(state, cur) do
    with {:call, from} <- cur.reply_to,
         do: GenServer.reply(from, {:error, :result_unconfirmed})

    result =
      case stop_continuation_worker(cur) do
        :ok -> :ok
        {:error, _} -> {:error, :result_unconfirmed}
      end

    {:error, error} = failure(cur, :stopped, :cancelled)
    persistence = unconfirmed_cancellation(persistence(state).mode, nil)

    {broadcast_cancellation(state, cur, :cancelled, persistence, cancellation_error(error)),
     result}
  end

  defp unconfirmed_cancellation(mode, error) do
    %{mode: mode, status: :unconfirmed, revision: nil, error: error && Event.error_payload(error)}
  end

  defp reject_unread(marker) do
    receive do
      ^marker ->
        :ok

      {:"$gen_call", {pid, _} = from, _request} when is_pid(pid) ->
        GenServer.reply(from, {:exagent_unread, self()})
        reject_unread(marker)

      _ ->
        reject_unread(marker)
    end
  end

  # The record may only differ from the fence because this Server's own attempt
  # advanced it and then ended without reporting (a crashed worker or a failed
  # abort). That attempt's claim is unique, so adopt the stored state.
  defp fenced_record(state, reference \\ nil) do
    loaded =
      if reference,
        do: Record.load_resume_record(state.store, state.agent_id, reference),
        else: Store.load_record(state.store, :agent, state.agent_id)

    case loaded do
      {:ok, record} ->
        cond do
          reference && state.current ->
            {:error, :busy}

          ExAgent.Continuation.Writer.snapshot_fence(record) == state.snapshot_fence ->
            {:ok, record, state}

          own_attempt?(state.continuation_reference, record) ->
            {:ok, record, state_from_record(state, record)}

          true ->
            {:error, :superseded}
        end

      {:error, :not_found} when state.snapshot_fence != :absent ->
        {:error, :superseded}

      {:error, :legacy_snapshot} when is_nil(reference) ->
        Fork.confirm_seed(state.store, state.agent_id, state.snapshot_fence)

      error ->
        error
    end
  end

  defp own_attempt?(%{record_id: id, run_id: run, attempt_id: attempt}, record)
       when is_binary(attempt),
       do:
         record["record_id"] == id and record["execution"]["run_id"] == run and
           record["execution"]["attempt_id"] == attempt

  defp own_attempt?(_, _), do: false

  defp continuation_wait?(state),
    do:
      state.continuation_config != nil and state.current == nil and
        state.continuation_checkpoint == nil and
        state.status in [:paused, :blocked, :reset_required]

  # Writer.open registers synchronously before its first Store transition.
  # Until then the attempt's partial result is provisional. A failed resume
  # still requires recovery before queued turns can start.
  defp apply_run_outcome(
         %{continuation_config: config} = state,
         {:error, %RunError{reason: :superseded}} = outcome,
         _
       )
       when not is_nil(config),
       do: {outcome, state, :superseded}

  defp apply_run_outcome(state, {:error, %RunError{reason: :follow_up_not_pending}} = outcome, _),
    do: {outcome, state, :idle}

  defp apply_run_outcome(
         %{
           continuation_config: config,
           continuation_checkpoint: nil,
           current: %{writer: nil, resume_reference: reference}
         } = state,
         {:error, %RunError{}} = outcome,
         :confirmed
       )
       when not is_nil(config), do: {outcome, state, if(reference, do: :blocked, else: :idle)}

  defp apply_run_outcome(state, outcome, _source) do
    cur = state.current
    previous_count = tuple_size(state.history_index.messages)

    progress =
      case outcome do
        {:ok, result} -> result
        {:error, %RunError{partial: partial}} -> partial
        _ -> cur.progress
      end

    projection = cur[:projection]
    {state, retention_error} = integrate(state, confirmed_history(progress, projection), outcome)

    outcome =
      if retention_error,
        do:
          {:error,
           %RunError{
             reason: retention_error,
             partial: ExAgent.Result.from_terminal(%{progress | status: :failed})
           }},
        else: outcome

    {outcome, state} =
      if state.continuation_config do
        token = Map.get(progress, :continuation_checkpoint) || state.continuation_checkpoint
        state = publish_confirmed_rows(state, projection, previous_count)

        {outcome,
         %{
           state
           | continuation_reference: Map.get(progress, :continuation),
             continuation_request_id: cur.request_id,
             continuation_checkpoint: token,
             continuation_checkpoint_error: token && run_checkpoint_error(token, outcome)
         }}
      else
        rows = HistoryPage.candidate(state, outcome)

        {reply, state} =
          RuntimeCheckpoint.commit(state, :agent, outcome, &snapshot(&1, rows),
            observability: cur.observability,
            trace_context: Observability.context(cur.observation)
          )

        state =
          if is_nil(state.checkpoint_error),
            do: HistoryPage.publish(state, rows, previous_count),
            else: state

        {reply, state}
      end

    status =
      cond do
        match?({:error, %CheckpointError{reason: :superseded}}, outcome) -> :superseded
        state.continuation_checkpoint -> :blocked
        progress[:status] == :paused -> :paused
        match?({:failed_turn, _, _}, projection) -> historical_status(cur)
        state.continuation_config && match?({:error, _}, outcome) -> :blocked
        true -> historical_status(cur)
      end

    {outcome, state, status}
  end

  defp historical_status(%{historical_definition?: true}), do: :blocked
  defp historical_status(_), do: :idle

  defp confirmed_history(progress, {:failed_turn, history, _rows}) do
    {:ok, messages} = ExAgent.Message.from_json(history)
    Map.put(progress, :messages, messages)
  end

  defp confirmed_history(progress, _projection), do: progress

  defp publish_confirmed_rows(state, nil, _), do: state

  defp publish_confirmed_rows(state, {:failed_turn, history, rows}, previous_count),
    do: publish_confirmed_rows(state, {history, rows}, previous_count)

  defp publish_confirmed_rows(state, {history, rows}, previous_count) do
    rows =
      rows
      |> AcceptedRows.matching(history, state.history)
      |> AcceptedRows.trim(state.max_history_bytes)

    HistoryPage.publish(state, rows, previous_count)
  end

  defp integrate(state, progress, outcome) do
    {usage, retention_error} =
      merge_usage(
        if(state.continuation_config, do: state.current.base_usage, else: state.usage),
        Map.get(progress, :usage)
      )
      |> ExAgent.Retention.usage()

    state = HistoryPage.update(state, reusable_history(state, progress, outcome))

    state = %{
      state
      | model:
          if(state.current.historical_definition?,
            do: state.model,
            else: Map.get(progress, :model, state.model)
          ),
        usage: usage
    }

    {state, retention_error}
  end

  # A sibling failure, cancellation or worker loss can mask a guardrail
  # decision. Only a completed live turn can promote its candidate history.
  defp reusable_history(%{continuation_config: nil} = state, progress, {:error, %RunError{} = e}) do
    if state.guarded_history? or guardrail_failure?(e.reason),
      do: state.history,
      else: Map.get(progress, :messages, state.history)
  end

  defp reusable_history(state, progress, _), do: Map.get(progress, :messages, state.history)

  defp guardrail_failure?({:guardrail_tripped, _, _, _}), do: true
  defp guardrail_failure?({:capability_failed, ExAgent.Guardrail, _, _}), do: true
  defp guardrail_failure?({:tool_execution_failed, _, reason}), do: guardrail_failure?(reason)
  defp guardrail_failure?(%RunError{reason: reason}), do: guardrail_failure?(reason)
  defp guardrail_failure?(_), do: false

  defp merge_usage(acc, nil), do: acc

  defp merge_usage(acc, usage) do
    Usage.add(
      %{acc | details: ExAgent.SnapshotData.json(acc.details)},
      %{usage | details: ExAgent.SnapshotData.json(usage.details)}
    )
  end

  defp drain(state) do
    if conversation_draining?(state),
      do: await_turn_boundary(state),
      else: dispatch_pending(state)
  end

  defp dispatch_pending(%{checkpoint_error: error} = state) when not is_nil(error), do: state

  defp dispatch_pending(%{status: status} = state)
       when status in [:paused, :blocked, :reset_required],
       do: state

  defp dispatch_pending(%{current: current} = state) when not is_nil(current), do: state

  defp dispatch_pending(state), do: drain_queue(state, state.pending, :queue.new())

  defp drain_queue(state, pending, deferred) do
    case :queue.out(pending) do
      {:empty, _} ->
        %{state | status: :idle, pending: deferred}

      {{:value, {{prompt, opts}, bytes, run_id} = entry}, rest} ->
        if MapSet.member?(state.pending_cancellations, run_id) do
          case resolve_queued_cancellation(state, entry, :cancelled) do
            {:ok, payload, state} ->
              state |> finish_queued_cancellation(entry, payload) |> drain_queue(rest, deferred)

            {:error, _reason, state} ->
              drain_queue(state, rest, :queue.in(entry, deferred))
          end
        else
          if conversation_draining?(state) do
            await_turn_boundary(%{state | pending: :queue.join(deferred, pending)})
          else
            start_run(
              %{
                state
                | pending: :queue.join(deferred, rest),
                  pending_bytes: state.pending_bytes - bytes
              },
              prompt,
              opts,
              :event,
              {:admitted, run_id}
            )
          end
        end
    end
  end

  defp snapshot(state), do: snapshot(state, HistoryPage.accepted_rows(state))

  defp snapshot(state, rows) do
    Snapshot.new(
      agent_id: state.agent_id,
      history: state.history,
      usage: state.usage,
      metadata: ExAgent.SnapshotData.snapshot_metadata(state),
      output_guarded: state.output_guarded?,
      accepted_rows: if(rows != [], do: rows),
      revision: state.revision
    )
  end

  defp clear_history(state) do
    %{
      state
      | history: [],
        history_index: HistoryPage.new([]),
        last_failure: nil,
        usage: Usage.sum([]),
        output_guarded?: state.definition_output_guarded?
    }
  end

  defp persistence(%{continuation_config: nil} = state),
    do: ExAgent.ServerPersistence.snapshot(state)

  defp persistence(%{continuation_checkpoint: nil} = state),
    do:
      ExAgent.ServerPersistence.atomic(
        state.continuation_reference && state.continuation_reference.revision,
        nil
      )

  defp persistence(state) do
    error =
      state.continuation_checkpoint_error ||
        checkpoint_error(state.continuation_checkpoint, :unconfirmed)

    ExAgent.ServerPersistence.atomic(error.revision, error)
  end

  # One CheckpointError shape for a pending atomic command, whichever operation
  # left it: a run, reset/2, abort/2 or a retry from checkpoint/2.
  defp checkpoint_error(token, reason) do
    revision =
      case token["expected_revision"] do
        "absent" -> 1
        revision -> revision + 1
      end

    %CheckpointError{
      operation: :agent,
      reason: Retention.reason(reason),
      result: :ok,
      revision: revision
    }
  end

  defp run_checkpoint_error(
         token,
         {:error, %RunError{reason: {:continuation_checkpoint_failed, reason}}}
       ),
       do: checkpoint_error(token, reason)

  defp run_checkpoint_error(token, {:error, %RunError{reason: reason}}),
    do: checkpoint_error(token, reason)

  defp run_checkpoint_error(token, _), do: checkpoint_error(token, :unconfirmed)

  defp load_runtime_state(store, id, nil, _, _), do: load_state(store, id)

  defp load_runtime_state(store, id, config, agent, catalog) do
    case Store.load_record(store, :agent, id) do
      {:error, :not_found} ->
        load_state(nil, id)

      {:error, :legacy_snapshot} ->
        with {:ok, snapshot} <- Fork.load_seed(store, id),
             {:ok, restored} <- restore_snapshot(snapshot),
             do: {:ok, Map.put(restored, :snapshot_fence, Fork.seed_fence(snapshot))}

      {:ok, record} ->
        restore_record(record, config, agent, catalog)

      error ->
        error
    end
  end

  defp restore_record(record, config, agent, catalog) do
    with {:ok, {snapshot, messages}} <-
           Record.snapshot_with_history(
             record["snapshot"],
             {config.store.namespace, :agent, config.id}
           ),
         {:ok, model, adoption_required?} <-
           agent |> restore_run_model(config, catalog, record) |> Catalog.classify(catalog) do
      messages =
        if ExAgent.Continuation.GuardrailEvidence.unreviewed_reconciled_response?(record),
          do: Enum.drop(messages, -1),
          else: messages

      status =
        case record["execution"]["state"] do
          state when state in ~w(pending ready) ->
            :paused

          state when state in ~w(claimed uncertain) ->
            :blocked

          _ ->
            cond do
              ExAgent.Continuation.Frame.open_batch?(messages) -> :reset_required
              adoption_required? -> :blocked
              true -> :idle
            end
        end

      {:ok,
       %{
         history: messages,
         output_guarded: snapshot.output_guarded,
         accepted_rows: snapshot.accepted_rows,
         metadata: snapshot.metadata,
         usage: Snapshot.usage_struct(snapshot),
         model: model,
         revision: snapshot.revision,
         snapshot_fence: ExAgent.Continuation.Writer.snapshot_fence(record),
         status: status,
         continuation: Record.runtime_reference(record, config.id),
         continuation_request_id: record["execution"]["request_id"]
       }}
    end
  end

  defp restore_run_model(agent, config, catalog, record) do
    case historical_definition(config, catalog, record) do
      {:ok, {%ExAgent{} = historical, binding}} ->
        with {:ok, _} <- ExAgent.Continuation.Frame.model_from_record(historical, record, binding),
             do: {:ok, agent.model, not RunHeader.open?(RunHeader.status(record))}

      {:ok, nil} ->
        with {:ok, model} <- ExAgent.Continuation.Frame.model_from_record(agent, record, config),
             do: {:ok, model, false}

      {:ok, {:adopted, current?}} ->
        {:ok, agent.model, not current?}

      {:error, _} = error ->
        error
    end
  end

  defp historical_definition(_config, nil, record) do
    if Record.adopted_binding(record),
      do: {:error, {:adopted_definition_requires, :catalog}},
      else: {:ok, nil}
  end

  defp historical_definition(config, catalog, %{"record_version" => 1} = record) do
    identity = Catalog.record_identity(record)

    case Record.adopted_binding(record) do
      nil ->
        with {:ok, entry} <- Catalog.resolve(catalog, identity) do
          if Catalog.matches?(config, identity) do
            {:ok, nil}
          else
            with {:ok, binding} <-
                   ExAgent.Continuation.Writer.config(Catalog.binding(entry, config)),
                 :ok <- continuation_definition(entry.agent, binding) do
              {:ok, {entry.agent, binding}}
            end
          end
        end

      adopted ->
        identity =
          Map.put(Catalog.identity(adopted), :handoff_policies, adopted["handoff_policies"])

        with {:ok, _} <- Catalog.resolve(catalog, identity),
             do: {:ok, {:adopted, Catalog.matches?(config, identity)}}
    end
  end

  defp historical_definition(_config, _catalog, _record),
    do: {:error, :invalid_continuation_frame}

  defp state_from_record(state, record) do
    case restore_record(
           record,
           state.continuation_config,
           state.agent,
           state.catalog
         ) do
      {:ok, restored} ->
        previous_count = tuple_size(state.history_index.messages)
        state = HistoryPage.update(state, restored.history)

        state =
          HistoryPage.publish(
            state,
            restored_rows(restored, state.max_history_bytes),
            previous_count
          )

        %{
          state
          | output_guarded?:
              state.definition_output_guarded? or HistoryPage.restored_guarded?(restored),
            usage: restored.usage,
            model: restored.model,
            snapshot_metadata: Fork.lineage(state.snapshot_metadata, restored.metadata),
            revision: restored.revision,
            snapshot_fence: restored.snapshot_fence,
            continuation_reference: restored.continuation,
            continuation_request_id: restored.continuation_request_id,
            status: if(state.current, do: :running, else: restored.status)
        }

      _ ->
        %{state | status: :blocked}
    end
  end

  defp abort_continuation(state) do
    # Order the cancellation and finish on the CAS before stopping the worker.
    # If finish won, the worker still carries the detailed result to publish.
    {result, state} = state |> track_abort() |> cancel_continuation()

    {result, state} =
      case {state.current, result} do
        {nil, _} ->
          {result, state |> reconcile_abort(result) |> watch_continuation() |> drain()}

        {_, {:error, :run_not_active}} ->
          {result, %{state | continuation_abort: nil}}

        _ ->
          stop_cancelled_worker(state, result)
      end

    reply = with {:ok, _} <- result, do: :ok

    if superseded?(state),
      do: {:stop, {:shutdown, :superseded}, reply, state},
      else: {:reply, reply, state}
  end

  defp track_abort(%{current: nil} = state), do: state

  defp track_abort(%{current: current} = state),
    do: %{state | continuation_abort: Map.take(current, [:run_id, :request_id])}

  defp stop_cancelled_worker(state, result) do
    current = state.current
    result = with :ok <- stop_continuation_worker(current), do: result

    {current, accounting} =
      case result do
        {:ok, %{record: record, evidence: {run_id, status, _}}} ->
          current = update_in(current.progress, &Map.delete(&1, :continuation_checkpoint))
          {current, cancellation_accounting(record, run_id, status)}

        _ ->
          {current, nil}
      end

    {:error, error} = outcome = failure(current, :cancelled, :cancelled, accounting)

    abort =
      Map.put(Map.take(current, [:run_id, :request_id]), :payload, cancellation_error(error))

    state = %{state | current: current, continuation_abort: abort}

    {result, finish(state, outcome, :no_event, :last_progress, &reconcile_abort(&1, result))}
  end

  defp stop_continuation_worker(current) do
    _ = Task.Supervisor.terminate_child(ExAgent.TaskSupervisor, current.pid)

    if is_pid(current.writer) do
      ref = Process.monitor(current.writer)
      Process.exit(current.writer, :kill)

      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 ->
          Process.demonitor(ref, [:flush])
          {:error, :continuation_owner_not_quiescent}
      end
    else
      # No Store dispatch is allowed until the writer's registration ACK.
      :ok
    end
  end

  defp reconcile_abort(state, {:ok, %{record: nil}}) do
    %{
      state
      | status: :idle,
        continuation_reference: nil,
        continuation_request_id: nil,
        continuation_abort: nil,
        snapshot_fence: :absent
    }
  end

  defp reconcile_abort(state, {:ok, %{record: record, evidence: evidence}}) do
    state = publish_cancellation(state, record, evidence)
    state_from_record(%{state | continuation_abort: nil}, record)
  end

  defp reconcile_abort(state, {:error, _}), do: %{state | status: :blocked}

  defp abort_stored(
         %{continuation_reference: %{run_id: id}, continuation_checkpoint: token} = state,
         id
       )
       when not is_nil(token),
       do: {:reply, {:error, :checkpoint_pending}, state}

  defp abort_stored(%{status: :paused, continuation_reference: %{run_id: id} = ref} = state, id),
    do: abort_reference(state, ref)

  defp abort_stored(
         %{status: :blocked, continuation_reference: %{run_id: id} = observed} = state,
         id
       ) do
    lifetime = observed.record_id

    with {:ok, %{"record_id" => ^lifetime, "execution" => %{"run_id" => ^id}} = record} <-
           Store.load_record(state.store, :agent, state.agent_id) do
      abort_blocked_record(state, record, observed.attempt_id)
    else
      {:error, :not_found} -> {:reply, {:error, :run_not_active}, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
      {:ok, _} -> {:reply, {:error, :continuation_abort_conflict}, state}
    end
  end

  defp abort_stored(state, _id), do: {:reply, {:error, :run_not_active}, state}

  defp abort_blocked_record(state, record, observed_attempt) do
    execution = record["execution"]
    ref = Record.runtime_reference(record, state.agent_id)

    cond do
      execution["state"] == "claimed" and ref.attempt_id == observed_attempt ->
        abort_reference(state, ref, %{"attempt_id" => ref.attempt_id})

      execution["state"] == "claimed" ->
        {:reply, {:error, :continuation_abort_conflict}, state}

      execution["state"] in ["ready", "pending"] or
          Record.recovered_model_uncertainty?(execution) ->
        abort_reference(state, ref)

      execution["state"] == "uncertain" ->
        # The cancelled turn can still need effect evidence.
        reply =
          if Record.closing(record) == "cancelled", do: :ok, else: {:error, :continuation_pending}

        {:reply, reply, state}

      true ->
        {result, state} = observed_cancellation(state, record)
        {:reply, {:error, :run_not_active}, drain(reconcile_abort(state, result))}
    end
  end

  defp abort_reference(state, ref, payload \\ %{}) do
    case abort_transition(
           state,
           ref.revision,
           ref.record_id,
           "cancel",
           Map.put(payload, "run_id", ref.run_id),
           :observed
         ) do
      {{:ok, _} = result, state} ->
        {:reply, :ok, state |> reconcile_abort(result) |> watch_continuation() |> drain()}

      {{:error, _} = error, %{continuation_checkpoint: nil} = state} ->
        {:reply, error, %{state | continuation_abort: nil}}

      {error, state} ->
        {:reply, error, reconcile_abort(state, error)}
    end
  end

  defp cancel_continuation(state, attempts \\ 3)
  defp cancel_continuation(state, 0), do: {{:error, :continuation_abort_conflict}, state}

  defp cancel_continuation(%{current: %{resume_reference: ref} = current} = state, attempts)
       when not is_nil(ref) do
    %{record_id: lifetime, run_id: run} = ref

    case Store.load_record(state.store, :agent, state.agent_id) do
      {:ok,
       %{
         "record_id" => ^lifetime,
         "revision" => revision,
         "execution" => %{"run_id" => ^run, "state" => status}
       } = record} ->
        state = observe_cancelled_admissions(state, record)

        if status in ~w(completed failed denied expired cancelled) or
             (status == "uncertain" and Record.closing(record) == "cancelled") do
          observed_cancellation(state, record)
        else
          payload =
            if status == "ready" and revision == ref.revision,
              do: %{"run_id" => run},
              else: %{"run_id" => run, "attempt_id" => current.attempt_id}

          abort_transition(state, revision, lifetime, "cancel", payload, attempts)
        end

      {:error, reason} = error when reason != :not_found ->
        {error, state}

      _ ->
        {{:error, :continuation_abort_conflict}, state}
    end
  end

  defp cancel_continuation(state, attempts) do
    case cancellation_record(state) do
      {:error, :not_found} ->
        if state.continuation_abort do
          case abort_execution(state) do
            {:ok, payload} ->
              abort_transition(
                state,
                :absent,
                generate_id("record_"),
                "create_cancelled",
                payload,
                attempts
              )

            {:error, _} = error ->
              {error, state}
          end
        else
          {{:ok, %{record: nil, evidence: nil}}, state}
        end

      {:error, _} = error ->
        {error, state}

      {:ok, record} ->
        state = observe_cancelled_admissions(state, record)

        abort =
          state.continuation_abort ||
            %{
              run_id: record["execution"]["run_id"],
              request_id: record["execution"]["request_id"]
            }

        state = %{state | continuation_abort: abort}
        target = abort.run_id
        same? = target == record["execution"]["run_id"]
        execution = record["execution"]
        status = execution["state"]

        cond do
          same? and
              (status in ~w(ready pending claimed) or
                 Record.recovered_model_uncertainty?(execution)) ->
            payload =
              case {state.current, status} do
                {%{attempt_id: attempt}, "claimed"} ->
                  %{"run_id" => target, "attempt_id" => attempt}

                {%{}, _} ->
                  %{"run_id" => target}

                {nil, _} ->
                  %{}
              end

            abort_transition(
              state,
              record["revision"],
              record["record_id"],
              "cancel",
              payload,
              attempts
            )

          same? ->
            observed_cancellation(state, record)

          status in ~w(completed failed denied expired cancelled) ->
            abort_transition(
              state,
              record["revision"],
              record["record_id"],
              "fence_admission",
              %{"run_id" => target},
              attempts
            )

          true ->
            {{:error, :continuation_abort_conflict}, state}
        end
    end
  end

  defp cancellation_record(state) do
    case Store.load_record(state.store, :agent, state.agent_id) do
      {:error, :legacy_snapshot} ->
        case Fork.confirm_seed(state.store, state.agent_id, state.snapshot_fence) do
          {:seed, _} -> {:error, :not_found}
          error -> error
        end

      result ->
        result
    end
  end

  defp abort_execution(state) do
    config = state.continuation_config
    %{run_id: run_id, request_id: request_id} = state.continuation_abort

    with {:ok, frame} <- ExAgent.Continuation.Frame.aborted(state.model, run_id, config) do
      execution = %{
        "continuation_id" => generate_id("continuation_"),
        "run_id" => run_id,
        "request_id" => request_id,
        "definition" => config.definition,
        "policy" => config.policy,
        "model_ref" => config.model_ref,
        "deadline_at" => config[:deadline_at],
        "expires_at" => config.expires_at,
        "progress" => %{"runtime" => frame}
      }

      payload =
        %{
          "execution" => execution,
          "snapshot" => ExAgent.Continuation.Record.snapshot_data(snapshot(state))
        }

      {:ok, Fork.seed_payload(payload, state.snapshot_fence)}
    end
  rescue
    _ -> {:error, :invalid_continuation_snapshot}
  end

  defp abort_transition(state, revision, lifetime, operation, payload, attempts) do
    command = %{
      "record_id" => lifetime,
      "operation" => operation,
      "operation_id" => generate_id("abort_"),
      "actor_id" => "exagent-server",
      "payload" => payload
    }

    token =
      Checkpoint.token(
        state.continuation_config.store.namespace,
        state.agent_id,
        revision,
        command
      )

    limit =
      Map.get(
        state.continuation_config,
        :max_checkpoint_bytes,
        ExAgent.Continuation.Record.max_bytes()
      )

    with :ok <- ExAgent.Retention.check(token, limit, :checkpoint) do
      case ExAgent.Continuation.retry_checkpoint(state.store, token) do
        {:ok, %{record: record, receipt: receipt}} ->
          {{:ok, %{record: record, evidence: cancellation_receipt(token, receipt)}}, state}

        {:error, reason}
        when attempts == :observed and reason in [:conflict, :record_mismatch, :not_found] ->
          {{:error, :continuation_abort_conflict}, state}

        {:error, :invalid_transition}
        when operation == "cancel" and is_map_key(payload, "run_id") ->
          {{:error, :continuation_abort_conflict}, state}

        {:error, reason} when reason in [:conflict, :record_mismatch] ->
          cancel_continuation(state, attempts - 1)

        {:error, reason} ->
          error = checkpoint_error(token, reason)

          {{:error, error},
           %{state | continuation_checkpoint: token, continuation_checkpoint_error: error}}
      end
    else
      {:error, _} = error -> {error, state}
    end
  end

  # A retry may return a newer record. Use the exact cancellation or admission
  # fence receipt for the event's status and revision.
  defp cancellation_receipt(
         %{"command" => %{"actor_id" => "exagent-server", "operation" => operation}},
         %{
           "operation" => operation,
           "run_id" => run_id,
           "revision" => revision,
           "state" => status
         }
       )
       when operation in ["cancel", "create_cancelled"] and status in ["cancelled", "uncertain"],
       do: {run_id, status, revision}

  defp cancellation_receipt(
         %{"command" => %{"operation" => "fence_admission", "payload" => %{"run_id" => run_id}}},
         %{"operation" => "fence_admission", "revision" => revision}
       ),
       do: {run_id, "cancelled", revision}

  defp cancellation_receipt(_, _), do: nil

  defp observed_cancellation(
         %{current: %{run_id: run_id}} = state,
         %{"execution" => %{"run_id" => run_id, "state" => status}} = record
       )
       when status in ["cancelled", "uncertain"] do
    evidence =
      external_cancellation_evidence(state, record) ||
        if(status == "uncertain", do: {run_id, status, record["revision"]})

    if evidence,
      do: {{:ok, %{record: record, evidence: evidence}}, state},
      else: {{:error, :run_not_active}, state}
  end

  defp observed_cancellation(%{current: %{}} = state, _record),
    do: {{:error, :run_not_active}, state}

  defp observed_cancellation(state, record),
    do: {{:ok, %{record: record, evidence: external_cancellation_evidence(state, record)}}, state}

  defp external_cancellation(state) do
    with {:ok, record} <- Store.load_record(state.store, :agent, state.agent_id),
         {_, _, _} = evidence <- external_cancellation_evidence(state, record) do
      {:ok, %{record: record, evidence: evidence}}
    else
      _ -> :unchanged
    end
  end

  defp external_cancellation_evidence(
         %{current: %{run_id: run_id, resume_reference: resume, attempt_id: attempt}},
         %{"execution" => %{"run_id" => run_id}} = record
       ) do
    if is_nil(resume) or
         (resume.record_id == record["record_id"] and
            own_or_unclaimed_resume?(record, resume, attempt)),
       do: Record.cancellation_evidence(record)
  end

  defp external_cancellation_evidence(
         %{
           status: :blocked,
           continuation_reference: %{record_id: id, run_id: run, revision: seen}
         },
         %{"record_id" => id, "execution" => %{"run_id" => run, "state" => "cancelled"}} = record
       ) do
    case Record.cancellation_evidence(record) do
      {^run, _, revision} = evidence when revision > seen -> evidence
      _ -> nil
    end
  end

  defp external_cancellation_evidence(_, _), do: nil

  defp own_or_unclaimed_resume?(record, resume, attempt) do
    claims =
      for {_, %{"operation" => "claim", "run_id" => run, "revision" => revision} = receipt} <-
            record["receipts"],
          run == resume.run_id and revision > resume.revision,
          do: receipt

    case Enum.max_by(claims, & &1["revision"], fn -> nil end) do
      nil -> true
      %{"attempt_id" => ^attempt} -> true
      _ -> false
    end
  end

  defp publish_cancellation(state, _record, nil), do: state

  defp publish_cancellation(state, record, {run_id, status, revision}) do
    {request_id, previous} =
      case state.continuation_abort do
        %{run_id: ^run_id, request_id: id} = abort -> {id, abort[:payload]}
        _ -> {record["execution"]["request_id"], nil}
      end

    payload =
      case cancellation_accounting(record, run_id, status) do
        nil ->
          previous

        accounting ->
          partial = Map.merge(accounting, %{run_id: run_id, root_run_id: run_id})
          payload = cancellation_error(%RunError{reason: :cancelled, partial: partial})

          case previous do
            %{partial: old} ->
              %{
                previous
                | partial: Map.merge(old, Map.take(payload.partial, Map.keys(accounting)))
              }

            nil ->
              payload
          end
      end

    broadcast_c7_cancellation(
      state,
      %{run_id: run_id, request_id: request_id},
      status,
      revision,
      payload
    )
  end

  # The validated scope includes the admissions committed with model intents.
  # Progress sent by the worker can lag an in-flight request.
  defp observe_cancelled_admissions(%{current: nil} = state, _record), do: state

  defp observe_cancelled_admissions(%{current: current} = state, record) do
    frame = cancellation_frame(record, current.run_id)
    counts = ScopeLedger.counts(frame["scope"], current.run_id) || %{}
    update_in(state.current.progress, &Map.merge(&1, counts))
  end

  defp cancellation_accounting(record, run_id, status) do
    frame = cancellation_frame(record, run_id)

    with %{usage: usage} = accounting <- ScopeLedger.accounting(frame["scope"], run_id) do
      accounting =
        if status == "uncertain",
          do: Map.merge(accounting, UsageCoverage.incomplete(usage)),
          else: accounting

      Map.merge(accounting, %{
        run_step: frame["run_step"],
        model_request_id: frame["model_request_id"]
      })
    end
  end

  defp cancellation_frame(%{"execution" => %{"run_id" => run_id} = execution}, run_id),
    do: get_in(execution, ["progress", "runtime"])

  defp cancellation_frame(_, _), do: nil

  defp broadcast_c7_cancellation(state, request, status, revision, payload) do
    broadcast_cancellation(
      state,
      request,
      ExAgent.Continuation.stored_status(status),
      ExAgent.ServerPersistence.atomic(revision, nil),
      payload || Event.error_payload(:cancelled)
    )
  end

  defp broadcast_cancellation(state, request, status, persistence, payload) do
    broadcast(
      state,
      :server_request_cancelled,
      request,
      cancellation_payload(payload, status, persistence)
    )
  end

  defp cancellation_payload(payload, status, persistence) do
    Map.merge(payload, %{status: status, persistence: persistence})
  end

  defp cancellation_error(reason) do
    case Event.error_payload(reason) do
      %{partial: partial} = payload -> %{payload | partial: Map.delete(partial, :status)}
      payload -> payload
    end
  end

  defp load_state(nil, _),
    do: {:ok, %{history: [], usage: Usage.sum([]), revision: 0, absent: true}}

  defp load_state(store, id) do
    case Store.load_agent_snapshot(store, id) do
      {:ok, raw} ->
        with {:ok, snapshot} <- Snapshot.validate(raw, id), do: restore_snapshot(snapshot)

      {:error, :not_found} ->
        load_state(nil, id)

      {:error, _} = error ->
        error
    end
  end

  defp restore_snapshot(snapshot) do
    with {:ok, history} <- Snapshot.messages(snapshot) do
      {:ok,
       %{
         history: history,
         output_guarded: snapshot.output_guarded,
         accepted_rows: snapshot.accepted_rows,
         metadata: snapshot.metadata,
         usage: Snapshot.usage_struct(snapshot),
         revision: snapshot.revision
       }}
    end
  end

  defp restored_rows(restored, limit),
    do: AcceptedRows.trim(Map.get(restored, :accepted_rows) || [], limit)

  # The item is checked against this Server before any Store IO.
  defp own_item(_state, :run), do: :ok

  defp own_item(state, %module{id: id, namespace: namespace})
       when module in [ExAgent.Continuation.ApprovalRequest, ExAgent.Continuation.DeferredCall] do
    if id == state.agent_id and namespace == state.store.namespace,
      do: :ok,
      else: {:error, :stale_request}
  end

  defp own_item(_state, _), do: {:error, :stale_request}

  defp decide_approval(store, request, decision, opts) do
    ExAgent.Continuation.decide(store, request, decision, opts)
  rescue
    error in ArgumentError -> {:invalid, error}
  end

  defp administered(state, result, opts, event) do
    case result do
      {:ok, %{record: record, replayed: replayed} = reply} ->
        state = state_from_record(state, record)

        state =
          if replayed do
            state
          else
            {type, payload} = event.(record)

            request = %{
              run_id: record["execution"]["run_id"],
              request_id: record["execution"]["request_id"]
            }

            payload = Event.payload(type, Map.put(payload, :continuation, reply.continuation))
            state = broadcast(state, type, request, payload)

            case reply.receipt do
              %{"operation" => "supply_result", "state" => "cancelled", "revision" => revision} ->
                publish_cancellation(state, record, {request.run_id, "cancelled", revision})

              _ ->
                state
            end
          end

        reply =
          if opts[:diagnostics] == true, do: reply, else: Map.drop(reply, [:record, :receipt])

        {:reply, {:ok, reply}, drain(state)}

      other ->
        {:reply, other, drain(state)}
    end
  end

  defp decided_payload(_record, :run, decision),
    do: %{action: decision, approval_id: nil, call_ref: nil, tool: nil}

  defp decided_payload(record, request, decision) do
    execution = record["execution"]
    stored = get_in(execution, ["progress", "approvals", request.approval_id])

    action =
      case {decision, stored} do
        {:cancel, _} -> :cancel
        {_, %{"decision" => %{"action" => "approve", "args" => _}}} -> :edit
        {_, %{"decision" => %{"action" => "deny"}}} -> :deny
        _ -> :approve
      end

    %{
      action: action,
      approval_id: request.approval_id,
      call_ref: ToolEvidence.approval_call_ref(execution, stored),
      tool: stored["tool_name"]
    }
  end

  defp publish_run_event(state, current, event) do
    case server_event_element(event) do
      nil ->
        state

      {type, data} ->
        data =
          if type == :run_started, do: Map.put(data, :prompt, event.data[:prompt]), else: data

        lineage = Map.take(event, [:run_id, :root_run_id, :parent_run_id])
        broadcast(state, type, current, event_payload(event, type, data), lineage)
    end
  end

  # The Server settles the root separately, after confirming persistence.
  # Child outcomes become status-only events for observers of the run tree.
  defp server_event_element(%RunEvent{parent_run_id: parent, type: type, data: data})
       when is_binary(parent) and type in [:run_finished, :run_failed, :run_paused] do
    status =
      case type do
        :run_finished -> :succeeded
        :run_paused -> :paused
        :run_failed -> if(data[:reason] == :cancelled, do: :cancelled, else: :failed)
      end

    {:child_run_stopped, %{status: status}}
  end

  defp server_event_element(%RunEvent{type: :job_started, data: data}), do: {:job_started, data}
  defp server_event_element(event), do: RunEvent.element(event)

  defp event_payload(
         %RunEvent{type: :output_partial, data: %{payload: payload}},
         :output_partial,
         _
       ),
       do: payload

  defp event_payload(_, type, data), do: Event.payload(type, data)

  # Without a RunEvent's lineage, the run is its own root.
  defp broadcast(state, type, cur, payload, lineage \\ nil) do
    seq = state.seq + 1
    run_id = cur[:run_id]
    lineage = lineage || %{run_id: run_id, root_run_id: run_id, parent_run_id: nil}

    event =
      Event.new(
        type: type,
        seq: seq,
        emitter_id: state.emitter_id,
        source:
          if(
            type in [
              :server_request_queued,
              :server_stopped,
              :server_request_cancelled,
              :approval_decided,
              :deferred_result_supplied
            ],
            do: :server,
            else: :run
          ),
        agent_id: state.agent_id,
        run_id: lineage.run_id,
        root_run_id: lineage.root_run_id,
        parent_run_id: lineage.parent_run_id,
        namespace: state.namespace,
        request_id: cur.request_id,
        payload: draft_policy(state, type, payload),
        metadata: if(type == :server_stopped, do: %{}, else: state.metadata)
      )

    case PubSub.broadcast(state.pubsub, state.topic, event) do
      :ok -> :ok
      {:error, _} -> Logger.warning("exagent pubsub broadcast failed")
    end

    %{state | seq: seq}
    |> remember_draft(event)
    |> Buffer.push(event)
    |> notify_readers()
  end

  defp draft_policy(state, type, payload) when type in [:text_delta, :commentary_delta],
    do: Map.put(payload, :output_guarded?, state.output_guarded?)

  defp draft_policy(_state, _type, payload), do: payload

  defp remember_draft(
         %{event_buffer: buffer, current: %{run_id: id} = current} = state,
         %Event{
           type: type,
           run_id: id,
           root_run_id: id,
           parent_run_id: nil,
           payload: %{text: text} = payload
         }
       )
       when type in [:text_delta, :commentary_delta] and not is_nil(buffer) and is_binary(text) do
    if Draft.visible?(state.output_guarded?, payload) do
      field = if type == :text_delta, do: :draft, else: :commentary
      current = Map.update!(current, field, &Draft.append(&1, text))
      checked? = current.stream_checked? or payload[:stream_checked?] === true
      %{state | current: %{current | stream_checked?: checked?}}
    else
      state
    end
  end

  defp remember_draft(state, _event), do: state

  defp attach_reader(state, pid, :demand) do
    if Map.has_key?(state.event_readers, pid) do
      state
    else
      state = %{state | event_readers: Map.put(state.event_readers, pid, {nil, nil})}
      arm_reader(state, pid, state.seq > 0)
    end
  end

  defp attach_reader(state, _pid, :none), do: state

  defp drop_attachment(state, pid, attachments) do
    activity(%{
      state
      | attachments: attachments,
        event_waiters: MapSet.delete(state.event_waiters, pid),
        event_readers: Map.delete(state.event_readers, pid)
    })
  end

  # Track one outstanding notice and the last accepted {notice, seq} per
  # demand reader. No event pages are retained for acknowledgement.
  defp acknowledge_events(state, pid, notice, {:ok, emitter, seq}) do
    case state.event_readers[pid] do
      {_, {^notice, ^seq}} when emitter == state.emitter_id ->
        {:reply, :ok, state}

      {^notice, previous}
      when emitter == state.emitter_id and seq <= state.seq and
             (is_nil(previous) or seq >= elem(previous, 1)) ->
        readers = Map.put(state.event_readers, pid, {nil, {notice, seq}})
        {:reply, :ok, arm_reader(%{state | event_readers: readers}, pid, seq < state.seq)}

      {^notice, _} ->
        {:reply, {:error, {:cursor_expired, Buffer.head(state)}}, state}

      _ ->
        {:reply, {:error, :stale_notice}, state}
    end
  end

  defp arm_reader(state, pid, true),
    do: %{state | event_readers: notify_reader(pid, state.event_readers)}

  defp arm_reader(state, pid, false),
    do: %{state | event_waiters: MapSet.put(state.event_waiters, pid)}

  defp notify_readers(state) do
    readers = Enum.reduce(state.event_waiters, state.event_readers, &notify_reader/2)
    %{state | event_waiters: MapSet.new(), event_readers: readers}
  end

  defp notify_reader(pid, readers) do
    ref = make_ref()
    send(pid, {:exagent_events_ready, self(), ref})
    Map.update!(readers, pid, fn {nil, previous} -> {ref, previous} end)
  end

  @impl true
  def format_status(%{state: state} = status) do
    ExAgent.Runtime.format_status(status, %{
      status: state.status,
      history: {:redacted, length(state.history)},
      pending: :queue.len(state.pending),
      metadata: Map.keys(state.metadata)
    })
  end

  defp continuation_definition(_agent, nil), do: :ok

  defp continuation_definition(agent, config) do
    rules = ExAgent.Run.Capabilities.guardrails!(agent.capabilities)

    with :ok <- ExAgent.Tool.CodeMode.check_durable(agent, :agent),
         :ok <- ExAgent.Continuation.GuardrailEvidence.support(agent, rules, config),
         {:ok, _} <- ExAgent.Continuation.HandoffCatalog.bind(agent, config),
         do: :ok
  end

  defp request_id(opts) do
    opts[:request_id] ||
      if opts[:idempotency_key],
        do: Admission.request_id(opts[:idempotency_key]),
        else: generate_id("req_")
  end

  # Validated multimodal parts are flat maps. Keep their original keys and types in the queue.
  defp detach_prompt(parts) when is_list(parts) do
    Enum.map(parts, fn part ->
      Map.new(part, fn {key, value} -> {key, Retention.detach_binary(value)} end)
    end)
  end

  defp detach_prompt(%JobNotice{} = notice), do: Retention.detach_slices(notice)
  defp detach_prompt(prompt), do: Retention.detach_binary(prompt)

  defp validate_prompt(%JobNotice{follow_up: nil} = notice),
    do: if(JobNotice.valid?(notice), do: {:ok, notice}, else: {:error, :invalid_prompt})

  defp validate_prompt(%JobNotice{}), do: {:error, :invalid_prompt}

  defp validate_prompt(prompt), do: ExAgent.Message.Part.User.normalize_content(prompt)

  defp request_admission(state, {prompt, opts}, supplied_id) do
    with :ok <- approve_admission(state, opts),
         :ok <- admission(state, prompt, opts),
         {:ok, _} <- validate_prompt(prompt) do
      valid_request_id(supplied_id)
    end
  end

  defp valid_request_id(id) do
    if id in [nil, false] or ExAgent.Continuation.Record.text?(id),
      do: :ok,
      else: {:error, :invalid_request_id}
  end

  defp admission(state, prompt, opts) do
    history = Keyword.get(opts, :message_history) || state.history

    with :ok <- ExAgent.Retention.usage_error(state.usage),
         :ok <- size_limit({prompt, opts}, state.max_input_bytes, :input_too_large),
         do: size_limit(history, state.max_history_bytes, :history_too_large)
  end

  defp size_limit(value, limit, reason) do
    bytes = :erlang.external_size(value)
    if bytes <= limit, do: :ok, else: {:error, {reason, %{bytes: bytes, limit: limit}}}
  end

  defp resolve_model(%_{} = model), do: {:ok, model}
  defp resolve_model(spec), do: ExAgent.Model.resolve(spec)
end
