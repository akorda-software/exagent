defmodule ExAgent.Continuation.Writer.Checkpoints do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Retention, Store}
  alias ExAgent.Continuation.{Checkpoint, Frame, HandoffJournal, Lease, Record, Retry, Transition}

  alias ExAgent.Continuation.Writer.{Config, Delegation}
  alias ExAgent.Message.Usage
  alias ExAgent.Server.{AcceptedRows, Snapshot}

  def record_metadata(record, config, token) do
    %{
      token: token,
      max_bytes: Map.get(config, :max_checkpoint_bytes, Record.max_bytes()),
      record_bytes: if(record, do: Retention.bytes(record), else: 0),
      record_json_bytes: if(record, do: byte_size(Jason.encode!(record)), else: 0),
      historical_uncertainty: if(record, do: Retry.summary(record["execution"])),
      effect_attempts:
        if(record,
          do:
            Enum.frequencies_by(
              Enum.filter(
                Map.values(record["execution"]["effects"]),
                &(&1["intent"]["payload"]["phase"] in ~w(dispatch model_dispatch))
              ),
              & &1["intent"]["kind"]
            ),
          else: %{}
        )
    }
  end

  def confirmed_snapshot(s) do
    projection =
      case s.record do
        %{
          "record_version" => 1,
          "execution" => %{"state" => "failed"},
          "snapshot" => %{"message_history" => history} = snapshot
        } ->
          {:failed_turn, history, snapshot["accepted_rows"] || []}

        %{"snapshot" => %{"accepted_rows" => [_ | _] = rows, "message_history" => history}} ->
          {history, rows}

        _ ->
          {nil, []}
      end

    {:reply, {Config.snapshot_fence(s.record), projection}, s}
  end

  def pending(s) do
    token =
      case s.checkpoint.pending do
        nil -> nil
        {expected, command} -> token(s.config, expected, command)
      end

    {:reply, record_metadata(s.record, s.config, token), s}
  end

  def with_pause_trace(data, nil), do: data

  def with_pause_trace(data, ids), do: Map.put(data, "pause_trace", ids)

  def checkpoint(s, run, cursor) do
    with {:ok, progress} <- frame_progress(s, run, cursor) do
      payload = worker(s, %{"snapshot" => snapshot(run, s), "progress" => progress})

      case write_node(s, run, "checkpoint", payload) do
        {{:ok, _}, s} -> {:ok, s}
        {{:error, reason}, s} -> {:error, reason, s}
      end
    else
      {:error, reason} -> {:error, reason, s}
    end
  end

  def frame_progress(s, run, cursor) do
    runtime = s.record["execution"]["progress"]["runtime"]
    previous = Frame.node(runtime, run.run_id)

    previous_tools =
      if previous["model_request_id"] == run.model_request_id or run.continuation_retry,
        do: previous["selected_tools"],
        else: %{}

    with :ok <- HandoffJournal.check_model(run, run.model),
         {:ok, frame} <-
           Frame.capture(
             run,
             Delegation.node_config(s, run.run_id),
             cursor,
             Map.get(runtime, "children", %{}),
             previous_tools
           ),
         :ok <- same_binding(previous, frame) do
      frame = Map.put(frame, "permissions", previous["permissions"])

      frame =
        if cursor == "batch" and previous["model_request_id"] == frame["model_request_id"],
          do: Map.put(frame, "outcomes", previous["outcomes"]),
          else: frame

      runtime = Frame.put_node(runtime, run.run_id, frame)

      runtime =
        if run.parent_run_id,
          do: put_in(runtime, ["children", run.run_id, "snapshot"], capture_snapshot(run, s)),
          else: runtime

      with {:ok, scope} <- ExecutionScope.export_tree(s.scope) do
        {:ok,
         Map.put(s.record["execution"]["progress"], "runtime", Frame.with_scope(runtime, scope))}
      end
    end
  end

  defp same_binding(previous, current) do
    if ExAgent.Model.binding_match?(Map.get(previous, "model_binding"), current["model_binding"]),
      do: :ok,
      else: {:error, :continuation_model_binding_changed}
  end

  def write(s, operation, payload),
    do: write(s, s.record["revision"], operation, payload, s.record["record_id"])

  def write_node(s, %{parent_run_id: parent, run_id: id}, "checkpoint", payload)
      when not is_nil(parent),
      do: write(s, "node_checkpoint", Map.put(payload, "node_id", id))

  def write_node(s, _, operation, payload), do: write(s, operation, payload)

  def write(s, expected, operation, payload, lifetime) do
    command = Checkpoint.runtime_command(lifetime, operation, payload)

    command =
      if Map.has_key?(payload, "pause_trace") or
           match?(%{"snapshot" => %{"accepted_rows" => [_ | _]}}, payload) do
        {fitted, _} = fit_checkpoint_data(command, &check_command_capacity(s, expected, &1))
        fitted
      else
        command
      end

    write_command(s, expected, command)
  end

  def write_command(s, expected, command) do
    with :ok <- writable_lease(s, command["operation"]) do
      persist_command(s, expected, command)
    else
      {:error, _} = error -> {error, s}
    end
  end

  defp writable_lease(s, operation) do
    case Lease.check(s.lease) do
      {:error, :deadline_exceeded} when operation == "job_refuse_request" -> :ok
      result -> result
    end
  end

  defp persist_command(s, expected, command) do
    # A dirty command is bounded before being retained; an oversized future
    # outcome leaves its previously committed intent unresolved, never replayable.
    if Retention.bytes(token(s.config, expected, command)) > checkpoint_limit(s) or
         byte_size(Jason.encode!(command)) > Record.max_bytes() do
      {{:error, :continuation_frame_limit}, s}
    else
      {reply, checkpoint} = Checkpoint.write(s.checkpoint, expected, command)
      s = %{s | checkpoint: checkpoint}

      case reply do
        {:ok, %{record: record}} ->
          {reply, %{s | record: record}}

        {:error, :follow_up_not_pending} ->
          {reply, %{s | checkpoint: %{checkpoint | pending: nil, error: nil}}}

        {:error, :lease_expired} ->
          reason =
            case Lease.check(s.lease) do
              {:error, :deadline_exceeded} -> :deadline_exceeded
              _ -> :continuation_lease_expired
            end

          {{:error, reason}, %{s | checkpoint: %{checkpoint | pending: nil}}}

        {:error, reason} ->
          s = if reason in [:conflict, :stale_owner], do: observe_cancellation(s), else: s

          if s.record["execution"]["state"] == "cancelled",
            do: {{:error, :cancelled}, s},
            else: {{:error, {:continuation_checkpoint_failed, Retention.reason(reason)}}, s}
      end
    end
  end

  # A failed CAS can be superseded by an operator's confirmed cancellation of
  # this run. Discard the rejected command only after checking the close receipt.
  def observe_cancellation(
        %{
          record: %{
            "record_id" => id,
            "revision" => previous,
            "execution" => %{"run_id" => run, "state" => "claimed"}
          },
          checkpoint: %{error: error}
        } = s
      )
      when error in [nil, :conflict, :stale_owner] do
    # An invalid acknowledgment or an unresolved persistence failure still
    # needs its exact retry token, even if a later read finds a terminal run.
    with {:ok, %{"record_id" => ^id} = record} <-
           Store.load_record(s.config.store, :agent, s.config.id),
         {^run, "cancelled", revision} when revision > previous <-
           Record.cancellation_evidence(record) do
      %{s | record: record, checkpoint: %{s.checkpoint | pending: nil, error: nil}}
    else
      _ -> s
    end
  end

  def observe_cancellation(s), do: s

  def tool_command_capacity(s, operation, payload) do
    with :ok <- command_capacity(s, operation, payload), do: {:ok, s}
  end

  def outcome_capacity(s, payload) do
    command_capacity(s, "outcome", payload)
  end

  def command_capacity(s, operation, payload) do
    candidate = Checkpoint.runtime_command(s.record["record_id"], operation, payload)

    {_, result} =
      fit_checkpoint_data(candidate, &check_command_capacity(s, s.record["revision"], &1))

    result
  end

  defp check_command_capacity(s, expected, candidate) do
    with :ok <- Lease.check(s.lease),
         :ok <-
           Retention.check(
             token(s.config, expected, candidate),
             checkpoint_limit(s),
             :checkpoint
           ),
         {:ok, _} <-
           Transition.apply(
             s.record,
             {s.config.store.namespace, :agent, s.config.id},
             expected,
             candidate,
             s.record["updated_at"]
           ) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  # Resolve sizing failures for optional data before CAS so retries reuse the
  # exact dispatched payload.
  defp fit_checkpoint_data(%{"payload" => %{"pause_trace" => _} = payload} = command, check) do
    result = check.(command)

    if projection_capacity_error?(result, command),
      do: fit_accepted_rows(%{command | "payload" => Map.delete(payload, "pause_trace")}, check),
      else: {command, result}
  end

  defp fit_checkpoint_data(command, check), do: fit_accepted_rows(command, check)

  def fit_accepted_rows(command, check) do
    result = check.(command)

    case command do
      %{"payload" => %{"snapshot" => %{"accepted_rows" => [_ | _]} = snapshot}} ->
        if projection_capacity_error?(result, command) do
          command =
            put_in(command, ["payload", "snapshot"], Map.delete(snapshot, "accepted_rows"))

          {command, check.(command)}
        else
          {command, result}
        end

      _ ->
        {command, result}
    end
  end

  defp projection_capacity_error?({:error, :record_limit}, _), do: true

  defp projection_capacity_error?(
         {:error, {:retention_limit_exceeded, %{boundary: :checkpoint}}},
         _
       ),
       do: true

  defp projection_capacity_error?({:error, :invalid_command}, command),
    do: byte_size(Jason.encode!(command)) > Record.max_bytes()

  defp projection_capacity_error?(_, _), do: false

  def checkpoint_limit(s), do: Map.get(s.config, :max_checkpoint_bytes, Record.max_bytes())

  def token(config, expected, command),
    do: Checkpoint.token(config.store.namespace, config.id, expected, command)

  def snapshot(run, s) do
    if run.parent_run_id, do: s.record["snapshot"], else: capture_snapshot(run, s)
  end

  def capture_snapshot(run, s, terminal \\ nil, seed \\ nil) do
    progress = if s.record, do: s.record["execution"]["progress"], else: %{}

    base =
      case progress["conversation_usage"] do
        nil -> s.config[:snapshot_base_usage]
        data -> Usage.from_map!(data)
      end

    usage =
      case ExecutionScope.snapshot(run.execution_scope) do
        {:ok, totals} -> totals.usage
        _ -> run.usage
      end

    usage = if base && is_nil(run.parent_run_id), do: Usage.add(base, usage), else: usage
    {usage, _} = Retention.usage(usage)

    history = ExAgent.Run.Handoff.messages(run)
    saved = if s.record && is_nil(run.parent_run_id), do: s.record["snapshot"], else: seed

    guarded =
      if match?(%{"output_guarded" => true}, saved) or
           not is_nil(run.continuation_guardrail_policy) or
           (is_nil(run.parent_run_id) and
              AcceptedRows.guarded_definition?(ExAgent.Run.Handoff.agent(run))) do
        true
      else
        s.config[:snapshot_output_guarded] || false
      end

    rows = accepted_rows(saved, history, run, s.config, terminal, guarded)

    Snapshot.new(
      agent_id: s.config.id,
      history: history,
      usage: usage,
      revision: Map.get(progress, "snapshot_revision_base", 0) + run.run_step,
      metadata: Map.get(s.config, :snapshot_metadata, %{}),
      output_guarded: guarded,
      accepted_rows: if(rows != [], do: rows)
    )
    |> Record.snapshot_data()
  end

  defp accepted_rows(saved, history, run, config, terminal, true) do
    limit = config[:snapshot_history_limit] || ExAgent.Run.Handoff.history_limit(run)
    rows = if saved, do: saved["accepted_rows"] || [], else: []
    rows = AcceptedRows.matching(rows, saved && saved["message_history"], history)

    case terminal do
      {:accepted, output} ->
        result = %{retention: %{max_payload_bytes: run.max_payload_bytes}}
        AcceptedRows.add(rows, length(history) - 1, output, result, limit)

      nil ->
        AcceptedRows.trim(rows, limit)
    end
  end

  defp accepted_rows(_, _, _, _, _, _), do: []

  def worker(s, payload),
    do: Map.merge(Map.take(s.record["execution"], ~w(owner_id attempt_id fence)), payload)

  def elapsed(s), do: max(System.monotonic_time(:millisecond) - s.started_at, 0)

  def ok({:ok, _}), do: :ok

  def ok(error), do: error

  def ref(nil, _), do: nil

  def ref(record, config), do: Record.runtime_reference(record, config.id)
end
