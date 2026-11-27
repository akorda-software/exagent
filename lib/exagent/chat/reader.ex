defmodule ExAgent.Chat.Reader do
  @moduledoc stability: :stable
  @moduledoc """
  Read and reconcile a chat view from a concrete, already authorized Server PID.

  **Stability — Stable.**

  Attach with `ExAgent.Server.attach(pid, self(), delivery: :demand)` before
  the first page. Apply the returned rows and state before acknowledging each
  notice with `ExAgent.Server.ack_events/4`. A retry of the acknowledgement
  uses the same notice and cursor. The host owns monitoring and authorization.
  """

  alias ExAgent.{Chat, Event, Server}

  @doc "Read the latest, earlier or replacement transcript window and its controls."
  @spec history(pid(), Chat.t(), :latest | :older | :reload) ::
          {:ok, Chat.t(), Chat.row_update()} | {:error, :unavailable}
  def history(server, chat, mode \\ :latest)
  def history(_server, %Chat{before: nil} = chat, :older), do: {:ok, chat, {:prepend, []}}

  def history(server, chat, mode) do
    opts =
      case mode do
        :older -> [before: chat.before]
        :latest -> [since: chat.head]
        :reload -> []
      end

    case Server.history_page(server, [projection: :chat, include_draft: mode != :older] ++ opts) do
      {:ok, page} when mode == :older ->
        {chat, rows} = Chat.apply_page(chat, page, :older)
        {:ok, chat, rows}

      {:ok, page} ->
        if mode == :reload,
          do: apply_latest(server, %{chat | head: nil}, page),
          else: apply_latest(server, chat, page)

      {:error, :cursor_expired} ->
        history(server, chat, :reload)

      {:error, :unavailable} = error ->
        error
    end
  end

  @doc """
  Read and reduce a notice without acknowledging it. Returns the row update
  and the batch for receipt correlation. `:replay` means the retention window
  expired or the batch was too large, and a fresh history page was applied.
  """
  @spec notice(pid(), Chat.t(), reference()) ::
          {:ok, Chat.t(), Chat.row_update() | nil, [Event.t()] | :replay}
          | {:error, :unavailable | :stale_notice}
  def notice(server, chat, notice) do
    case Server.events_since(server, chat.cursor, notice: notice) do
      {:ok, batch} ->
        changed = Chat.reduce(chat, batch)

        case Chat.refresh(chat, batch.items) do
          :history ->
            rebuild(server, changed, batch.items)

          :reviews ->
            with {:ok, changed} <- approvals(server, changed),
                 do: refresh_turns(server, changed, batch.items)

          :turns ->
            refresh_turns(server, changed, batch.items)

          nil ->
            {:ok, changed, nil, batch.items}
        end

      {:error, {reason, _}} when reason in [:cursor_expired, :event_too_large] ->
        rebuild(server, chat, :replay)

      {:error, _} = error ->
        error
    end
  end

  @doc "Refresh approvals and deferral summaries from the authorized Server."
  @spec approvals(pid(), Chat.t()) :: {:ok, Chat.t()} | {:error, :unavailable}
  def approvals(server, chat) do
    with {:ok, pending} <- pending(server, chat.status),
         do: {:ok, Chat.put_controls(chat, chat.turns, pending, chat.blocked)}
  end

  @doc """
  Correlate a lost admission acknowledgement with a receipt or a matching root terminal.
  Use the request ID originally submitted with the key. A receipt for a
  different request ID returns `{:error, :idempotency_conflict}`.
  """
  @spec admission(pid(), Chat.t(), Server.admission_key(), String.t(), [Event.t()]) ::
          {:ok, :admitted | Chat.cancellation()} | {:error, term()}
  def admission(server, chat, key, request_id, events \\ []) do
    case Chat.admission_evidence(chat, request_id, events) do
      nil -> admission_receipt(server, chat, key, request_id)
      status -> {:ok, status}
    end
  end

  @doc """
  Observe cancellation for a specific turn. Recovery after a remount or a gap
  also checks the retained buffer and the matching continuation. An uncertain
  outcome stays pending until the Server exposes the confirmed result.
  """
  @spec cancellation(
          pid(),
          Chat.t(),
          String.t(),
          Server.admission_key() | nil,
          [Event.t()] | :replay
        ) :: Chat.cancellation() | nil
  def cancellation(server, chat, run_id, key, events \\ :replay) do
    retained = if events == :replay, do: retained_events(server), else: events

    status =
      Chat.cancellation_evidence(chat, run_id, retained) ||
        cancellation_receipt(server, run_id, key)

    if events == :replay and status in [nil, :uncertain],
      do: continuation_cancellation(server, run_id) || status,
      else: status
  end

  defp apply_latest(server, chat, page) do
    {chat, rows} = Chat.apply_page(chat, page)

    with {:ok, pending} <- pending(server, page.status),
         {:ok, turns} <- Server.turns(server) do
      {:ok, Chat.put_controls(chat, turns, pending, blockage(server, page)), rows}
    end
  end

  defp refresh_turns(server, chat, events) do
    with {:ok, turns} <- Server.turns(server) do
      {:ok, %{chat | turns: turns}, nil, events}
    end
  end

  defp rebuild(server, chat, events) do
    with {:ok, chat, rows} <- history(server, chat),
         do: {:ok, chat, rows, events}
  end

  defp pending(server, status) do
    case Server.pending(server) do
      {:ok, items} -> {:ok, items}
      {:error, :unavailable} = error when status != :blocked -> error
      {:error, _} -> {:ok, []}
    end
  end

  defp blockage(_server, %{checkpoint_pending?: true}), do: :checkpoint

  defp blockage(server, %{status: :blocked}) do
    case Server.health(server) do
      {:ok, %{persistence: %{status: :unconfirmed}}} ->
        :checkpoint

      {:ok, %{persistence: %{status: :confirmed}}} ->
        case Server.continuation(server) do
          {:ok, %{status: status}} when status in [:claimed, :executing] -> :lease
          _ -> :recovery
        end

      _ ->
        :recovery
    end
  end

  defp blockage(_server, _status), do: nil

  defp admission_receipt(server, chat, key, id) do
    case Server.receipt(server, key) do
      {:ok, %{request_id: ^id, status: status}} ->
        {:ok, status}

      {:ok, _} ->
        {:error, :idempotency_conflict}

      {:error, :idempotency_expired} = expired ->
        case Chat.admission_evidence(chat, id, retained_events(server)) do
          nil -> expired
          status -> {:ok, status}
        end

      {:error, _} = error ->
        error
    end
  end

  defp cancellation_receipt(_server, _run_id, nil), do: nil

  defp cancellation_receipt(server, run_id, key) do
    case Server.receipt(server, key) do
      {:ok, %{run_id: ^run_id, status: :cancelled_before_start}} -> :cancelled_before_start
      _ -> nil
    end
  end

  defp continuation_cancellation(server, run_id) do
    case Server.continuation(server) do
      {:ok, %{run_id: ^run_id, status: status}} when status in [:cancelled, :uncertain] -> status
      _ -> nil
    end
  end

  defp retained_events(server) do
    case Server.events_since(server, nil) do
      {:ok, %{items: events}} -> events
      {:error, _} -> []
    end
  end
end
