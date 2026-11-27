defmodule ExAgent.Chat.AISDK do
  @moduledoc stability: :candidate
  @moduledoc """
  Pure encoder for the Vercel AI SDK 7 UI Message Stream Protocol v1.

  **Stability — Candidate.**

  Start an encoder with `new/3` using an authorized chat view. Write `headers/0`
  on the response and feed ordered Server events from the start of the root run
  to `push/2` until `finished?/1`. For a resumed C7 attempt, set `:resume_after`
  to the preceding pause cursor and replay the retained run events from the
  first attempt. The assistant message ID is the Server run ID in every attempt.

  The encoder streams root answer text and sends narration through the
  transient `data-exagent-commentary` part. Its ID is the Server event cursor.
  A client accumulating `onData` deltas can use that ID to deduplicate a full
  replay. Protected drafts are hidden.
  The encoder replaces provisional text with the accepted output and keeps
  tool and reasoning parts. Tools use stable Server call references. A review
  can create a tool part with withheld input before execution. The encoder
  also sends `data-exagent-status` for C7 controls and cancellation.
  The host owns HTTP, admission, review, tool execution and cancellation.

  See the [AI SDK stream protocol](https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol).
  """

  alias ExAgent.{Chat, Event, Options, Server}
  alias ExAgent.Chat.AISDK.ToolParts
  alias ExAgent.Chat.Reasoning
  alias ExAgent.Continuation.Record

  @enforce_keys [:chat, :run_id]
  defstruct [
    :chat,
    :run_id,
    :request_id,
    :last_seq,
    :step,
    :resume_after,
    reasoning: false,
    tools: %ToolParts{},
    started?: false,
    finished?: false
  ]

  @opaque t :: %__MODULE__{}

  @doc """
  Initialize a stream through a root attempt of the observed owner.

  On C7 resume, pass the cursor of the preceding confirmed `:run_paused`
  event as `:resume_after`. Feed the full retained event sequence from the
  first `:run_started` to rebuild the SDK message. Earlier pauses keep the
  stream open and earlier tool results remain in the message. The next
  pause or terminal event closes the stream. If the run prefix is unavailable,
  reload the authorized chat snapshot.

  `:reasoning` defaults to `false`. Pass a redactor
  `fn :reasoning_summary, text -> {:ok, reviewed_text} | :drop end` for
  bounded provider summaries on unguarded turns. The UTF-8 result must
  fit 4096 bytes as JSON.
  """
  @spec new(Chat.t(), String.t(), keyword()) :: t()
  def new(%Chat{} = chat, run_id, opts \\ []) do
    label = "Chat.AISDK.new"
    opts = Options.validate!(opts, label, reasoning: false, resume_after: nil)
    Options.check!(is_binary(chat.emitter_id), label, :chat, "an initialized chat")

    Options.check!(
      is_binary(run_id) and run_id != "" and String.valid?(run_id),
      label,
      :run_id,
      "a nonempty UTF-8 string"
    )

    Options.check!(
      opts[:reasoning] == false or is_function(opts[:reasoning], 2),
      label,
      :reasoning,
      "false or a two-argument redactor"
    )

    %__MODULE__{
      chat: Chat.source(chat),
      run_id: run_id,
      reasoning: opts[:reasoning],
      resume_after: pause_seq!(opts[:resume_after], chat.emitter_id, label)
    }
  end

  defp pause_seq!(nil, _emitter, _label), do: nil

  defp pause_seq!(cursor, emitter, label) do
    case Event.parse_cursor(cursor) do
      {:ok, ^emitter, seq} -> seq
      _ -> Options.invalid!(label, :resume_after, "a pause cursor from the observed owner")
    end
  end

  @doc "Response headers for the UI Message Stream Protocol."
  @spec headers() :: [{String.t(), String.t()}]
  def headers do
    [
      {"content-type", "text/event-stream"},
      {"cache-control", "no-cache"},
      {"connection", "keep-alive"},
      {"x-vercel-ai-ui-message-stream", "v1"},
      {"x-accel-buffering", "no"}
    ]
  end

  @doc """
  Admit a request from the SDK client's `regenerate()` on an authorized source.

  The encoder's assistant message ID is the root run ID. The host can set
  `:at` explicitly when its UI uses other IDs. The SDK's `messages` payload
  has no authority over the fork. Options and the reply follow
  `ExAgent.Server.regenerate/2`. Stream the returned run on the branch owner.
  """
  @spec regenerate(GenServer.server(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def regenerate(source, %{"trigger" => "regenerate-message"} = request, opts) do
    case Map.get(request, "messageId") do
      nil ->
        Server.regenerate(source, opts)

      id ->
        if Record.text?(id),
          do: Server.regenerate(source, Keyword.put_new(opts, :at, id)),
          else: {:error, :invalid_regeneration_request}
    end
  end

  def regenerate(_, _, _), do: {:error, :invalid_regeneration_request}

  @doc "Whether the encoder has written the terminal marker."
  @spec finished?(t()) :: boolean()
  def finished?(%__MODULE__{finished?: value}), do: value

  @doc "Consume an event and return the encoder and any complete SSE frames."
  @spec push(t(), Event.t()) :: {t(), iodata()}
  def push(%__MODULE__{run_id: id, finished?: false} = state, %Event{run_id: id} = event) do
    if Chat.root_event?(state.chat, event) and
         (is_nil(state.last_seq) or event.seq > state.last_seq) do
      request_id = state.request_id || event.request_id
      encode(%{state | last_seq: event.seq, request_id: request_id}, event)
    else
      {state, []}
    end
  end

  def push(%__MODULE__{} = state, %Event{}), do: {state, []}

  defguardp prior_attempt?(state, seq)
            when is_integer(state.resume_after) and seq <= state.resume_after

  # Historical requests are resolved by the decisions below. Replaying the
  # requests would show already resolved approvals as pending.
  defp encode(state, %Event{type: type, seq: seq})
       when prior_attempt?(state, seq) and type in [:approval_requested, :text_delta],
       do: {state, []}

  defp encode(state, %Event{type: :run_started}), do: start(state)

  defp encode(state, %Event{type: :run_step_started}), do: open_step(state)

  defp encode(state, %Event{type: :run_step_finished, payload: %{outcome: outcome}})
       when outcome in [:continued, :retry],
       do: close_step(state)

  defp encode(state, %Event{type: type} = event) when type in [:text_delta, :commentary_delta] do
    case Chat.delta(state.chat, event) do
      {:answer, text} -> text_delta(state, text)
      {:commentary, text} -> data(state, "commentary", %{delta: text}, Event.cursor(event))
      nil -> {state, []}
    end
  end

  defp encode(
         %{reasoning: redact, chat: %{guarded?: false}} = state,
         %Event{
           type: :model_response,
           seq: seq,
           payload: %{response: %{"continuation" => %{"reasoning" => items}}}
         }
       )
       when is_function(redact, 2) and is_list(items) do
    case Reasoning.summary(items, redact) do
      nil ->
        {state, []}

      text ->
        id = "#{state.run_id}:reasoning:#{seq}"

        content(state, [
          %{type: "reasoning-start", id: id},
          %{type: "reasoning-delta", id: id, delta: text},
          %{type: "reasoning-end", id: id}
        ])
    end
  end

  defp encode(state, %Event{type: :run_finished, payload: payload}) do
    case accepted_text(payload) do
      {:ok, text} ->
        finish(state, :succeeded, "stop", payload, final_text(state, text))

      _ ->
        fail(state, payload)
    end
  end

  defp encode(state, %Event{type: :run_paused, seq: seq, payload: payload}) do
    case payload do
      %{status: :paused, persistence: %{status: :confirmed}} when prior_attempt?(state, seq) ->
        close_step(state)

      %{status: :paused, persistence: %{status: :confirmed}} ->
        reason = if state.tools.approval_requested?, do: "tool-calls", else: "interrupted"
        finish(state, :paused, reason, payload, data_frame("status", %{status: :paused}))

      _ ->
        fail(state, payload)
    end
  end

  defp encode(state, %Event{type: :run_failed, payload: payload}), do: fail(state, payload)

  defp encode(state, %Event{type: :server_request_cancelled, payload: payload}) do
    case Chat.cancellation_confirmation(payload) do
      status when status in [:cancelled_before_start, :cancelled] ->
        finish(
          state,
          status,
          nil,
          payload,
          data_frame("status", %{status: status}),
          frame(%{type: "abort", reason: "Cancelled"})
        )

      :uncertain ->
        finish(
          state,
          :uncertain,
          "interrupted",
          payload,
          data_frame("status", %{status: :uncertain})
        )

      nil ->
        data(state, "status", %{status: :cancellation_unconfirmed})
    end
  end

  defp encode(state, event) do
    {tools, parts} = ToolParts.push(state.tools, event)
    parts = if prior_attempt?(state, event.seq), do: Enum.map(parts, &replay_part/1), else: parts
    content(%{state | tools: tools}, parts)
  end

  # Server-owned calls in a replay must not trigger the SDK onToolCall hook.
  defp replay_part(%{type: "tool-input-available"} = part),
    do: Map.put(part, :providerExecuted, true)

  defp replay_part(part), do: part

  defp accepted_text(%{status: :succeeded, persistence: %{status: :confirmed}, output_text: text})
       when is_binary(text) do
    if String.valid?(text), do: {:ok, text}, else: :error
  end

  defp accepted_text(%{
         status: :succeeded,
         persistence: %{status: :confirmed},
         output_kind: :structured,
         output: output
       }) do
    case output do
      %{serialization_error: true} -> :error
      other -> Jason.encode(other)
    end
  end

  defp accepted_text(_payload), do: :error

  defp start(%{started?: true} = state), do: {state, []}

  defp start(state) do
    message = %{type: "start", messageId: state.run_id, messageMetadata: metadata(state, %{})}
    {%{state | started?: true}, frame(message)}
  end

  defp open_step(%{step: nil} = state) do
    {state, start} = start(state)
    {%{state | step: :empty}, [start, frame(%{type: "start-step"})]}
  end

  defp open_step(state), do: {state, []}

  defp close_step(%{step: nil} = state), do: {state, []}

  defp close_step(state) do
    {%{state | step: nil}, [reset_draft(state), finish_step()]}
  end

  # reset-step removes every part in the current SDK step. Keep provisional
  # text in a step of its own so clearing it preserves earlier tool results.
  defp content(state, []), do: {state, []}

  defp content(state, parts) do
    {state, start} = open_step(state)
    {%{state | step: :content}, [start, reset_draft(state), Enum.map(parts, &frame/1)]}
  end

  defp reset_draft(%{step: :draft}), do: frame(%{type: "reset-step"})
  defp reset_draft(_state), do: []
  defp finish_step, do: frame(%{type: "finish-step"})

  defp text_delta(state, ""), do: {state, []}

  defp text_delta(state, text) do
    if String.valid?(text) do
      {state, boundary} = if state.step == :content, do: close_step(state), else: {state, []}
      {state, start} = open_step(state)
      id = text_id(state)
      open = if state.step == :draft, do: [], else: frame(%{type: "text-start", id: id})

      {%{state | step: :draft},
       [boundary, start, open, frame(%{type: "text-delta", id: id, delta: text})]}
    else
      {state, []}
    end
  end

  defp final_text(state, text) do
    id = text_id(state)

    [
      frame(%{type: "text-start", id: id}),
      frame(%{type: "text-delta", id: id, delta: text}),
      frame(%{type: "text-end", id: id})
    ]
  end

  defp data(state, part, data, id \\ nil) do
    {state, start} = open_step(state)
    {state, [start, data_frame(part, data, id)]}
  end

  defp data_frame(part, data, id \\ nil) do
    payload = %{type: "data-exagent-" <> part, data: data, transient: true}
    frame(if(id, do: Map.put(payload, :id, id), else: payload))
  end

  defp fail(state, payload) do
    error = frame(%{type: "error", errorText: "The run did not return an accepted answer."})
    finish(state, :failed, "error", payload[:partial] || %{}, [], error)
  end

  defp finish(state, status, reason, payload, parts, after_finish \\ []) do
    {state, start} = open_step(state)
    {state, decisions} = content(state, ToolParts.finish(state.tools))
    terminal = %{type: "finish", messageMetadata: metadata(state, payload, status)}
    terminal = if reason, do: Map.put(terminal, :finishReason, reason), else: terminal

    # Write the draft reset before the accepted part. An error ends SDK
    # consumption, so its finish metadata must already have been applied.
    {%{state | finished?: true, step: nil, tools: %ToolParts{}},
     [
       start,
       decisions,
       reset_draft(state),
       parts,
       finish_step(),
       frame(terminal),
       after_finish,
       "data: [DONE]\n\n"
     ]}
  end

  defp metadata(state, payload, status \\ nil) do
    data =
      payload
      |> Map.take([
        :usage_status,
        :cost_status,
        :request_count,
        :tool_calls,
        :output_kind,
        :run_step
      ])
      |> Map.put(:run_id, state.run_id)
      |> optional(:request_id, state.request_id)
      |> optional(:status, status)

    data =
      if payload[:usage_status] in [:complete, :partial],
        do: optional(data, :usage, payload[:usage]),
        else: data

    data =
      if payload[:cost_status] == :known,
        do: optional(data, :cost_cents, payload[:cost_cents]),
        else: data

    %{exagent: data}
  end

  defp optional(map, _key, nil), do: map
  defp optional(map, key, value), do: Map.put(map, key, value)
  defp frame(part), do: ["data: ", Jason.encode!(part), "\n\n"]
  defp text_id(state), do: state.run_id <> ":text"
end
