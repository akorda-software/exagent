defmodule ExAgent.Event do
  @moduledoc stability: :stable
  @moduledoc candidate_variants: [
               :approval_requested_permission_rule,
               :approval_requested_deferral_kind,
               :approval_requested_timer,
               :delegated_continuation_pause,
               :child_run_stopped,
               :job_started,
               :tool_call_program_step
             ]
  @moduledoc """
  Versioned, serializable event envelope — ExAgent's UI/runtime contract.

  **Stability — Stable.**

  `ExAgent.Event` is what LiveView, CLI frontends, channels, product logs and
  flow tests subscribe to. It is deliberately distinct from `:telemetry`, which
  stays the channel for technical observability (metrics, OTel, dashboards) and
  never carries content.

  Events flow through `ExAgent.PubSub`. A subscriber receives messages shaped as
  `{:exagent_event, %ExAgent.Event{}}`. Build scoped topics with
  `agent_topic(agent_id, namespace)` and `session_topic(session_id, namespace)`.
  The one-argument helpers produce `"exagent:agent:<agent_id>"` and
  `"exagent:session:<session_id>"` topics; a nil namespace preserves those topics.

  ## Envelope (version 2)

    * `version`     — envelope schema version, `2`.
    * `id`          — unique event id (`"evt_..."`).
    * `seq`         — monotonic within one emitter incarnation, not durable.
    * `emitter_id`  — identifies that incarnation; changes after a runtime restart.
    * `type`        — identifies the event. Built-in types are listed below.
    * `source`      — `:run`, `:server` or `:session`.
    * `occurred_at` — `DateTime.utc_now/0` at emission.
    * correlation   — `request_id`, `agent_id`, `session_id` and
                       `participant_id` (any may be `nil`).
    * lineage       — `run_id`, `parent_run_id` and `root_run_id` of the run
                       the event belongs to (`nil` outside a run).
    * `namespace`   — trusted application consumer scope; nil without one.
                      Logical conversation/participant IDs are local to it.
    * `payload`     — JSON-encodable map; its shape per type is `payload/2`.
    * `metadata`    — free-form, JSON-encodable map.

  A consumer ignores the types it does not know: new types are additive in
  3.x.

  ## Built-in event types by source

  `:run` — the elements of `ExAgent.run_stream/3` (see `payload/2`) and the
  terminals that correspond to its `{:result, _}` or `{:error, _}`:

      :run_started · :run_step_started · :text_delta · :commentary_delta · :thinking_delta
      :tool_call_delta · :output_partial · :model_response · :tool_call_started
      :tool_call_finished · :tool_data · :approval_requested
      :run_step_finished · :run_finished · :run_paused · :run_failed
      :guardrail_tripped · :context_compacted · :steering_applied · :run_handoff

  With `child_events: :all`, the elements of a child started with
  `ExAgent.run_child/4` arrive as Events of the same types whose
  `run_id`, `parent_run_id` and `root_run_id` are the child's.
  A Frame3 delegation also emits the child's start and observed stop when
  the root opts in.
  The Server adds candidate `:child_run_stopped` with its observed outcome
  and candidate `:job_started` for an acknowledged background submission.

  `:server`

      :server_request_queued · :server_request_cancelled · :server_stopped
      :approval_decided · :deferred_result_supplied

  Queued and cancelled turns, with or without an idempotency key, carry the
  reserved ID from the admission receipt in both `run_id` and `root_run_id`,
  even if they never start. Read the status from `payload.status` on
  `:server_request_cancelled`. It is `:cancelled_before_start` for a queued turn,
  `:cancelled` for a settled turn, or `:uncertain` when the C7 journal
  confirms a tool or callback still needs reconciliation. An active turn's
  `payload.partial` carries accounting and omits the status. For a confirmed
  C7 cancellation, its counts and coverage come from the turn's journal.

  A confirmed C7 cancellation carries the journal revision, or the
  admission receipt revision for a queued turn. A queued cancellation without
  a live key is process-local. During shutdown the owner can drop a turn
  with `payload.persistence.status: :unconfirmed` if its cancellation lacks
  a Store receipt.

  `:session`

      :session_started · :session_paused · :session_resumed · :session_done · :session_closed
      :participant_joined · :participant_left
      :session_turn_changed · :shared_state_updated

  `:run_finished` and `:run_paused` carry `result_payload/1`, which keeps
  `new_messages` but neither the whole history (`messages`) nor `steps`: read
  the conversation with `ExAgent.Server.history/1`. For tool outputs and
  prompted unions, the `:run_finished` payload includes the selected branch
  in `:output_name`. This field survives `strip_content/1`. `:run_failed` and
  `:server_request_cancelled` carry `error_payload/1`. All terminals carry
  `payload.persistence`.

  `:session_done` reports that the turn policy is exhausted. The Session process
  stays alive. Read `payload.persistence` for the checkpoint status at that revision.

  On Session events, `participant_id` identifies the member who joined, left
  or updated shared state. On `:session_turn_changed` it identifies the member
  receiving the turn. These events also carry the same ID in the payload.
  Session lifecycle events leave the envelope field `nil`.

  ## Content

  Events are the application's UI channel, inside its trust boundary, so they
  carry content: prompts, deltas, model responses, tool arguments and results,
  and outputs. `strip_content/1` sets every content field to `nil` before an
  event leaves for logs or external buses, empties the envelope metadata and
  replaces each error `reason` with its bounded `diagnostic`.

  Tool observations carry `:tool`, a declared name or `"unknown_tool"`, and
  `:call_ref`, an opaque reference to the invocation in its model request.
  A preview without a name has `tool: nil`. Raw model names and provider call
  IDs can occur inside content fields such as `:response` and `:new_messages`.

  ## Cursor

  `cursor/1` is `"emitter_id:seq"` when an emitter is present. `ExAgent.Server.events_since/2` replays the
  events after a cursor from the Server's bounded buffer, and `after?/2`
  discards live events already seen. A cursor of another emitter (a restart)
  or one the buffer no longer covers is expired: read the persisted state
  again, which is never lost.
  """

  @fields [
    :version,
    :emitter_id,
    :namespace,
    :id,
    :seq,
    :type,
    :source,
    :occurred_at,
    :run_id,
    :parent_run_id,
    :root_run_id,
    :request_id,
    :agent_id,
    :session_id,
    :participant_id,
    :payload,
    :metadata
  ]
  @derive {Jason.Encoder, only: @fields}

  @enforce_keys [:id, :seq, :type, :occurred_at]
  defstruct version: 2,
            namespace: nil,
            emitter_id: nil,
            id: nil,
            seq: nil,
            type: nil,
            source: nil,
            occurred_at: nil,
            run_id: nil,
            parent_run_id: nil,
            root_run_id: nil,
            request_id: nil,
            agent_id: nil,
            session_id: nil,
            participant_id: nil,
            payload: %{},
            metadata: %{}

  @type source :: :run | :server | :session
  @type cursor :: String.t()
  @type t :: %__MODULE__{
          version: pos_integer(),
          namespace: String.t() | nil,
          emitter_id: String.t() | nil,
          id: String.t(),
          seq: non_neg_integer(),
          type: atom(),
          source: source() | nil,
          occurred_at: DateTime.t(),
          run_id: String.t() | nil,
          parent_run_id: String.t() | nil,
          root_run_id: String.t() | nil,
          request_id: String.t() | nil,
          agent_id: String.t() | nil,
          session_id: String.t() | nil,
          participant_id: ExAgent.Session.TurnPolicy.id() | nil,
          payload: map(),
          metadata: map()
        }

  @doc """
  Build a new event, filling `id`/`occurred_at`/`version` defaults.

  `:type` and `:seq` are required (enforced); everything else is optional with
  sensible defaults. `payload`/`metadata` default to empty maps.
  """
  @spec new(keyword()) :: t()
  def new(opts) do
    opts =
      opts
      |> ExAgent.Options.validate!("Event", @fields, [:type, :seq])
      |> Keyword.put_new_lazy(:id, &generate_id/0)
      |> Keyword.put_new_lazy(:occurred_at, &DateTime.utc_now/0)

    event = struct!(__MODULE__, opts)
    check!(event.version == 2, :version, "2")
    check!(is_integer(event.seq) and event.seq >= 0, :seq, "a non-negative integer")

    check!(
      is_atom(event.type) and event.type not in [nil, true, false],
      :type,
      "an event type atom"
    )

    check!(
      event.source in [nil, :run, :server, :session],
      :source,
      "nil, :run, :server or :session"
    )

    check!(is_struct(event.occurred_at, DateTime), :occurred_at, "a DateTime")
    check!(text?(event.id) and event.id != "", :id, "a nonempty UTF-8 string")

    for key <- [
          :namespace,
          :run_id,
          :root_run_id,
          :parent_run_id,
          :agent_id,
          :request_id,
          :session_id
        ] do
      value = Map.fetch!(event, key)
      check!(is_nil(value) or text?(value), key, "nil or a UTF-8 string")
    end

    check!(
      is_nil(event.emitter_id) or
        (text?(event.emitter_id) and event.emitter_id != "" and byte_size(cursor(event)) <= 600),
      :emitter_id,
      "nil or a nonempty emitter with a cursor up to 600 bytes"
    )

    check!(is_non_struct_map(event.payload), :payload, "a map")
    check!(is_map(event.metadata), :metadata, "a map")

    event
  end

  defp text?(value), do: is_binary(value) and String.valid?(value)
  defp check!(valid, key, expected), do: ExAgent.Options.check!(valid, "Event", key, expected)

  @doc """
  The event's position, `"emitter_id:seq"`.

  Pass it to `ExAgent.Server.events_since/2` and `after?/2`. It identifies an
  emitter incarnation, not a durable log offset.
  An event created without an emitter has no replay position and returns `nil`.
  """
  @spec cursor(t()) :: cursor() | nil
  def cursor(%__MODULE__{emitter_id: nil}), do: nil

  def cursor(%__MODULE__{emitter_id: emitter, seq: seq})
      when is_binary(emitter) and is_integer(seq) and seq >= 0,
      do: emitter <> ":" <> Integer.to_string(seq)

  @doc """
  Whether `event` is not covered by `cursor`, so a consumer that has seen
  everything up to `cursor` has not seen it yet.

  It is `false` only for an event of the cursor's emitter with a `seq` at or
  below the cursor's. An event of another emitter (a new incarnation after a
  restart) or a `nil` cursor gives `true`. A malformed cursor raises
  `ArgumentError`.
  """
  @spec after?(t(), cursor() | nil) :: boolean()
  def after?(%__MODULE__{}, nil), do: true

  def after?(%__MODULE__{emitter_id: emitter, seq: seq}, cursor) do
    case parse_cursor(cursor) do
      {:ok, ^emitter, last} -> seq > last
      {:ok, _other, _} -> true
      :error -> raise ArgumentError, "invalid event cursor"
    end
  end

  @doc false
  def parse_cursor(cursor) when is_binary(cursor) and byte_size(cursor) <= 600 do
    with [emitter, seq] <- :binary.split(cursor, ":", [:global]) |> split_last(),
         true <- emitter != "",
         {seq, ""} when seq >= 0 <- Integer.parse(seq) do
      {:ok, emitter, seq}
    else
      _ -> :error
    end
  end

  def parse_cursor(_), do: :error

  defp split_last([_]), do: :error
  defp split_last(parts), do: [Enum.join(Enum.drop(parts, -1), ":"), List.last(parts)]

  @doc """
  The JSON payload of a run event from its stream data.

  `data` is the second element of an `ExAgent.run_stream/3` element
  `{type, data}`; Server and Session use the same projection inside their
  `%Event{}`. One clause per type:

  | `type` | payload | content |
  |---|---|---|
  | `:run_started` | `run_id root_run_id parent_run_id attempt_id prompt` | `prompt` |
  | `:run_step_started` | `step` | — |
  | `:steering_applied` | `step correction_id` | — |
  | `:run_handoff` | `step from to call_ref` | — |
  | `:guardrail_tripped` | `step name stage` | — |
  | `:context_compacted` | `step reason estimated_tokens_saved` | — |
  | `:text_delta`, `:commentary_delta`, `:thinking_delta` | `step text` | `text` |
  | `:tool_call_delta` | `step index tool fragment` | `fragment` |
  | `:output_partial` | `step output` | `output` |
  | `:model_response` | `step response` (`ExAgent.Message.to_json/1` of the effective response) | `response` |
  | `:tool_call_started` | `step tool call_ref args args_source` | `args` |
  | `:tool_call_finished` | `step tool call_ref status content content_withheld usage duration_ms duration_measured` | `content` |
  | `:tool_data` | `step call_ref tool part_id name data transient` | `data` |
  | `:approval_requested` | `continuation pending` (item identifiers, optional candidate `permission_rule` and `deferral_kind` of `:input`, `:external` or `:timer`. Timers carry `:wake_at` in UTC milliseconds. Delegated Frame3 items carry the candidate `delegation_path`.) | — |
  | `:approval_decided` | `action approval_id call_ref tool continuation` and candidate `delegation_path` for a delegated request | — |
  | `:deferred_result_supplied` | `deferral_id call_ref tool status continuation` and candidate `delegation_path` for a delegated call | — |
  | `:run_step_finished` | `step outcome` | — |
  | `:child_run_stopped` (candidate) | `status` (`:succeeded`, `:failed`, `:cancelled` or `:paused`) | — |
  | `:job_started` (candidate) | `job_id tool` | — |

  Nested `Tool.CodeMode` calls add the candidate payload keys
  `program_call_ref`, `program_step` (one-based) and `effect` (`:read` or
  `:write`) to tool start and finish events. These keys survive content stripping.

  The stream's `:run_started` data has no `prompt`; the Server adds the prompt
  of the run it starts. For job activity this is a map with type
  `"job_notice"`, job ID, terminal status and tool name. A value that cannot be projected to JSON becomes
  `%{serialization_error: true}`.
  Server `:text_delta` and `:commentary_delta` events carry
  `payload.output_guarded?` sampled at publication. A delta released by a
  stream guard also carries `payload.stream_checked?: true`. A browser-facing
  replay can show those reviewed drafts while final delivery is gated.
  """
  @spec payload(atom(), map()) :: map()
  def payload(:run_started, %{prompt: %ExAgent.Message.Part.JobNotice{} = notice} = data) do
    prompt = notice |> ExAgent.Message.Part.JobNotice.metadata() |> Map.put(:type, "job_notice")
    payload(:run_started, %{data | prompt: prompt})
  end

  def payload(:run_started, data) do
    data
    |> Map.take([:run_id, :root_run_id, :parent_run_id, :attempt_id])
    |> Map.put(:prompt, json_value(Map.get(data, :prompt)))
  end

  def payload(:run_step_started, data), do: Map.take(data, [:step])

  def payload(type, data) when type in [:child_run_stopped, :job_started],
    do: ExAgent.Event.Export.payload(type, data)

  def payload(:steering_applied, data), do: Map.take(data, [:step, :correction_id])

  def payload(:run_handoff, data), do: ExAgent.Event.Export.payload(:run_handoff, data)

  def payload(:guardrail_tripped, data), do: Map.take(data, [:name, :stage, :step])

  def payload(:context_compacted, data),
    do: Map.take(data, [:reason, :estimated_tokens_saved, :step])

  def payload(type, data) when type in [:text_delta, :commentary_delta] do
    payload = Map.take(data, [:step, :text])

    if data[:stream_checked?] === true,
      do: Map.put(payload, :stream_checked?, true),
      else: payload
  end

  def payload(:thinking_delta, data), do: Map.take(data, [:step, :text])

  def payload(:tool_call_delta, data), do: Map.take(data, [:step, :index, :tool, :fragment])

  def payload(:output_partial, %{step: step, output: output}) do
    %{step: step, output: preview_value(output)}
  end

  def payload(:model_response, %{response: response} = data),
    do: %{step: data[:step], response: response_value(response)}

  def payload(:tool_call_started, %{call: call} = data) do
    data
    |> Map.take([:tool, :call_ref, :program_call_ref, :program_step, :effect])
    |> Map.merge(%{
      step: data[:step],
      args: json_value(call.args),
      args_source: Map.get(data, :args_source, :model)
    })
  end

  def payload(:tool_call_finished, %{return: part} = data) do
    data
    |> Map.take([:tool, :call_ref, :program_call_ref, :program_step, :effect])
    |> Map.merge(%{
      step: data[:step],
      status: part.status,
      content: json_value(ExAgent.Tool.Content.preview(part.content)),
      content_withheld: Map.get(part, :content_withheld, false),
      usage: usage_value(Map.get(part, :usage)),
      duration_ms: data[:duration_ms],
      duration_measured: data[:duration_measured]
    })
  end

  def payload(:tool_data, data),
    do: Map.take(data, [:step, :call_ref, :tool, :part_id, :name, :data, :transient])

  def payload(:approval_requested, data),
    do: %{
      continuation: continuation_reference(data[:continuation]),
      pending:
        Enum.map(
          Map.get(data, :pending, []),
          fn item ->
            fields = [:kind, :id, :run_id, :call_ref, :tool, :delegation_path]

            cond do
              item[:kind] == :deferred and item[:deferral_kind] == :timer and
                  ExAgent.Continuation.Record.timestamp?(item[:wake_at]) ->
                Map.take(item, [:deferral_kind, :wake_at | fields])

              item[:kind] == :deferred and item[:deferral_kind] in [:input, :external] ->
                Map.take(item, [:deferral_kind | fields])

              ExAgent.Permissions.rule_ref?(item[:permission_rule]) ->
                Map.take(item, [:permission_rule | fields])

              true ->
                Map.take(item, fields)
            end
          end
        )
    }

  def payload(:approval_decided, data),
    do:
      data
      |> Map.take([:action, :approval_id, :call_ref, :tool, :delegation_path])
      |> Map.put(:continuation, continuation_reference(data[:continuation]))

  def payload(:deferred_result_supplied, data),
    do:
      data
      |> Map.take([:deferral_id, :call_ref, :tool, :status, :delegation_path])
      |> Map.put(:continuation, continuation_reference(data[:continuation]))

  def payload(:run_step_finished, data), do: Map.take(data, [:step, :outcome])

  @doc """
  The event with every content field set to `nil`, for logs or buses outside
  the application's trust boundary.

  Content is the `content` column of `payload/2`, plus `output`,
  `output_text`, `new_messages`, `pending_response` and `citations` of terminal results
  (also the partial result of an error). Every error `reason`, including the
  nested outcome error and `persistence.error`, is replaced by its bounded
  `diagnostic`: the UI projection in `reason` can keep application strings.
  Each event type exports only its defined fields, for atom or string payload
  keys. Tool fields from older events lacking the projected `:tool` and
  `:call_ref` are omitted. A finished terminal keeps its validated output
  branch name. Terminal and partial usage keep only qualified counters and known
  numeric detail dimensions. An unknown type loses its whole payload.
  Participant IDs export as numbers or UTF-8 strings. Other values become
  `nil`. The timestamp exports in UTC. Envelope metadata defaults to an
  empty map for every type. Pass `metadata_keys: [:region, "release"]` to
  export those top-level keys. Atom and string keys match exactly, and each
  selected value is exported in full.
  """
  @spec strip_content(t(), [{:metadata_keys, [atom() | String.t()]}]) :: t()
  def strip_content(%__MODULE__{} = event, opts \\ []) do
    opts = ExAgent.Options.validate!(opts, "Event.strip_content", metadata_keys: [])
    keys = opts[:metadata_keys]

    ExAgent.Options.check!(
      metadata_keys?(keys),
      "Event.strip_content",
      :metadata_keys,
      "a list of atom or string keys"
    )

    # A caller can construct an Event struct without going through new/1.
    event
    |> Map.take(@fields)
    |> Map.put(:participant_id, ExAgent.Event.Export.participant_id(event.participant_id))
    |> Map.update!(:occurred_at, &export_timestamp/1)
    |> Map.put(:payload, ExAgent.Event.Export.payload(event.type, event.payload))
    |> Map.put(:metadata, Map.take(event.metadata, keys))
    |> Map.to_list()
    |> new()
  end

  # Preserve the instant and fractional precision, without carrying private
  # zone labels or extra fields of a host-built DateTime out of the process.
  defp export_timestamp(%DateTime{} = time) do
    {:ok, utc, 0} = time |> DateTime.to_iso8601(:extended, 0) |> DateTime.from_iso8601()
    utc
  end

  defp export_timestamp(_), do: raise(ArgumentError, "expected a DateTime event timestamp")

  defp metadata_keys?([]), do: true
  defp metadata_keys?([key | rest]) when is_atom(key) or is_binary(key), do: metadata_keys?(rest)
  defp metadata_keys?(_), do: false

  @doc "Recommended PubSub topic for an agent (`\"exagent:agent:<id>\"`)."
  @spec agent_topic(String.t() | nil) :: String.t()
  def agent_topic(nil), do: "exagent:agent"
  def agent_topic(agent_id), do: "exagent:agent:#{agent_id}"

  @doc "Agent topic scoped by a trusted application namespace; nil preserves the legacy topic."
  def agent_topic(agent_id, namespace), do: scoped_topic(:agent, agent_id, namespace)

  @doc "Recommended PubSub topic for a session (`\"exagent:session:<id>\"`)."
  @spec session_topic(String.t() | nil) :: String.t()
  def session_topic(nil), do: "exagent:session"
  def session_topic(session_id), do: "exagent:session:#{session_id}"

  @doc "Session topic scoped by a trusted application namespace; nil preserves the legacy topic."
  def session_topic(session_id, namespace), do: scoped_topic(:session, session_id, namespace)

  defp scoped_topic(kind, id, namespace) do
    case ExAgent.RuntimeIdentity.key(namespace, kind, id) do
      {:ok, key} -> "exagent:#{kind}:#{key}"
      {:error, reason} -> raise ArgumentError, "invalid topic identity: #{reason}"
    end
  end

  @doc """
  JSON projection of a result for a terminal event.

  It keeps `new_messages` (the run's own messages) and drops the whole history
  and the live model: read the conversation with `ExAgent.Server.history/1`.
  Accepted structured output uses declared Jason encoders, including on nested
  values, with Ecto's embedded field projection as a fallback. The encoded
  value uses the run's payload byte limit. If projection fails, `:output` is
  `%{serialization_error: true}` and `:output_text` is `nil`.
  Each message, pending response or usage field that fails conversion is `nil`.
  Tool outputs and prompted unions carry the optional `:output_name` of the
  selected branch.
  The optional `citations` array follows `ExAgent.Result.citations/1` for the
  accepted output. Its source data belongs inside the application's trust boundary.
  The original result remains available to the caller.
  """
  def result_payload(result) when is_map(result) do
    output = Map.get(result, :output)
    projected = result_output_value(output, result)

    %{
      output: projected,
      output_kind: if(is_binary(output), do: :text, else: :structured),
      output_text: if(is_binary(output) and is_binary(projected), do: projected),
      new_messages: messages_value(Map.get(result, :new_messages, [])),
      pending_response: response_value(Map.get(result, :pending_response)),
      usage: usage_value(Map.get(result, :usage)),
      run_id: Map.get(result, :run_id),
      status: Map.get(result, :status),
      usage_status: Map.get(result, :usage_status),
      run_step: Map.get(result, :run_step)
    }
    |> Map.merge(result_metadata(result))
    |> continuation_payload(result)
    |> retention_payload(result)
    |> citation_payload(ExAgent.Result.citations(result))
  end

  defp citation_payload(payload, []), do: payload

  defp citation_payload(payload, citations),
    do: Map.put(payload, :citations, json_value(citations))

  defp retention_payload(payload, %{
         retention: %{version: 1, measurement: :erlang_external_term} = retention
       }) do
    keys = [
      :data_bytes,
      :history_bytes,
      :max_history_bytes,
      :max_payload_bytes,
      :control_reserve_bytes
    ]

    if Enum.all?(keys, &(is_integer(retention[&1]) and retention[&1] >= 0)),
      do: Map.put(payload, :retention, Map.take(retention, [:version, :measurement | keys])),
      else: payload
  end

  defp retention_payload(payload, _), do: payload

  @doc false
  def continuation_reference(ref) when is_map(ref) do
    required = [:id, :record_id, :run_id]

    if ref[:version] == 1 and is_integer(ref[:revision]) and ref.revision > 0 and
         Enum.all?(required, &ExAgent.Continuation.Record.text?(ref[&1])) and
         (is_nil(ref[:attempt_id]) or ExAgent.Continuation.Record.text?(ref[:attempt_id])) do
      Map.take(ref, [:version, :id, :record_id, :run_id, :revision, :attempt_id])
    end
  end

  def continuation_reference(_), do: nil

  defp continuation_payload(payload, result) do
    case continuation_reference(result[:continuation]) do
      nil -> payload
      ref -> Map.put(payload, :continuation, ref)
    end
  end

  # Explicit C4 scalar allowlist: scope/model and arbitrary runtime terms stay out.
  defp result_metadata(result) do
    Enum.reduce(
      [
        :root_run_id,
        :parent_run_id,
        :model_request_id,
        :attempt_id,
        :handoff_target,
        :output_mode,
        :output_name,
        :request_count,
        :tool_calls,
        :cost_cents,
        :cost_status
      ],
      %{},
      fn key, acc ->
        case Map.fetch(result, key) do
          {:ok, value} ->
            if valid_result_metadata?(key, value), do: Map.put(acc, key, value), else: acc

          :error ->
            acc
        end
      end
    )
  end

  defp valid_result_metadata?(:root_run_id, value), do: is_binary(value)
  defp valid_result_metadata?(:attempt_id, value), do: is_binary(value)
  defp valid_result_metadata?(:handoff_target, value), do: ExAgent.Handoff.id?(value)

  defp valid_result_metadata?(:output_mode, value),
    do: value in [:text, :tool, :native, :prompted]

  defp valid_result_metadata?(:output_name, value), do: ExAgent.Output.tool_name?(value)

  defp valid_result_metadata?(key, value)
       when key in [:parent_run_id, :model_request_id],
       do: is_binary(value) or is_nil(value)

  defp valid_result_metadata?(key, value) when key in [:request_count, :tool_calls],
    do: is_integer(value) and value >= 0

  defp valid_result_metadata?(:cost_cents, value),
    do: is_nil(value) or (is_number(value) and value >= 0)

  defp valid_result_metadata?(:cost_status, value), do: value in [:known, :unknown]

  @doc """
  Structural error projection, never a dump of live runtime structs.

  `reason` is the UI projection: it keeps safe categories and application
  strings. `strip_content/1` replaces it with the bounded `diagnostic`.
  This includes the error `:type`, the `:provider` and HTTP `:status` of
  a request error, or the `:version` of a required Store migration.
  """
  def error_payload(%ExAgent.CheckpointError{} = error) do
    %{
      type: :checkpoint,
      operation: error.operation,
      reason: reason_payload(error.reason),
      diagnostic: ExAgent.ErrorProjection.diagnostic(error.reason),
      revision: error.revision,
      result: outcome_payload(error.result)
    }
  end

  def error_payload(%{__struct__: ExAgent.RunError, reason: reason, partial: partial}),
    do: %{
      type: :run,
      reason: reason_payload(reason),
      diagnostic: ExAgent.ErrorProjection.diagnostic(reason),
      partial: result_payload(partial)
    }

  def error_payload(reason),
    do: %{
      type: :runtime,
      reason: reason_payload(reason),
      diagnostic: ExAgent.ErrorProjection.diagnostic(reason)
    }

  defp outcome_payload({:ok, result}) when is_map(result),
    do: %{status: :ok, result: result_payload(result)}

  defp outcome_payload({:error, reason}), do: %{status: :error, error: error_payload(reason)}
  defp outcome_payload(_), do: %{status: :applied}

  defp reason_payload(reason), do: ExAgent.ErrorProjection.reason(reason)

  defp messages_value(messages) do
    messages
    |> Enum.map(fn
      %ExAgent.Message.Request{} = request ->
        parts =
          Enum.map(request.parts, fn
            %ExAgent.Message.Part.ToolReturn{} = part ->
              %{part | content: ExAgent.Tool.Content.preview(part.content)}

            part ->
              part
          end)

        %{request | parts: parts}

      other ->
        other
    end)
    |> ExAgent.Message.to_json()
    |> Jason.decode!()
  catch
    _, _ -> nil
  end

  defp response_value(nil), do: nil

  defp response_value(response) do
    case messages_value([response]) do
      [data] -> data
      _ -> nil
    end
  end

  defp usage_value(nil), do: nil

  defp usage_value(usage) do
    ExAgent.SnapshotData.usage_map(usage)
  catch
    _, _ -> nil
  end

  defp result_output_value(output, %{status: :succeeded} = result) when not is_binary(output) do
    case ExAgent.OutputSchema.Projection.project(output, result) do
      {:ok, value, _} -> value
      :error -> %{serialization_error: true}
    end
  end

  defp result_output_value(output, _), do: json_value(output)

  defp preview_value(output) do
    output |> ExAgent.OutputSchema.Adapter.preview_dump() |> json_value()
  catch
    _, _ -> %{serialization_error: true}
  end

  @doc false
  def preview_payload(step, output, limit) do
    value = ExAgent.OutputSchema.Adapter.preview_dump(output)

    with {:ok, %{"output" => published}} <- bounded_json(%{step: step, output: value}, limit) do
      {:ok, %{step: step, output: published}}
    else
      _ -> :omit
    end
  catch
    _, _ -> :omit
  end

  defp bounded_json(value, limit) do
    # Reserve space for Decimal expansion in Jason's normal notation.
    decimal_budget(value, limit)

    with {:ok, encoded} <- Jason.encode_to_iodata(value),
         true <- IO.iodata_length(encoded) <= limit do
      encoded |> IO.iodata_to_binary() |> Jason.decode(strings: :copy)
    end
  end

  defp decimal_budget(%{__struct__: Decimal, exp: exp}, left) when abs(exp) > left,
    do: throw(:omit)

  defp decimal_budget(%{__struct__: Decimal, exp: exp}, left), do: left - abs(exp)

  defp decimal_budget(map, left) when is_map(map),
    do: :maps.fold(fn _, value, budget -> decimal_budget(value, budget) end, left, map)

  defp decimal_budget(list, left) when is_list(list),
    do: Enum.reduce(list, left, &decimal_budget/2)

  defp decimal_budget(_, left), do: left

  defp json_value(value) do
    ExAgent.SnapshotData.json(value)
  catch
    _, _ -> %{serialization_error: true}
  end

  @doc false
  def generate_id do
    "evt_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end
end
