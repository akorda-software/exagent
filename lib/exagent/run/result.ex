defmodule ExAgent.Run.Result do
  @moduledoc false
  # Result-shaped projections of a run: the result map (with continuation and
  # retention measurements), progress snapshots and the scope accounting refresh.

  alias ExAgent.Message.Usage
  alias ExAgent.Continuation.{ScopeLedger, Writer}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Run
  alias ExAgent.Run.Handoff
  alias ExAgent.UsageCoverage

  def merge_usage(%Usage{} = acc, nil), do: acc

  def merge_usage(%Usage{} = acc, %Usage{} = resp), do: Usage.add(acc, resp)

  def progress(state) do
    state = refresh_scope(state)
    if is_function(state.on_progress, 1), do: notify_progress(state, result(nil, state, :running))
    state
  end

  def notify_progress(%Run{on_progress: fun}, result) when is_function(fun, 1) do
    fun.(result)
  rescue
    _ -> :ok
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    _, _ -> :ok
  end

  def notify_progress(_, _), do: :ok

  def refresh_scope(%Run{execution_scope: %ExecutionScope{} = scope} = state) do
    case ExecutionScope.snapshot(scope) do
      {:ok, snapshot} ->
        %{
          state
          | usage: snapshot.usage,
            usage_status: snapshot.usage_status,
            scope_snapshot: snapshot
        }

      _ ->
        accounting = UsageCoverage.incomplete(state.usage)

        snapshot =
          case state.scope_snapshot do
            %{usage: usage} = snapshot ->
              Map.merge(snapshot, UsageCoverage.incomplete(usage))

            other ->
              other
          end

        %{
          state
          | usage_status: accounting.usage_status,
            usage: accounting.usage,
            scope_snapshot: snapshot
        }
    end
  end

  def refresh_scope(state), do: state

  def failure(state, :cancelled) do
    # A late provider reply can have reached the live accumulator. The
    # cancellation closed the durable turn at the last confirmed snapshot.
    run_id = state.run_id

    with pid when is_pid(pid) <- state.continuation,
         %{
           "record_version" => 1,
           "execution" => %{
             "state" => "cancelled",
             "run_id" => ^run_id,
             "progress" => %{"runtime" => %{"scope" => scope} = frame}
           },
           "snapshot" => %{"message_history" => history}
         } <- Writer.confirmed_record(pid),
         {:ok, messages} <- ExAgent.Message.from_json(history) do
      counts = scope["nodes"][run_id] || scope

      usage =
        case ScopeLedger.usage(scope, run_id) do
          {:ok, confirmed} -> Usage.partial(confirmed)
          {:error, _} -> Usage.qualify(nil)
        end

      result(
        nil,
        %{
          state
          | messages: messages,
            handoff_history: nil,
            first_new_message_index: frame["first_new_message_index"],
            pending_response: nil,
            scope_snapshot: nil,
            admitted_requests: counts["requests"],
            tool_calls: counts["tools"],
            usage: usage,
            usage_status: :partial
        },
        :cancelled
      )
    else
      _ -> result(nil, state, :cancelled)
    end
  end

  def failure(state, _), do: result(nil, state, :failed)

  def result(output, %Run{} = state, status) do
    messages = Handoff.messages(state)

    messages =
      if state.reconciled_response_index && status not in [:succeeded, :paused],
        do: List.delete_at(messages, state.reconciled_response_index),
        else: messages

    new = Enum.drop(messages, Handoff.origin_index(state))

    result = %{
      output: output,
      plan: ExAgent.Plan.result(state),
      output_name: if(status == :succeeded, do: state.output_name),
      messages: messages,
      new_messages: new,
      run_step: state.run_step,
      # The (possibly updated) model struct, so stateful models (e.g. the
      # script-driven Test) can be threaded across runs by the runtime layer.
      model: Handoff.model(state),
      handoff_target: state.handoff_target,
      run_id: state.run_id,
      root_run_id: state.root_run_id || state.run_id,
      parent_run_id: state.parent_run_id,
      model_request_id: state.model_request_id,
      status: status,
      pending_response: state.pending_response,
      request_count: state.admitted_requests,
      tool_calls: state.tool_calls
    }

    accounting =
      state.scope_snapshot || UsageCoverage.project(state.usage, state.usage_status == :complete)

    result
    |> Map.merge(accounting)
    |> continuation_result(state)
    |> retention_metrics(state)
    |> then(fn projection ->
      if status == :running, do: projection, else: ExAgent.Result.from_terminal(projection)
    end)
  end

  defp continuation_result(result, %{continuation: nil}), do: result

  defp continuation_result(result, state) do
    result = Map.put(result, :attempt_id, state.attempt_id)

    result =
      case ExAgent.Continuation.Writer.reference(state.continuation) do
        %{} = reference ->
          Map.put(result, :continuation, Map.put(reference, :attempt_id, state.attempt_id))

        _ ->
          result
      end

    case ExAgent.Continuation.Writer.pending(state.continuation) do
      %{token: token, max_bytes: limit, record_bytes: rb, record_json_bytes: jb} = metadata ->
        result
        |> Map.put(:continuation_checkpoint, token)
        |> Map.put(:max_checkpoint_bytes, limit)
        |> Map.put(:continuation_retention, %{record_bytes: rb, record_json_bytes: jb})
        |> Map.put(:effect_attempts, Map.get(metadata, :effect_attempts, %{}))
        |> then(fn result ->
          if metadata[:historical_uncertainty],
            do: Map.put(result, :historical_uncertainty, metadata.historical_uncertainty),
            else: result
        end)

      _ ->
        result
    end
  end

  defp retention_metrics(result, state) do
    measurements = %{
      version: 1,
      measurement: :erlang_external_term,
      data_bytes: data_bytes(result),
      history_bytes: Retention.history_bytes(result.messages),
      max_history_bytes: Handoff.history_limit(state),
      max_payload_bytes: state.max_payload_bytes,
      control_reserve_bytes: Retention.control_bytes()
    }

    measurements =
      if Map.has_key?(result, :continuation_checkpoint) do
        measurements
        |> Map.merge(result.continuation_retention)
        |> Map.merge(%{
          checkpoint_bytes:
            if(result.continuation_checkpoint,
              do: Retention.bytes(result.continuation_checkpoint),
              else: 0
            ),
          max_checkpoint_bytes: result.max_checkpoint_bytes
        })
      else
        measurements
      end

    result |> Map.delete(:continuation_retention) |> Map.put(:retention, measurements)
  end

  def with_pending_response(result, response) do
    result = %{result | pending_response: response}
    put_in(result.retention.data_bytes, data_bytes(result))
  end

  defp data_bytes(result) do
    data =
      Map.take(result, [
        :output,
        :messages,
        :new_messages,
        :pending_response,
        :usage,
        :continuation_checkpoint
      ])

    Retention.bytes(if(result.plan, do: Map.put(data, :plan, result.plan), else: data))
  end
end
