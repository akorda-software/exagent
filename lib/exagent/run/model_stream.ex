defmodule ExAgent.Run.ModelStream do
  @moduledoc false
  # Streaming bridge for `stream_text`: bounded deltas, provisional partial
  # responses and progress while the model stream is consumed. Deltas reach
  # the run's sink only (`ExAgent.run_stream/3`, Server events).

  alias ExAgent.Model
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Run
  alias ExAgent.Run.{ModelRequest, OutputPreview, Result}
  alias ExAgent.Tool.Identity

  def drive_stream(model, messages, settings, params, state) do
    preview = OutputPreview.new(state)

    params = %{
      params
      | tool_call_deltas: state.tool_call_deltas or match?(%{mode: :tool}, preview)
    }

    initial = %{
      text: [],
      thinking: [],
      usage: nil,
      preview: preview,
      scope_snapshot: state.scope_snapshot,
      bytes: 0,
      chunks: 0,
      tool_fragment?: false
    }

    outcome =
      model
      |> Model.request_stream(messages, settings, params)
      |> Enum.reduce_while(initial, fn
        {:text_delta, chunk}, acc when is_binary(chunk) ->
          case stream_chunk(state, acc, chunk) do
            {:error, reason} ->
              {:halt, Run.fail(stream_partial(state, acc), reason)}

            :ok ->
              acc = %{acc | text: [chunk | acc.text]}
              acc = %{acc | bytes: acc.bytes + byte_size(chunk), chunks: acc.chunks + 1}
              acc = stream_progress(state, acc)

              try do
                Run.emit(state, :text_delta, %{text: chunk})
                {:cont, %{acc | preview: OutputPreview.text(acc.preview, chunk, state)}}
              catch
                :throw, :exagent_stream_cancelled ->
                  {:halt, Run.fail(stream_partial(state, acc), :cancelled)}
              end
          end

        # Argument previews (opt-in `tool_call_deltas: true`) never enter the
        # partial response; the terminal response carries the authoritative
        # tool calls. A malformed or oversized fragment is not previewed.
        {:tool_call_delta, %{index: index, fragment: fragment} = delta}, acc
        when is_integer(index) and is_binary(fragment) ->
          if state.tool_call_deltas and byte_size(fragment) <= 65_536 do
            tool = if is_binary(delta[:name]), do: preview_tool(delta.name, params)
            Run.emit(state, :tool_call_delta, %{index: index, tool: tool, fragment: fragment})
          end

          {:cont,
           %{acc | preview: OutputPreview.tool(acc.preview, delta, state), tool_fragment?: true}}

        {:tool_call_delta, _}, acc ->
          {:cont, %{acc | preview: nil}}

        {:usage, %Usage{} = usage}, acc ->
          {usage, error} = Retention.usage(usage)
          acc = %{acc | usage: usage}
          ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage)
          acc = stream_progress(state, acc)
          if error, do: {:halt, Run.fail(stream_partial(state, acc), error)}, else: {:cont, acc}

        {:thinking_delta, chunk}, acc when is_binary(chunk) ->
          case stream_chunk(state, acc, chunk) do
            {:error, reason} ->
              {:halt, Run.fail(stream_partial(state, acc), reason)}

            :ok ->
              acc = %{acc | thinking: [chunk | acc.thinking]}
              acc = %{acc | bytes: acc.bytes + byte_size(chunk), chunks: acc.chunks + 1}
              acc = stream_progress(state, acc)
              Run.emit(state, :thinking_delta, %{text: chunk})
              {:cont, acc}
          end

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
        {:error, Retention.error(:stream, acc.chunks + 1, 4096)}

      true ->
        :ok
    end
  end

  defp stream_progress(state, acc) do
    state =
      if is_function(state.on_progress, 1),
        do: stream_partial(state, acc),
        else: %{state | scope_snapshot: acc.scope_snapshot}

    captured = Result.progress(state)
    %{acc | scope_snapshot: captured.scope_snapshot}
  end

  defp stream_partial(state, %{text: [], thinking: [], usage: nil} = acc),
    do: %{state | usage_status: :partial, scope_snapshot: acc.scope_snapshot}

  defp stream_partial(state, acc) do
    response = %Response{
      parts:
        [%Part.Text{content: acc.text |> Enum.reverse() |> IO.iodata_to_binary()}] ++
          if(acc.thinking == [],
            do: [],
            else: [
              %Part.Thinking{content: acc.thinking |> Enum.reverse() |> IO.iodata_to_binary()}
            ]
          ),
      usage: acc.usage
    }

    %{
      state
      | pending_response: response,
        scope_snapshot: acc.scope_snapshot,
        usage: Result.merge_usage(state.usage, acc.usage),
        usage_status: :partial
    }
  end
end
