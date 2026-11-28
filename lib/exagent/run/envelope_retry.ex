defmodule ExAgent.Run.EnvelopeRetry do
  @moduledoc false

  alias ExAgent.{ExecutionScope, RequestError, Retention, Run}
  alias ExAgent.Continuation.{ToolEvidence, Writer}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope

  @notice ~s(The tool batch was rejected. Resend every call with exactly {"arguments": {...}} and put all declared parameters inside the arguments object.)

  def malformed?(%Response{} = response),
    do: Enum.any?(response.parts, &Envelope.raw?/1)

  def reason,
    do:
      {:model_request_failed, %RequestError{provider: :req_llm, reason: :invalid_tool_arguments}}

  def handle(state, response, accounting) do
    calls = Response.tool_calls(response)

    case charge(state, calls) do
      {:ok, charged} -> correct(state, charged, response, calls, accounting)
      {:error, failure} -> Run.ModelRequest.request_error(state, failure, accounting)
    end
  end

  defp correct(state, charged, response, calls, accounting) do
    with :ok <- accounting,
         :ok <- ExecutionScope.check(state.execution_scope),
         {:ok, charged} <- retain_response(charged, response) do
      Run.protect(state, fn ->
        next = Run.append_returns(charged, Enum.map(calls, &correction/1))

        case Writer.model_retry(next.continuation, next, response) do
          :ok ->
            Run.emit(next, :model_response, %{response: response})
            Run.finish_step(next, :retry)
            {:next_step, %{next | continuation_frame: nil}}

          {:error, failure} ->
            Run.fail(state, failure)
        end
      end)
    else
      {:error, failure} -> Run.fail(state, failure)
    end
  end

  def charge(%{continuation_version: version}, _calls) when version in [10, 11],
    do: {:error, reason()}

  def charge(state, calls) do
    output_names = MapSet.new(state.params.output_tools, & &1.name)

    # An output call owns the batch in ToolBatch. A correction spends one
    # output retry, or one tool retry per distinct name in a function batch.
    if Enum.any?(calls, &MapSet.member?(output_names, &1.tool_name)) do
      if state.output_retries_used < state.agent.output_retries,
        do: {:ok, %{state | output_retries_used: state.output_retries_used + 1}},
        else: {:error, reason()}
    else
      names = calls |> Enum.map(& &1.tool_name) |> Enum.uniq()

      limits =
        Map.new(names, fn name ->
          max =
            if tool = state.prepared_tools[name],
              do: tool.max_retries,
              else: ToolEvidence.unknown_tool_retries()

          {name, %{"max_retries" => max}}
        end)

      controls = Enum.map(names, &{&1, :validation_error, true, :invalid_tool_arguments})

      case ToolEvidence.reduce(controls, state.tool_retries, limits) do
        {retries, nil} -> {:ok, %{state | tool_retries: retries}}
        {_, _} -> {:error, reason()}
      end
    end
  end

  defp retain_response(%{continuation_frame: %{"cursor" => "response"}} = state, _response),
    do: {:ok, state}

  defp retain_response(state, response) do
    size = Retention.appended_history_bytes(state.messages, response)

    with :ok <- Retention.check_bytes(size, state.max_history_bytes, :history),
         do: {:ok, Run.append_message(state, response)}
  end

  defp correction(call) do
    %Part.Retry{
      tool_name: call.tool_name,
      tool_call_id: call.tool_call_id,
      content: @notice
    }
  end
end
