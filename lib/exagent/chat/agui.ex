defmodule ExAgent.Chat.AGUI do
  @moduledoc stability: :candidate
  @moduledoc """
  Pure encoder for one Server attempt in [AG-UI 1.0](https://docs.ag-ui.com/spec/1.0).

  **Stability — Candidate.**

  Initialize with a chat view from an authorized history page requested
  with `include_draft: true`. Feed ordered Event v2 envelopes for one
  root attempt to `push/2`. The returned maps are
  JSON events. The host supplies the transport, admits turns and authorizes
  decisions. Start reading before the attempt and stop at `finished?/1`.
  Replays need the complete attempt from the same emitter and a fresh consumer
  of its text deltas.

  The encoder owns the AG-UI state document. Its snapshot contains `"step"`
  (initially null), with a JSON Patch update when a run step starts.
  Visible answer deltas form an assistant message per step. The terminal
  `result` carries the confirmed output, which can differ from streamed
  text. Buffered output and structured output without visible deltas also
  get an assistant message. Arguments and results come from admitted tool
  calls. A Server supply receipt also identifies a deferred call whose
  result can arrive in the resumed attempt. Withheld tool results carry
  empty content and withheld metadata.

  A confirmed C7 pause ends the stream with a native interrupt outcome.
  The `exagent.approval` custom event has two forms. A `"requested"` status
  carries `"items"`, each with an `"id"` and any available `"callRef"` and
  `"tool"`. A `"decided"` status carries the `"action"` and any available
  `"approvalId"`, `"callRef"` and `"tool"`. Input deferrals use the
  `"input_required"` interrupt reason and the `exagent.input` event with
  item identifiers. Read forms from the authorized Server.
  Timer deferrals use `"timer_wait"` and the `exagent.timer` event, whose
  items also carry the UTC millisecond `"wakeAt"`. Display these waits as
  status. Recovery or the host settles them independently of client answers
  accepted by `ExAgent.Chat.AGUI.Input.decode/2`.

  On resume, initialize a new encoder with the same Server run ID. Each
  encoder generates a fresh AG-UI run ID by default. Read after the previous
  attempt's terminal and include decisions published by the Server before
  resuming.
  """

  alias ExAgent.{Chat, Event, Options}

  @protocol_version "1.0"
  @enforce_keys [:chat, :server_run_id, :ids]
  defstruct [
    :chat,
    :server_run_id,
    :ids,
    :last_seq,
    :text_id,
    pending_tools: MapSet.new(),
    interrupts: [],
    started?: false,
    finished?: false
  ]

  @opaque t :: %__MODULE__{
            chat: Chat.t(),
            server_run_id: String.t(),
            ids: %{required(String.t()) => String.t()},
            last_seq: non_neg_integer() | nil,
            text_id: String.t() | nil,
            pending_tools: MapSet.t(String.t()),
            interrupts: [map()],
            started?: boolean(),
            finished?: boolean()
          }

  @doc """
  Initialize an encoder for one attempt of a root Server run.

  `:thread_id` defaults to the chat's agent ID. With no explicit `:run_id`,
  the encoder generates a new opaque wire ID for this attempt. Pass both IDs
  when they come from an authorized AG-UI request. Each attempt on a thread
  requires a distinct wire run ID.
  """
  @spec new(Chat.t(), String.t(), keyword()) :: t()
  def new(%Chat{} = chat, server_run_id, opts \\ []) do
    label = "Chat.AGUI.new"
    opts = Options.validate!(opts, label, [:run_id, thread_id: chat.agent_id])
    Options.check!(id?(chat.emitter_id), label, :chat, "an initialized chat")
    Options.check!(id?(server_run_id), label, :server_run_id, "a nonempty UTF-8 string")

    Enum.each(opts, fn {key, value} ->
      Options.check!(id?(value), label, key, "a nonempty UTF-8 string")
    end)

    %__MODULE__{
      chat: Chat.source(chat),
      server_run_id: server_run_id,
      ids: %{
        "threadId" => opts[:thread_id],
        "runId" => opts[:run_id] || ExAgent.Run.new_id("agui")
      }
    }
  end

  @doc "Response headers for AG-UI over server-sent events."
  @spec headers() :: [{String.t(), String.t()}]
  def headers do
    [
      {"content-type", "text/event-stream"},
      {"cache-control", "no-cache"},
      {"connection", "keep-alive"},
      {"x-accel-buffering", "no"}
    ]
  end

  @doc "Encode the events returned by `push/2` as complete SSE frames."
  @spec sse([map()]) :: iodata()
  def sse(events), do: Enum.map(events, &["data: ", Jason.encode_to_iodata!(&1), "\n\n"])

  @doc "Whether this attempt has emitted its terminal AG-UI event."
  @spec finished?(t()) :: boolean()
  def finished?(%__MODULE__{finished?: finished?}), do: finished?

  @doc """
  Consume one Event v2 envelope and return the encoder and its ordered events.

  Ignores events outside the observed root run, duplicates and older events.
  A replay gap must be handled by the host before feeding the encoder.
  """
  @spec push(t(), Event.t()) :: {t(), [map()]}
  def push(
        %__MODULE__{server_run_id: id, finished?: false} = state,
        %Event{version: 2, run_id: id, seq: seq} = event
      ) do
    if Chat.root_event?(state.chat, event) and (is_nil(state.last_seq) or seq > state.last_seq) do
      {state, events} = encode(%{state | last_seq: seq}, event)

      if state.started? or (events == [] and event.type != :run_started) do
        {state, events}
      else
        start =
          Map.merge(state.ids, %{"type" => "RUN_STARTED", "protocolVersion" => @protocol_version})

        snapshot = %{"type" => "STATE_SNAPSHOT", "snapshot" => %{"step" => nil}}
        {%{state | started?: true}, [start, snapshot | events]}
      end
    else
      {state, []}
    end
  end

  def push(%__MODULE__{} = state, %Event{}), do: {state, []}

  defp encode(state, %Event{type: :run_step_started, payload: %{step: step}})
       when is_integer(step) and step >= 0 do
    delta = %{
      "type" => "STATE_DELTA",
      "delta" => [%{"op" => "replace", "path" => "/step", "value" => step}]
    }

    {%{state | text_id: nil}, close_text(state) ++ [delta]}
  end

  defp encode(state, %Event{type: :text_delta, seq: seq} = event) do
    case Chat.delta(state.chat, event) do
      {:answer, text} when text != "" ->
        if String.valid?(text), do: text_delta(state, seq, text), else: {state, []}

      _ ->
        {state, []}
    end
  end

  defp encode(state, %Event{
         type: :tool_call_started,
         payload: %{call_ref: ref, tool: tool, args: args}
       })
       when is_map(args) do
    with true <- id?(ref) and id?(tool) and not MapSet.member?(state.pending_tools, ref),
         {:ok, delta} <- json(args) do
      start =
        %{"type" => "TOOL_CALL_START", "toolCallId" => ref, "toolCallName" => tool}
        |> optional("parentMessageId", state.text_id)

      events = [
        start,
        %{"type" => "TOOL_CALL_ARGS", "toolCallId" => ref, "delta" => delta},
        %{"type" => "TOOL_CALL_END", "toolCallId" => ref}
      ]

      {%{state | pending_tools: MapSet.put(state.pending_tools, ref)}, events}
    else
      _ -> {state, []}
    end
  end

  defp encode(state, %Event{
         type: :tool_call_finished,
         seq: seq,
         payload: %{call_ref: ref, status: status} = payload
       })
       when is_atom(status) and status not in [nil, :pending, :deferred] do
    if MapSet.member?(state.pending_tools, ref) do
      {content, withheld?} = tool_content(payload)

      result = %{
        "type" => "TOOL_CALL_RESULT",
        "messageId" => message_id(state, "tool", seq),
        "toolCallId" => ref,
        "content" => content,
        "metadata" => %{
          "exagent" => %{"status" => Atom.to_string(status), "contentWithheld" => withheld?}
        }
      }

      {%{state | pending_tools: MapSet.delete(state.pending_tools, ref)}, [result]}
    else
      {state, []}
    end
  end

  defp encode(state, %Event{type: :deferred_result_supplied, payload: %{call_ref: ref}})
       when is_binary(ref) do
    {%{state | pending_tools: MapSet.put(state.pending_tools, ref)}, []}
  end

  defp encode(state, %Event{type: :approval_requested, payload: %{pending: pending}})
       when is_list(pending) do
    items =
      for %{kind: kind, id: id} = item <- pending,
          kind in [:approval, :deferred],
          id?(id) do
        kind =
          case {kind, item[:deferral_kind]} do
            {:deferred, :input} -> :input
            {:deferred, :timer} -> :timer
            _ -> kind
          end

        at =
          if kind == :timer and ExAgent.Continuation.Record.timestamp?(item[:wake_at]),
            do: item.wake_at

        {kind, id, id_or_nil(item[:call_ref]), id_or_nil(item[:tool]), at}
      end

    items = Enum.uniq_by(items, &elem(&1, 1))

    interrupts =
      Enum.map(items, fn {kind, id, call_ref, _tool, _wake_at} ->
        ref = if MapSet.member?(state.pending_tools, call_ref), do: call_ref
        optional(%{"id" => id, "reason" => interrupt_reason(kind)}, "toolCallId", ref)
      end)

    events = requested(items, :approval) ++ requested(items, :input) ++ requested(items, :timer)
    {%{state | interrupts: interrupts}, events}
  end

  defp encode(state, %Event{type: :approval_decided, payload: %{action: action} = payload})
       when action in [:approve, :deny, :edit, :cancel, :expire] do
    value =
      %{"action" => Atom.to_string(action)}
      |> optional("approvalId", id_or_nil(payload[:approval_id]))
      |> optional("callRef", id_or_nil(payload[:call_ref]))
      |> optional("tool", id_or_nil(payload[:tool]))

    {state, [approval("decided", value)]}
  end

  defp encode(state, %Event{type: :run_finished, seq: seq, payload: payload}) do
    with %{status: :succeeded, persistence: %{status: :confirmed}} <- payload,
         {:ok, output, text} <- accepted_output(payload) do
      {state, events} =
        if is_nil(state.text_id) and text != "",
          do: text_delta(state, seq, text),
          else: {state, []}

      finish(
        state,
        run_finished(state, %{"type" => "success"}) |> optional("result", output),
        events
      )
    else
      _ ->
        finish(state, error("output_unavailable", "The run did not return an accepted answer."))
    end
  end

  defp encode(state, %Event{type: :run_paused, payload: payload}) do
    case {payload, state.interrupts} do
      {%{status: :paused, persistence: %{status: :confirmed}}, [_ | _] = interrupts} ->
        finish(state, run_finished(state, %{"type" => "interrupt", "interrupts" => interrupts}))

      _ ->
        finish(
          state,
          error("pause_unavailable", "The run has no confirmed interruption to resume.")
        )
    end
  end

  defp encode(state, %Event{type: :run_failed}),
    do: finish(state, error("run_failed", "The run failed."))

  defp encode(state, %Event{type: :server_request_cancelled, payload: payload}) do
    case Chat.cancellation_confirmation(payload) do
      status when status in [:cancelled_before_start, :cancelled] ->
        finish(state, run_finished(state, %{"type" => "cancelled"}))

      :uncertain ->
        finish(
          state,
          error("cancellation_uncertain", "A tool or callback outcome needs reconciliation.")
        )

      nil ->
        {state, []}
    end
  end

  defp encode(state, _event), do: {state, []}

  defp accepted_output(%{output_text: text}) when is_binary(text) do
    if String.valid?(text), do: {:ok, text, text}, else: :error
  end

  defp accepted_output(%{output_kind: :structured, output: output}) do
    with {:ok, text} <- json(output), do: {:ok, output, text}
  end

  defp accepted_output(_), do: :error

  defp tool_content(%{content_withheld: false, content: content}) do
    case content do
      text when is_binary(text) ->
        if String.valid?(text), do: {text, false}, else: {"", true}

      value ->
        case json(value) do
          {:ok, text} -> {text, false}
          _ -> {"", true}
        end
    end
  end

  defp tool_content(_), do: {"", true}

  defp json(%{serialization_error: true}), do: :error
  defp json(value), do: Jason.encode(value)

  defp text_delta(state, seq, text) do
    id = state.text_id || message_id(state, "text", seq)

    start =
      if is_nil(state.text_id),
        do: [%{"type" => "TEXT_MESSAGE_START", "messageId" => id, "role" => "assistant"}],
        else: []

    {%{state | text_id: id},
     start ++ [%{"type" => "TEXT_MESSAGE_CONTENT", "messageId" => id, "delta" => text}]}
  end

  defp close_text(%{text_id: nil}), do: []
  defp close_text(%{text_id: id}), do: [%{"type" => "TEXT_MESSAGE_END", "messageId" => id}]

  defp finish(state, terminal, events \\ []) do
    {%{state | finished?: true, text_id: nil, pending_tools: MapSet.new(), interrupts: []},
     events ++ close_text(state) ++ [terminal]}
  end

  defp run_finished(state, outcome),
    do: Map.merge(state.ids, %{"type" => "RUN_FINISHED", "outcome" => outcome})

  defp interrupt_reason(:approval), do: "approval_required"
  defp interrupt_reason(:input), do: "input_required"
  defp interrupt_reason(:timer), do: "timer_wait"
  defp interrupt_reason(:deferred), do: "deferred_result_required"

  defp requested(items, kind) do
    values =
      for {^kind, id, call_ref, tool, wake_at} <- items do
        %{"id" => id}
        |> optional("callRef", call_ref)
        |> optional("tool", tool)
        |> optional("wakeAt", wake_at)
      end

    case values do
      [] -> []
      values when kind == :approval -> [approval("requested", %{"items" => values})]
      values when kind == :timer -> [custom("exagent.timer", %{"items" => values})]
      values -> [custom("exagent.input", %{"items" => values})]
    end
  end

  defp approval(status, value), do: custom("exagent.approval", Map.put(value, "status", status))

  defp custom(name, value),
    do: %{
      "type" => "CUSTOM",
      "name" => name,
      "value" => value
    }

  defp error(code, message), do: %{"type" => "RUN_ERROR", "code" => code, "message" => message}
  defp message_id(state, kind, seq), do: "#{state.ids["runId"]}:#{kind}:#{seq}"
  defp optional(map, _key, nil), do: map
  defp optional(map, key, value), do: Map.put(map, key, value)
  defp id?(value), do: is_binary(value) and value != "" and String.valid?(value)
  defp id_or_nil(value), do: if(id?(value), do: value)
end
