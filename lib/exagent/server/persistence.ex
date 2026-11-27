defmodule ExAgent.Server.Persistence do
  @moduledoc false

  alias ExAgent.{CheckpointError, Event, Retention, RunError, RuntimeCheckpoint, Store}
  alias ExAgent.Message.Usage

  alias ExAgent.Server.{
    AcceptedRows,
    ContinuationOps,
    Fork,
    HistoryPage,
    Lifecycle,
    Queue,
    Snapshot
  }

  def checkpoint(%{current: current} = state) when not is_nil(current),
    do: {:reply, {:error, :busy}, state}

  def checkpoint(%{continuation_config: config, checkpoint_error: nil} = state)
      when not is_nil(config),
      do: ContinuationOps.checkpoint(state)

  def checkpoint(state) do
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

    snapshot_reply(result, Queue.drain(state))
  end

  def reset(%{status: status} = state) when status in [:paused, :blocked],
    do: {:reply, {:error, :continuation_pending}, state}

  def reset(%{status: :running} = state),
    do: {:reply, {:error, :busy}, state}

  def reset(%{continuation_config: config} = state) when not is_nil(config),
    do: ContinuationOps.reset(state)

  def reset(state), do: reset_snapshot(state)

  defp snapshot_reply({:error, %CheckpointError{reason: :superseded}} = error, state),
    do: {:stop, {:shutdown, :superseded}, error, Lifecycle.cancel_superseded(state)}

  defp snapshot_reply(:ok, %{snapshot_fence: {:fork_seed, _}} = state),
    do: {:reply, :ok, %{state | snapshot_fence: Fork.seed_fence(snapshot(state))}}

  defp snapshot_reply(result, state), do: {:reply, result, state}

  def reset_snapshot(state) do
    {result, state} = RuntimeCheckpoint.commit(clear_history(state), :agent, :ok, &snapshot/1)
    snapshot_reply(result, state)
  end

  def snapshot(state), do: snapshot(state, HistoryPage.accepted_rows(state))

  def snapshot(state, rows) do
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

  def clear_history(state) do
    %{
      state
      | history: [],
        history_index: HistoryPage.new([]),
        last_failure: nil,
        activity_run_id: nil,
        activities: [],
        usage: Usage.sum([]),
        output_guarded?: state.definition_output_guarded?
    }
  end

  def status(%{continuation_config: nil} = state),
    do: ExAgent.ServerPersistence.snapshot(state)

  def status(%{continuation_checkpoint: nil} = state),
    do:
      ExAgent.ServerPersistence.atomic(
        state.continuation_reference && state.continuation_reference.revision,
        nil
      )

  def status(state) do
    error =
      state.continuation_checkpoint_error ||
        checkpoint_error(state.continuation_checkpoint, :unconfirmed)

    ExAgent.ServerPersistence.atomic(error.revision, error)
  end

  # One CheckpointError shape for a pending atomic command, whichever operation
  # left it: a run, reset/2, abort/2 or a retry from checkpoint/2.
  def checkpoint_error(token, reason) do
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

  def run_checkpoint_error(
        token,
        {:error, %RunError{reason: {:continuation_checkpoint_failed, reason}}}
      ),
      do: checkpoint_error(token, reason)

  def run_checkpoint_error(token, {:error, %RunError{reason: reason}}),
    do: checkpoint_error(token, reason)

  def run_checkpoint_error(token, _), do: checkpoint_error(token, :unconfirmed)

  def unconfirmed_cancellation(mode, error) do
    %{mode: mode, status: :unconfirmed, revision: nil, error: error && Event.error_payload(error)}
  end

  def load_snapshot(nil, _),
    do: {:ok, %{history: [], usage: Usage.sum([]), revision: 0, absent: true}}

  def load_snapshot(store, id) do
    case Store.load_agent_snapshot(store, id) do
      {:ok, raw} ->
        with {:ok, snapshot} <- Snapshot.validate(raw, id), do: restore_snapshot(snapshot)

      {:error, :not_found} ->
        load_snapshot(nil, id)

      {:error, _} = error ->
        error
    end
  end

  def restore_snapshot(snapshot) do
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

  def restored_rows(restored, limit),
    do: AcceptedRows.trim(Map.get(restored, :accepted_rows) || [], limit)
end
