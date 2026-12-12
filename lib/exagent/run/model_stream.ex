defmodule ExAgent.Run.ModelStream do
  @moduledoc false
  # Streaming bridge for `stream_text`: bounded deltas, provisional partial
  # responses and progress while the model stream is consumed. Deltas reach
  # the run's sink only (`ExAgent.run_stream/3`, Server events).

  alias ExAgent.Model
  alias ExAgent.Message.{Response, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Run
  alias ExAgent.Run.{ModelRequest, OutputPreview, Result, StreamPartial}
  alias ExAgent.Run.StreamGuard.Rejection
  alias ExAgent.Tool.Identity

  def drive_stream(model, messages, settings, params, state) do
    preview = OutputPreview.new(state)

    params = %{
      params
      | tool_call_deltas: state.tool_call_deltas or match?(%{mode: :tool}, preview)
    }

    initial = %{
      partial: StreamPartial.new(),
      part_mode: if(state.on_progress && !state.on_stream_progress, do: :binary, else: :iodata),
      preview: preview,
      scope_snapshot: state.scope_snapshot,
      checkpoint_identity: nil,
      reusable_checkpoint?:
        is_function(state.on_stream_progress, 2) and is_nil(state.continuation) and
          not Enum.any?(state.capabilities, &is_struct(&1, ExAgent.Plan)),
      bytes: 0,
      chunks: 0,
      tool_fragment?: false
    }

    outcome =
      model
      |> Model.request_stream(messages, settings, params)
      |> Enum.reduce_while(initial, fn
        {type, chunk}, acc
        when type in [:text_delta, :commentary_delta, :thinking_delta] and is_binary(chunk) ->
          case stream_chunk(state, acc, chunk) do
            {:error, reason} ->
              {:halt, Run.fail(stream_partial(state, acc), reason)}

            :ok ->
              chunk = Retention.detach_binary(chunk)
              delta = {type, chunk}

              acc = %{
                acc
                | partial: StreamPartial.append(acc.partial, delta, acc.part_mode),
                  bytes: acc.bytes + byte_size(chunk),
                  chunks: acc.chunks + 1
              }

              acc = stream_progress(state, acc, delta)

              try do
                data = %{text: chunk}

                data =
                  if params.stream_guard != nil and type != :thinking_delta,
                    do: Map.put(data, :stream_checked?, true),
                    else: data

                Run.emit(state, type, data)

                preview =
                  if type == :text_delta,
                    do: OutputPreview.text(acc.preview, chunk, state),
                    else: acc.preview

                {:cont, %{acc | preview: preview}}
              catch
                :throw, :exagent_stream_cancelled ->
                  {:halt, Run.fail(stream_partial(state, acc), :cancelled)}
              end
          end

        # Argument previews (opt-in `tool_call_deltas: true`) never enter the
        # partial response; the terminal response carries the authoritative
        # tool calls. A malformed or oversized fragment is not previewed.
        {:tool_call_delta, %{index: index, fragment: fragment} = delta}, acc
        when is_integer(index) and index >= 0 and is_binary(fragment) ->
          if state.tool_call_deltas and byte_size(fragment) <= 65_536 do
            tool = if is_binary(delta[:name]), do: preview_tool(delta.name, params)
            fragment = Retention.detach_binary(fragment)
            Run.emit(state, :tool_call_delta, %{index: index, tool: tool, fragment: fragment})
          end

          {:cont,
           %{acc | preview: OutputPreview.tool(acc.preview, delta, state), tool_fragment?: true}}

        {:tool_call_delta, _}, acc ->
          {:cont, %{acc | preview: nil}}

        {:usage, %Usage{} = usage}, acc ->
          {usage, error} = Retention.retain_usage(usage)
          update = {:usage, usage}
          acc = %{acc | partial: StreamPartial.append(acc.partial, update, acc.part_mode)}
          ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage)
          acc = stream_progress(state, acc, update)
          if error, do: {:halt, Run.fail(stream_partial(state, acc), error)}, else: {:cont, acc}

        {:response, %Response{} = resp, final_model}, acc ->
          OutputPreview.flush(acc.preview, state)

          terminal =
            case ModelRequest.bounded_model_response(state, resp, final_model) do
              {:ok, resp, final_model} ->
                {:stream_response, resp, final_model, acc.scope_snapshot, true}

              error ->
                error
            end

          {:halt, terminal}

        {:error, %ExAgent.RequestError{reason: %Rejection{}} = error}, acc ->
          {:halt, {:stream_guard_rejected, stream_partial(state, acc), error}}

        {:error, reason}, acc ->
          failure = ModelRequest.request_failed(stream_partial(state, acc), reason)

          case failure do
            {:request_failed, failed,
             {:model_request_failed, %ExAgent.RequestError{reason: :context_overflow}} = error, _}
            when not is_nil(state.agent.context_overflow) and
                   (acc.chunks > 0 or acc.tool_fragment?) ->
              {:halt, Run.fail(failed, error)}

            _ ->
              {:halt, failure}
          end
      end)

    case outcome do
      %{} = acc -> ModelRequest.request_failed(stream_partial(state, acc), :incomplete_stream)
      terminal -> terminal
    end
  end

  defp preview_tool(name, params) do
    declared =
      Enum.find(params.function_tools, &(&1.name == name)) ||
        Enum.find(params.output_tools, &(&1.name == name))

    Identity.name(declared)
  end

  defp stream_chunk(state, acc, chunk) do
    limit = min(state.max_payload_bytes, 1_048_576)

    cond do
      byte_size(chunk) > 65_536 ->
        {:error, Retention.error(:stream, byte_size(chunk), 65_536)}

      acc.bytes + byte_size(chunk) > limit ->
        {:error, Retention.error(:stream, acc.bytes + byte_size(chunk), limit)}

      acc.chunks >= 4096 ->
        {:error,
         {:retention_limit_exceeded, %{boundary: :stream, chunks: acc.chunks + 1, limit: 4096}}}

      true ->
        :ok
    end
  end

  defp stream_progress(%{on_stream_progress: checkpoint} = state, acc, update)
       when is_function(checkpoint, 2) do
    captured = state |> partial_state(acc) |> Result.refresh_scope()

    # Plan and writer projections can change independently of the ledger.
    # For other runs the ledger and its coverage are the only moving fields.
    identity =
      if acc.reusable_checkpoint? and is_map(captured.scope_snapshot),
        do: {captured.scope_snapshot, captured.usage_status}

    base =
      unless identity && identity === acc.checkpoint_identity,
        do: Result.result(nil, captured, :running)

    checkpoint.(base, update)
    %{acc | scope_snapshot: captured.scope_snapshot, checkpoint_identity: identity}
  end

  defp stream_progress(state, acc, _update) do
    state =
      if is_function(state.on_progress, 1),
        do: stream_partial(state, acc),
        else: %{state | scope_snapshot: acc.scope_snapshot}

    captured = Result.progress(state)
    %{acc | scope_snapshot: captured.scope_snapshot}
  end

  defp stream_partial(state, acc) do
    state = partial_state(state, acc)
    %{state | pending_response: StreamPartial.response(acc.partial, state.pending_response)}
  end

  defp partial_state(state, acc) do
    %{
      state
      | scope_snapshot: acc.scope_snapshot,
        usage: Result.merge_usage(state.usage, acc.partial.usage),
        usage_status: :partial
    }
  end
end
