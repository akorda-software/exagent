defmodule KinoExAgent.ChatSession do
  @moduledoc false
  use GenServer, restart: :temporary

  alias ExAgent.{Chat, Server}
  alias ExAgent.Chat.Reader

  @row_limit 40

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init({server, transcript, activity, form, opts}) do
    {:ok,
     %{
       server: server,
       owner: Process.monitor(server),
       transcript: transcript,
       activity: activity,
       form: form,
       opts: opts,
       rows: [],
       feedback: nil,
       chat: nil
     }, {:continue, :attach}}
  end

  @impl true
  def handle_continue(:attach, state) do
    with :ok <- Server.attach(state.server, self(), delivery: :demand),
         {:ok, %{namespace: namespace, agent_id: id}} <- Server.health(state.server),
         {:ok, chat, rows} <- Reader.history(state.server, Chat.new(namespace, id)) do
      :ok = Kino.Control.subscribe(state.form, :prompt)
      state = apply_rows(%{state | chat: chat}, rows)
      {:noreply, render_activity(state)}
    else
      {:error, :event_buffer_disabled} ->
        stop_with_message(
          state,
          "Enable the conversation's event buffer and re-evaluate this cell."
        )

      {:error, _} ->
        disconnect(state)
    end
  end

  @impl true
  def handle_info({:exagent_events_ready, server, notice}, %{server: server} = state) do
    case Reader.notice(server, state.chat, notice) do
      {:ok, chat, rows, _events} ->
        state = %{state | chat: chat} |> apply_rows(rows) |> render_activity()

        case acknowledge(server, notice, chat.cursor) do
          :ok -> {:noreply, state}
          {:error, :stale_notice} -> {:noreply, state}
          {:error, _} -> disconnect(state)
        end

      {:error, :stale_notice} ->
        {:noreply, state}

      {:error, _} ->
        disconnect(state)
    end
  end

  def handle_info({:prompt, %{type: :submit, data: %{prompt: prompt}}}, state)
      when is_binary(prompt) do
    feedback = submit(state.server, String.trim(prompt), state.opts)
    {:noreply, render_activity(%{state | feedback: feedback})}
  end

  def handle_info({:DOWN, ref, :process, server, _}, %{owner: ref, server: server} = state),
    do: disconnect(state)

  def handle_info(_, state), do: {:noreply, state}

  defp submit(_, "", _), do: "Enter a message."

  defp submit(server, prompt, opts) do
    case Server.send_message(server, prompt, [queue: false, stream_text: true] ++ opts) do
      {:ok, _receipt} -> nil
      {:error, :busy} -> "A turn is already running."
      {:error, :continuation_pending} -> "The conversation has a pending continuation."
      {:error, :checkpoint_pending} -> "The conversation is waiting for checkpoint confirmation."
      {:error, {:delivery_unconfirmed, id}} -> "Admission unconfirmed for request #{id}."
      {:error, _} -> "The Server refused this message."
    end
  end

  defp acknowledge(server, notice, cursor) do
    case Server.ack_events(server, notice, cursor) do
      {:error, :result_unconfirmed} -> Server.ack_events(server, notice, cursor)
      result -> result
    end
  end

  defp apply_rows(state, nil), do: state
  defp apply_rows(state, {:reset, rows}), do: update_rows(state, rows)
  defp apply_rows(state, {:append, rows}), do: update_rows(state, state.rows ++ rows)

  defp update_rows(state, rows) do
    rows = Enum.take(rows, -@row_limit)

    if state.rows != rows do
      text = Enum.map_join(rows, "\n\n", & &1.text)
      :ok = Kino.Frame.render(state.transcript, Kino.Text.new(text))
    end

    %{state | rows: rows}
  end

  defp render_activity(state) do
    chat = state.chat

    lines = [
      status(chat),
      state.feedback,
      draft(Chat.draft(chat, :commentary)),
      draft(Chat.draft(chat))
    ]

    text = lines |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("\n\n")
    :ok = Kino.Frame.render(state.activity, Kino.Text.new(text))
    state
  end

  defp status(%Chat{blocked: :checkpoint}), do: "Waiting for checkpoint confirmation"
  defp status(%Chat{status: :idle}), do: "Ready"
  defp status(%Chat{status: :running}), do: "Generating…"
  defp status(%Chat{status: :paused}), do: "Waiting for a continuation decision"
  defp status(%Chat{status: :blocked}), do: "Recovery required"
  defp status(%Chat{status: :reset_required}), do: "Conversation reset required"
  defp status(%Chat{}), do: "Conversation unavailable"

  defp draft(:omitted), do: "Preview exceeds the display limit"
  defp draft(text), do: text

  defp disconnect(state),
    do:
      stop_with_message(
        state,
        "Conversation unavailable. Reopen the owner and re-evaluate this cell."
      )

  defp stop_with_message(state, message) do
    :ok = Kino.Frame.render(state.activity, Kino.Text.new(message))
    {:stop, :normal, state}
  end
end
