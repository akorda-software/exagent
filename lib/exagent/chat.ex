defmodule ExAgent.Chat do
  @moduledoc stability: :stable,
             candidate_fields: [:activities],
             internal_fields: [:answer_draft, :commentary_draft]
  @moduledoc """
  Pure view state for one authorized `ExAgent.Server` conversation.

  **Stability — Stable.**

  Start with `new/2` and apply a `Server.history_page/2` with
  `projection: :chat`. Request `include_draft: true` to restore eligible
  drafts. Reduce ordered replay batches from the page's cursor. On an expired
  cursor or a root terminal, apply a fresh page to refresh the accepted
  transcript. Read turns, pending reviews and deferrals from the same owner
  and pass them to `put_controls/4`. Deferrals expose identifiers, kind, the
  timer wake time and the candidate Frame3 delegation path when present.
  Read the corresponding item with
  `ExAgent.Server.pending/1` after authorizing the viewer to present a form
  or supply a result.

  For example, after resolving an authorized owner:

      chat = ExAgent.Chat.new(namespace, conversation_id)
      {:ok, page} = ExAgent.Server.history_page(owner, projection: :chat, include_draft: true)
      {chat, {:reset, rows}} = ExAgent.Chat.apply_page(chat, page)
      {:ok, batch} = ExAgent.Server.events_since(owner, chat.cursor)
      chat = ExAgent.Chat.reduce(chat, batch)
      answer = ExAgent.Chat.draft(chat)

  Row updates can be applied directly to a UI stream. They carry stable history
  offsets within the current revision. The candidate `:activities` field holds
  up to 256 status records from the current owner for the most recent root
  attempt, with identifiers for delegated runs and background jobs. Entries
  are newest first by activity event. An open child without a known outcome
  becomes `:unknown` when the root attempt ends. Activity resets on a new
  attempt and is included in chat history pages. The caller owns
  authorization, subscriptions and batch acknowledgements. Read provisional
  text with `draft/2`. Its accumulators are internal.

  When a root turn fails, `failure` holds its run ID and public diagnostic.
  An idle owner with a failed last turn projects as `:failed`. An owner that
  needs recovery still projects as `:blocked`. The next turn clears the
  failure, and history pages restore it for the lifetime of the same owner.

  Transcript rows come from history pages. A newly admitted prompt enters
  the transcript when the owner commits its turn history. To show it
  immediately, keep the submitted prompt in the client under its admitted
  run ID and reconcile it with the terminal history update. The turn controls
  contain IDs and status.
  """

  alias ExAgent.{Event, Options, RuntimeIdentity, Server}
  alias ExAgent.Chat.Activity
  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall}
  alias ExAgent.Server.Draft

  @terminal_events [:run_finished, :run_paused, :run_failed, :server_request_cancelled]
  @turn_events [:server_request_queued, :run_started]
  @review_events [:approval_requested, :approval_decided, :deferred_result_supplied]

  @enforce_keys [:namespace, :agent_id]
  defstruct [
    :namespace,
    :agent_id,
    :emitter_id,
    :cursor,
    :head,
    :before,
    :active_run_id,
    :blocked,
    :cancellation,
    :failure,
    status: :unavailable,
    guarded?: true,
    turns: [],
    approvals: [],
    deferrals: [],
    activities: [],
    answer_draft: %Draft{},
    commentary_draft: %Draft{}
  ]

  @typedoc candidate_variants: [:scheduled_follow_up]
  @type row :: %{id: non_neg_integer(), kind: :message | :activity, text: String.t()}
  @type row_update :: {:reset | :append | :prepend, [row()]}
  @type blockage :: :lease | :checkpoint | :recovery | nil
  @type cancellation :: :cancelled_before_start | :cancelled | :uncertain | :unconfirmed
  @type failure :: %{run_id: String.t(), error: map()}
  @typedoc stability: :candidate
  @type activity ::
          %{
            kind: :child_run,
            id: String.t(),
            parent_run_id: String.t(),
            status: :running | :succeeded | :failed | :cancelled | :paused | :unknown
          }
          | %{
              kind: :job,
              id: String.t(),
              tool: String.t() | nil,
              status: :running | :succeeded | :failed | :cancelled | :timeout | :expired | :denied
            }
  @typedoc candidate_fields: [:call_ref, :wake_at, :delegation_path],
           candidate_variants: [:input, :timer]
  @type deferral :: %{
          required(:id) => String.t(),
          required(:call_ref) => String.t() | nil,
          required(:tool) => String.t(),
          required(:kind) => :external | :input | :timer,
          optional(:delegation_path) => ExAgent.Continuation.delegation_path(),
          optional(:wake_at) => non_neg_integer()
        }
  @type t :: %__MODULE__{
          namespace: String.t() | nil,
          agent_id: String.t(),
          emitter_id: String.t() | nil,
          cursor: Event.cursor() | nil,
          head: {reference(), non_neg_integer()} | nil,
          before: {reference(), non_neg_integer()} | nil,
          active_run_id: String.t() | nil,
          blocked: blockage(),
          cancellation: %{run_id: String.t(), status: cancellation()} | nil,
          failure: failure() | nil,
          status:
            :idle
            | :running
            | :paused
            | :failed
            | :blocked
            | :reset_required
            | :superseded
            | :unavailable,
          guarded?: boolean(),
          turns: [Server.turn()],
          approvals: [ApprovalRequest.t()],
          deferrals: [deferral()],
          activities: [activity()],
          answer_draft: struct() | :omitted,
          commentary_draft: struct() | :omitted
        }

  @doc "Initialize an empty view for the Server's trusted namespace and agent ID."
  @spec new(String.t() | nil, String.t()) :: t()
  def new(namespace, agent_id) do
    case RuntimeIdentity.validate(namespace, agent_id) do
      :ok ->
        %__MODULE__{namespace: namespace, agent_id: agent_id}

      {:error, :invalid_namespace} ->
        Options.invalid!("Chat.new", :namespace, "nil or a nonempty UTF-8 string")

      {:error, _} ->
        Options.invalid!("Chat.new", :agent_id, "a UTF-8 Server identity")
    end
  end

  @doc """
  Apply an authorized chat history page. Latest pages return a reset or append.
  With `projection: :chat`, a latest page restores the transcript, cursors
  and active root run ID so later events for that run can update the view.
  With `include_draft: false` (the default), both drafts start empty and
  accumulate eligible deltas replayed after the page's cursor.
  With `include_draft: true`, the page also restores any eligible answer
  and commentary drafts up to that cursor and reports whether a checkpoint
  is pending.

  Older pages return a prepend in chronological order and leave the active
  view and event cursor at the latest position.
  """
  @spec apply_page(t(), map(), :latest | :older) :: {t(), row_update()}
  def apply_page(chat, page, mode \\ :latest)

  def apply_page(%__MODULE__{head: {revision, _}} = chat, %{revision: revision} = page, :older),
    do: {%{chat | before: page.before}, {:prepend, rows(page)}}

  def apply_page(%__MODULE__{} = chat, page, :latest) do
    {before, update} =
      case chat.head do
        {revision, count} when revision == page.revision and page.start <= count ->
          {chat.before, {:append, Enum.filter(rows(page), &(&1.id >= count))}}

        _ ->
          {page.before, {:reset, rows(page)}}
      end

    failure = page[:failure]

    chat = %{
      chat
      | emitter_id: page.emitter_id,
        cursor: page.event_cursor,
        head: page.head,
        before: before,
        active_run_id: page[:active_run_id],
        guarded?: page.output_guarded?,
        status: if(page.status == :idle and failure != nil, do: :failed, else: page.status),
        blocked: blockage(chat, page),
        cancellation: if(chat.emitter_id == page.emitter_id, do: chat.cancellation),
        failure: failure,
        activities: page_activities(chat, page),
        answer_draft: restore_draft(page, :draft),
        commentary_draft: restore_draft(page, :commentary)
    }

    {chat, update}
  end

  @doc "Update turns, approvals, deferral summaries and the current blockage from owner reads."
  @spec put_controls(t(), [Server.turn()], [term()], blockage()) :: t()
  def put_controls(%__MODULE__{} = chat, turns, pending, blocked) do
    {approvals, deferrals} =
      Enum.reduce(pending, {[], []}, fn
        %ApprovalRequest{id: id, namespace: namespace} = request, {approvals, deferrals}
        when id == chat.agent_id and namespace == chat.namespace ->
          {[request | approvals], deferrals}

        %DeferredCall{id: id, namespace: namespace} = call, {approvals, deferrals}
        when id == chat.agent_id and namespace == chat.namespace ->
          summary = %{
            id: call.deferral_id,
            call_ref: call.call_ref,
            tool: call.tool_name,
            kind: call.kind
          }

          summary =
            if call.kind == :timer, do: Map.put(summary, :wake_at, call.wake_at), else: summary

          summary =
            case Map.get(call, :delegation_path, []) do
              [] -> summary
              path -> Map.put(summary, :delegation_path, path)
            end

          {approvals, [summary | deferrals]}

        _, controls ->
          controls
      end)

    activities =
      if chat.status == :paused do
        Enum.reduce(approvals ++ deferrals, chat.activities, fn item, activities ->
          Activity.pause_path(activities, Map.get(item, :delegation_path, []))
        end)
      else
        chat.activities
      end

    %{
      chat
      | turns: turns,
        blocked: blocked,
        approvals: Enum.reverse(approvals),
        deferrals: Enum.reverse(deferrals),
        activities: activities
    }
  end

  @doc """
  Reduce an ordered Server replay batch. Events from the active root's child
  runs can update the candidate activity projection. Covered events and events from other emitters
  or scopes are ignored. A batch cursor from another emitter requires a fresh page.
  """
  @spec reduce(t(), %{items: [Event.t()], cursor: Event.cursor()}) :: t()
  def reduce(%__MODULE__{emitter_id: emitter} = chat, %{items: events, cursor: cursor}) do
    with {:ok, ^emitter, last} <- Event.parse_cursor(chat.cursor),
         {:ok, ^emitter, head} when head >= last <- Event.parse_cursor(cursor) do
      {chat, _} = Enum.reduce(events, {chat, last}, &reduce_event(&1, &2, head))
      %{chat | cursor: cursor}
    else
      _ -> chat
    end
  end

  @doc "Read a provisional channel as text, or `:omitted` on overflow."
  @spec draft(t(), :answer | :commentary) :: String.t() | :omitted
  def draft(chat, channel \\ :answer)
  def draft(%__MODULE__{answer_draft: draft}, :answer), do: Draft.read(draft)
  def draft(%__MODULE__{commentary_draft: draft}, :commentary), do: Draft.read(draft)

  @doc "Reflect a Server admission refusal that requires checkpoint confirmation or recovery."
  @spec admission_refused(t(), :checkpoint_pending | :continuation_pending) :: t()
  def admission_refused(%__MODULE__{} = chat, :checkpoint_pending),
    do: %{chat | blocked: :checkpoint}

  def admission_refused(%__MODULE__{} = chat, :continuation_pending),
    do: %{chat | blocked: chat.blocked || :recovery}

  @doc false
  def source(%__MODULE__{} = chat) do
    %__MODULE__{
      namespace: chat.namespace,
      agent_id: chat.agent_id,
      emitter_id: chat.emitter_id,
      cursor: chat.cursor,
      guarded?: chat.guarded?
    }
  end

  @doc false
  def refresh(%__MODULE__{emitter_id: nil}, _events), do: :history

  def refresh(chat, events) do
    {:ok, _, last} = Event.parse_cursor(chat.cursor)

    Enum.reduce_while(events, nil, fn event, refresh ->
      cond do
        not (root_event?(chat, event) and event.seq > last) -> {:cont, refresh}
        event.type in @terminal_events -> {:halt, :history}
        event.type in @review_events -> {:cont, :reviews}
        event.type in @turn_events -> {:cont, refresh || :turns}
        true -> {:cont, refresh}
      end
    end)
  end

  @doc false
  def root_event?(
        %__MODULE__{} = chat,
        %Event{run_id: run, root_run_id: run, parent_run_id: nil} = event
      )
      when is_binary(run),
      do: same_source?(chat, event)

  def root_event?(_chat, _event), do: false

  @doc false
  def child_event?(
        %__MODULE__{} = chat,
        %Event{root_run_id: root, run_id: id, parent_run_id: parent} = event,
        root
      )
      when is_binary(root) and is_binary(id) and is_binary(parent) and id != root and id != parent,
      do: same_source?(chat, event)

  def child_event?(_chat, _event, _root), do: false

  defp same_source?(
         %__MODULE__{emitter_id: emitter, namespace: namespace, agent_id: agent},
         %Event{version: 2, emitter_id: emitter, namespace: namespace, agent_id: agent}
       )
       when is_binary(emitter),
       do: true

  defp same_source?(_chat, _event), do: false

  @doc false
  def delta(%__MODULE__{} = chat, %Event{
        type: type,
        payload: %{text: text} = payload
      })
      when type in [:text_delta, :commentary_delta] and is_binary(text) do
    if Draft.visible?(chat.guarded?, payload) do
      if type == :text_delta, do: {:answer, text}, else: {:commentary, text}
    end
  end

  def delta(_chat, _event), do: nil

  @doc false
  def cancellation_confirmation(%{
        status: status,
        persistence: %{mode: mode, status: :confirmed, revision: revision}
      })
      when status in [:cancelled_before_start, :cancelled, :uncertain] and is_integer(revision) and
             ((mode == :atomic and revision > 0) or
                (mode in [:disabled, :snapshot] and revision >= 0 and status != :uncertain)),
      do: status

  def cancellation_confirmation(_payload), do: nil

  @doc false
  def failure(run_id, payload) do
    error = Map.take(payload, [:type, :diagnostic])
    %{run_id: run_id, error: error}
  end

  @doc false
  def admission_evidence(chat, request_id, events) do
    latest(chat, events, fn
      %Event{request_id: ^request_id, type: :server_request_cancelled, payload: payload} ->
        cancellation_confirmation(payload)

      %Event{request_id: ^request_id, type: type} when type in @terminal_events ->
        :admitted

      _ ->
        nil
    end)
  end

  @doc false
  def cancellation_evidence(chat, run_id, events) do
    latest(chat, events, fn
      %Event{run_id: ^run_id, type: :server_request_cancelled, payload: payload} ->
        cancellation_confirmation(payload)

      _ ->
        nil
    end)
  end

  defp latest(chat, events, evidence) do
    events
    |> Enum.reverse()
    |> Enum.find_value(fn event -> if root_event?(chat, event), do: evidence.(event) end)
  end

  defp reduce_event(%Event{seq: seq} = event, {chat, last} = acc, head)
       when seq > last and seq <= head do
    cond do
      root_event?(chat, event) -> {reduce_root(chat, event), seq}
      child_event?(chat, event, chat.active_run_id) -> {put_activity(chat, event), seq}
      true -> acc
    end
  end

  defp reduce_event(_event, acc, _head), do: acc

  defp reduce_root(chat, %Event{type: :server_request_queued} = event) do
    at = if event.payload[:position] == :front, do: :queue_front, else: :last
    put_turn(chat, event, :queued, at)
  end

  defp reduce_root(chat, %Event{type: :run_started} = event) do
    chat
    |> clear_drafts()
    |> Map.merge(%{
      active_run_id: event.run_id,
      status: :running,
      blocked: nil,
      failure: nil,
      activities: []
    })
    |> put_activity(event)
    |> put_turn(event, :running, :first)
  end

  defp reduce_root(chat, %Event{type: :approval_decided, payload: %{approval_id: id}}) do
    %{chat | approvals: Enum.reject(chat.approvals, &(&1.approval_id == id))}
  end

  defp reduce_root(chat, %Event{type: :deferred_result_supplied, payload: %{deferral_id: id}}) do
    %{chat | deferrals: Enum.reject(chat.deferrals, &(&1.id == id))}
  end

  defp reduce_root(chat, %Event{type: :server_request_cancelled} = event) do
    cancellation = cancellation_confirmation(event.payload) || :unconfirmed
    chat = %{chat | cancellation: %{run_id: event.run_id, status: cancellation}}

    case cancellation do
      :uncertain ->
        chat
        |> finish_turn(event, :blocked)
        |> put_turn(event, :blocked, :first)
        |> admission_refused(:continuation_pending)

      :unconfirmed ->
        update_turn(chat, event.run_id, :cancellation_unconfirmed)

      :cancelled_before_start ->
        drop_turn(chat, event.run_id)

      :cancelled ->
        finish_turn(chat, event, :idle)
    end
  end

  defp reduce_root(chat, %Event{type: :run_paused} = event),
    do: chat |> finish_turn(event, :paused) |> put_turn(event, :paused, :first)

  defp reduce_root(chat, %Event{type: :run_finished} = event),
    do: finish_turn(chat, event, :idle)

  defp reduce_root(chat, %Event{type: :run_failed} = event) do
    chat = finish_turn(chat, event, :failed)
    status = if chat.status == :idle, do: :failed, else: chat.status
    %{chat | status: status, failure: failure(event.run_id, event.payload)}
  end

  defp reduce_root(%{active_run_id: id} = chat, %Event{type: :job_started, run_id: id} = event),
    do: put_activity(chat, event)

  defp reduce_root(%{active_run_id: id} = chat, %Event{run_id: id} = event) do
    case delta(chat, event) do
      {:answer, text} -> %{chat | answer_draft: Draft.append(chat.answer_draft, text)}
      {:commentary, text} -> %{chat | commentary_draft: Draft.append(chat.commentary_draft, text)}
      nil -> chat
    end
  end

  defp reduce_root(chat, _event), do: chat

  defp put_activity(chat, event) do
    {activities, _} = Activity.observe(chat.activities, Activity.from_event(event))
    %{chat | activities: activities}
  end

  defp finish_turn(chat, event, status) do
    active? =
      event.run_id == chat.active_run_id or
        Enum.any?(chat.turns, &(&1.run_id == event.run_id and &1.status in [:paused, :blocked]))

    chat = drop_turn(chat, event.run_id)
    chat = %{chat | approvals: Enum.reject(chat.approvals, &(&1.run_id == event.run_id))}

    if active? do
      {activities, _} = Activity.close_children(chat.activities)

      chat
      |> clear_drafts()
      |> Map.merge(%{active_run_id: nil, status: status, blocked: nil, activities: activities})
    else
      chat
    end
  end

  defp put_turn(chat, event, status, at) do
    previous = Enum.find(chat.turns, &(&1.run_id == event.run_id))
    key = if previous, do: previous.admission_key

    turn = %{
      run_id: event.run_id,
      request_id: event.request_id,
      status: status,
      admission_key: key
    }

    %{turns: turns} = chat = drop_turn(chat, event.run_id)
    %{chat | turns: insert_turn(turns, turn, at, chat.active_run_id)}
  end

  defp insert_turn([first | rest], turn, :queue_front, active)
       when first.run_id == active or first.status in [:running, :paused, :blocked],
       do: [first, turn | rest]

  defp insert_turn(turns, turn, :last, _active), do: turns ++ [turn]
  defp insert_turn(turns, turn, _at, _active), do: [turn | turns]

  defp update_turn(chat, id, status) do
    turns =
      Enum.map(chat.turns, fn turn ->
        if turn.run_id == id, do: %{turn | status: status}, else: turn
      end)

    %{chat | turns: turns}
  end

  defp drop_turn(chat, id), do: %{chat | turns: Enum.reject(chat.turns, &(&1.run_id == id))}

  defp clear_drafts(chat), do: %{chat | answer_draft: %Draft{}, commentary_draft: %Draft{}}

  defp page_activities(_chat, %{activities: activities}), do: activities

  defp page_activities(%{emitter_id: emitter, cursor: cursor, activities: activities}, %{
         emitter_id: emitter,
         event_cursor: cursor
       }),
       do: activities

  defp page_activities(_chat, _page), do: []

  defp restore_draft(%{status: :running, output_guarded?: guarded?} = page, key) do
    if Draft.visible?(guarded?, page), do: page_draft(page[key]), else: %Draft{}
  end

  defp restore_draft(_page, _key), do: %Draft{}

  defp page_draft(value) do
    case value do
      :omitted -> :omitted
      text when is_binary(text) -> Draft.append(%Draft{}, text)
      nil -> %Draft{}
    end
  end

  defp blockage(_chat, %{checkpoint_pending?: true}), do: :checkpoint
  defp blockage(%{blocked: :lease}, %{status: :blocked}), do: :lease
  defp blockage(_chat, %{status: :blocked}), do: :recovery
  defp blockage(_chat, _page), do: nil

  defp rows(page) do
    for {item, id} <- Enum.with_index(page.items, page.start), not is_nil(item) do
      case item do
        {:job_notice, %{follow_up: topic}} when is_binary(topic) ->
          %{id: id, kind: :activity, text: "Scheduled follow-up · " <> topic}

        {:job_notice, notice} ->
          text = "Background job #{notice.tool_name} (#{notice.job_id}) #{notice.status}"
          %{id: id, kind: :activity, text: text}

        :omitted ->
          %{id: id, kind: :message, text: "Message exceeds the display limit"}

        text when is_binary(text) ->
          %{id: id, kind: :message, text: text}
      end
    end
  end
end
