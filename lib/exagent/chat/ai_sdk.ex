defmodule ExAgent.Chat.AISDK do
  @moduledoc stability: :candidate
  @moduledoc """
  Pure encoder for the Vercel AI SDK 7 UI Message Stream Protocol v1.

  **Stability — Candidate.**

  Start an encoder for one run with `new/2`, using a chat view initialized
  from an authorized history page. Write `headers/0` on the response and
  feed ordered Server events to `push/2`. Write the returned iodata and
  stop at `finished?`. Start the consumer at the beginning of the run's
  stream (including on full replay), so it receives the message and text
  start parts. The host supplies the HTTP transport.

  The encoder streams root answer text and sends narration through the
  transient `data-exagent-commentary` part. Its ID is the Server event cursor.
  A client accumulating `onData` deltas can use that ID to deduplicate a full
  replay. Protected drafts are hidden.
  A confirmed terminal replaces provisional text with the accepted output.
  Approval, pause and cancellation uncertainty are status data parts.
  The host owns turn admission, approval and cancellation.

  See the [AI SDK stream protocol](https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol).
  """

  alias ExAgent.{Chat, Event, Options, Server}

  @enforce_keys [:chat, :run_id]
  defstruct [:chat, :run_id, :last_seq, started?: false, text_open?: false, finished?: false]

  @opaque t :: %__MODULE__{
            chat: Chat.t(),
            run_id: String.t(),
            last_seq: non_neg_integer() | nil,
            started?: boolean(),
            text_open?: boolean(),
            finished?: boolean()
          }

  @doc "Initialize a stream for one root turn of the observed owner."
  @spec new(Chat.t(), String.t()) :: t()
  def new(%Chat{} = chat, run_id) do
    Options.check!(is_binary(chat.emitter_id), "Chat.AISDK.new", :chat, "an initialized chat")

    Options.check!(
      is_binary(run_id) and run_id != "" and String.valid?(run_id),
      "Chat.AISDK.new",
      :run_id,
      "a nonempty UTF-8 string"
    )

    %__MODULE__{chat: Chat.source(chat), run_id: run_id}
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
        if ExAgent.Continuation.Record.text?(id),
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
      encode(%{state | last_seq: event.seq}, event)
    else
      {state, []}
    end
  end

  def push(%__MODULE__{} = state, %Event{}), do: {state, []}

  defp encode(state, %Event{type: :run_started}), do: start(state)

  defp encode(state, %Event{type: type} = event) when type in [:text_delta, :commentary_delta] do
    case Chat.delta(state.chat, event) do
      {:answer, text} -> text_delta(state, text)
      {:commentary, text} -> data(state, "commentary", %{delta: text}, Event.cursor(event))
      nil -> {state, []}
    end
  end

  defp encode(state, %Event{type: :approval_requested, payload: payload}) do
    pending =
      Enum.map(
        payload[:pending] || [],
        &Map.take(&1, [:kind, :id, :tool, :deferral_kind, :wake_at])
      )

    data(state, "status", %{status: :approval_requested, pending: pending})
  end

  defp encode(state, %Event{type: :run_finished, payload: payload}) do
    case accepted_text(payload) do
      {:ok, text} ->
        finish(state, [final_text(state, text), finish_step(), frame(%{type: "finish"})])

      _ ->
        fail(state)
    end
  end

  defp encode(state, %Event{type: :run_paused}) do
    finish(state, [
      data_frame("status", %{status: :paused}),
      finish_step(),
      frame(%{type: "finish", finishReason: "tool-calls"})
    ])
  end

  defp encode(state, %Event{type: :run_failed}), do: fail(state)

  defp encode(state, %Event{type: :server_request_cancelled, payload: payload}) do
    case Chat.cancellation_confirmation(payload) do
      status when status in [:cancelled_before_start, :cancelled] ->
        finish(state, [
          data_frame("status", %{status: status}),
          frame(%{type: "abort", reason: "Cancelled"})
        ])

      :uncertain ->
        finish(state, [
          data_frame("status", %{status: :uncertain}),
          finish_step(),
          frame(%{type: "finish"})
        ])

      nil ->
        data(state, "status", %{status: :cancellation_unconfirmed})
    end
  end

  defp encode(state, _event), do: {state, []}

  defp accepted_text(%{status: :succeeded, persistence: %{status: :confirmed}, output_text: text})
       when is_binary(text), do: {:ok, text}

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

  defp start(state),
    do:
      {%{state | started?: true},
       [frame(%{type: "start", messageId: state.run_id}), frame(%{type: "start-step"})]}

  defp text_delta(state, ""), do: {state, []}

  defp text_delta(state, text) do
    {state, start} = start(state)
    id = text_id(state)
    open = if state.text_open?, do: [], else: frame(%{type: "text-start", id: id})

    {%{state | text_open?: true},
     [start, open, frame(%{type: "text-delta", id: id, delta: text})]}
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
    {state, start} = start(state)
    {state, [start, data_frame(part, data, id)]}
  end

  defp data_frame(part, data, id \\ nil) do
    payload = %{type: "data-exagent-" <> part, data: data, transient: true}
    frame(if(id, do: Map.put(payload, :id, id), else: payload))
  end

  defp finish_step, do: frame(%{type: "finish-step"})

  defp fail(state),
    do:
      finish(
        state,
        frame(%{type: "error", errorText: "The run did not return an accepted answer."})
      )

  defp finish(state, terminal) do
    {state, start} = start(state)
    reset = if state.text_open?, do: frame(%{type: "reset-step"}), else: []
    {%{state | finished?: true, text_open?: false}, [start, reset, terminal, "data: [DONE]\n\n"]}
  end

  defp frame(part), do: ["data: ", Jason.encode!(part), "\n\n"]
  defp text_id(state), do: state.run_id <> ":text"
end
