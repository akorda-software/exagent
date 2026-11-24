defmodule ExAgent.Run.ModelRequest do
  @moduledoc false
  # Model request admission, observed dispatch, bounded response acceptance,
  # after-model hooks and request failure accounting.

  alias ExAgent.Model
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Observability.OpenTelemetry, as: Observability
  alias ExAgent.Run
  alias ExAgent.Run.{Loop, ModelStream, Result}

  # Terminal responses that are not a usable answer. The run ends with
  # {:incomplete_response, finish} before after-model hooks, history or tools.
  @incomplete [:length, :content_filter, :unknown, :incomplete, :error]

  @doc false
  def incomplete_finish?(finish), do: finish in @incomplete

  def request_model(state) do
    id =
      if state.continuation_retry,
        do: state.continuation_retry["plan"]["new_request_id"],
        else: Run.new_id("model_request")

    admission =
      if state.continuation,
        do: :ok,
        else: ExecutionScope.admit_request(state.execution_scope, id, state.model)

    case admission do
      :ok ->
        state = %{
          state
          | model_request_id: id,
            admitted_requests: state.admitted_requests + 1
        }

        try do
          case ExAgent.Continuation.Writer.model_begin(state.continuation, state) do
            :ok ->
              perform_model_request(%{state | continuation_retry: nil, continuation_frame: nil})

            {:error, reason} ->
              Run.fail(state, reason)
          end
        after
          ExecutionScope.finish_request(state.execution_scope, id)
        end

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  defp perform_model_request(state) do
    Run.protect(state, fn ->
      messages = state.request_messages || state.messages

      {response, accounting} = observed_model_request(state, messages)

      case response do
        {:ok, %Response{finish_reason: finish} = response, model}
        when finish in @incomplete ->
          incomplete_response(state, response, model)

        {:ok, %Response{} = response, model} ->
          accept_response(state, response, model, accounting)

        {:stream_response, %Response{finish_reason: finish} = response, model, snapshot, _}
        when finish in @incomplete ->
          incomplete_response(%{state | scope_snapshot: snapshot}, response, model)

        {:stream_response, %Response{} = response, model, snapshot, _complete?} ->
          accept_response(%{state | scope_snapshot: snapshot}, response, model, accounting)

        {:error, %ExAgent.RunError{}} = error ->
          error
      end
    end)
  end

  defp observed_model_request(state, messages) do
    attrs =
      Observability.ids(state)
      |> Map.merge(Observability.model_attributes(state.observability, state.model))
      |> Map.put("exagent.run_step", state.run_step)

    operation = Observability.start(state.observability, :model, attrs, state.trace_context)

    Observability.within(operation, fn ->
      try do
        if operation do
          Observability.messages(operation, messages)
        end

        # The deadline or shared budget can be reached while waiting for the durable
        # intent ACK or observability callbacks. Check the reservation before dispatch.
        response =
          case ExecutionScope.check_reserved_request(
                 state.execution_scope,
                 state.model_request_id
               ) do
            :ok ->
              deadline = state.execution_scope.deadline

              state = %{
                state
                | settings: Model.attempt_settings(state.model, state.settings, deadline),
                  params: %{state.params | deadline: deadline}
              }

              if state.stream_text,
                do:
                  ModelStream.drive_stream(
                    state.model,
                    messages,
                    state.settings,
                    state.params,
                    state
                  ),
                else: request_sync(state, messages)

            {:error, reason} ->
              Run.fail(state, reason)
          end

        accounting =
          case response do
            {:ok, %Response{} = result, _} ->
              Observability.content(operation, :output, Response.text(result))

              ExecutionScope.record_usage(
                state.execution_scope,
                state.model_request_id,
                result.usage,
                true
              )

            {:stream_response, %Response{} = result, _, _, complete?} ->
              Observability.content(operation, :output, Response.text(result))

              ExecutionScope.record_usage(
                state.execution_scope,
                state.model_request_id,
                result.usage,
                complete?
              )

            _ ->
              :ok
          end

        if operation do
          Observability.model_result(
            operation,
            ExecutionScope.request_snapshot(state.execution_scope, state.model_request_id),
            state.model
          )
        end

        Observability.finish(operation, response)
        {response, accounting}
      catch
        kind, reason ->
          Observability.finish(operation, {:error, reason})
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    end)
  end

  defp request_sync(state, messages) do
    case Model.request(state.model, messages, state.settings, state.params) do
      {:ok, %Response{} = response, %_{} = model} ->
        bounded_model_response(state, response, model)

      {:error, reason} ->
        request_failed(state, reason)

      other ->
        request_failed(state, {:invalid_model_result, other})
    end
  rescue
    error -> request_failed(state, error)
  catch
    kind, reason -> request_failed(state, {kind, reason})
  end

  def bounded_model_response(state, response, model) do
    {usage, usage_error} = Retention.usage(response.usage)

    case Retention.check(response, state.max_payload_bytes, :response) do
      :ok when is_nil(usage_error) ->
        {:ok, response, model}

      check ->
        error = usage_error || elem(check, 1)
        ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage, true)
        omitted = Retention.omit_response(response, state.max_payload_bytes)
        Run.fail(%{state | model: model, pending_response: omitted}, error)
    end
  end

  # The same terminal as an adapter's RequestError {:incomplete_response, f}:
  # the bounded response is only diagnostic (pending_response), never history,
  # and after-model hooks cannot replace the provider's finish reason.
  defp incomplete_response(state, response, model) do
    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)
    response = snapshot_usage(state, response)

    state = %{
      state
      | model: model,
        request_messages: nil,
        pending_response: response,
        usage: Result.merge_usage(state.usage, response.usage),
        usage_status: if(response.usage, do: state.usage_status, else: :partial)
    }

    Run.fail(Result.refresh_scope(state), {:incomplete_response, response.finish_reason})
  end

  defp snapshot_usage(state, response) do
    case ExecutionScope.request_snapshot(state.execution_scope, state.model_request_id) do
      {:ok, snapshot} ->
        %{
          response
          | usage: snapshot.usage,
            payload_omitted: response.payload_omitted || snapshot.usage.payload_omitted
        }

      _ ->
        response
    end
  end

  defp accept_response(state, response, model, accounting) do
    # Release the model slot before hooks can delegate and before tools execute.
    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)

    response = snapshot_usage(state, response)

    state = %{
      state
      | model: model,
        request_messages: nil,
        pending_response: nil,
        usage: Result.merge_usage(state.usage, response.usage),
        usage_status: if(response.usage, do: state.usage_status, else: :partial)
    }

    state = Result.refresh_scope(state)
    confirmed_messages = state.messages

    with {:ok, response} <- identify_calls(response),
         :ok <- Retention.check(response, state.max_payload_bytes, :response),
         {:ok, slot} <-
           response_slots(
             state,
             state.messages,
             response,
             state.run_id,
             state.max_history_bytes,
             state.max_payload_bytes
           ) do
      state = %{state | tool_return_bytes: slot}
      state = %{state | messages: Run.append(state.messages, response)}
      state = Result.progress(state)

      case accounting do
        :ok ->
          Run.protect(state, fn ->
            transformed = ExAgent.Capabilities.after_model_request(state.capabilities, state)

            case effective_response(transformed, response, state) do
              {:ok, effective, transformed} ->
                Run.protect(transformed, fn ->
                  case ExecutionScope.check(transformed.execution_scope) do
                    :ok ->
                      case ExAgent.Continuation.Writer.model_done(
                             transformed.continuation,
                             transformed
                           ) do
                        :ok ->
                          Loop.handle_response(effective, transformed)

                        {:error, :invalid_checkpoint_response = reason} ->
                          pending =
                            Retention.omit_response(
                              effective,
                              transformed.max_payload_bytes,
                              :checkpoint
                            )

                          Run.fail(
                            %{
                              transformed
                              | messages: confirmed_messages,
                                pending_response: pending
                            },
                            reason
                          )

                        {:error, reason} ->
                          Run.fail(transformed, reason)
                      end

                    {:error, reason} ->
                      Run.fail(transformed, reason)
                  end
                end)

              {:error, reason} ->
                Run.fail(state, reason)
            end
          end)

        {:error, reason} ->
          Run.fail(state, reason)
      end
    else
      {:error, reason} ->
        # Invalid identity cannot be repaired by executing or inventing a
        # successful history. Keep the raw response separately for diagnosis.
        Run.fail(
          %{state | pending_response: Retention.omit_response(response, state.max_payload_bytes)},
          reason
        )
    end
  end

  defp effective_response(%Run{messages: messages} = transformed, original, confirmed)
       when is_list(messages) do
    with true <-
           Enum.all?(messages, fn
             %Request{parts: parts} when is_list(parts) -> true
             %Response{parts: parts} when is_list(parts) -> true
             _ -> false
           end),
         %Response{parts: parts} = response when is_list(parts) <- List.last(messages),
         true <- response == original or Enum.all?(parts, &valid_response_part?/1),
         {:ok, response} <- identify_calls(response) do
      # The hook controls content, not the provider's already reported bill or
      # finish reason. Neither is recomputed from transformed text/tools.
      response = %{response | usage: original.usage, finish_reason: original.finish_reason}

      transformed = %{
        transformed
        | messages: List.replace_at(messages, -1, response),
          usage: confirmed.usage,
          usage_status: confirmed.usage_status,
          scope_snapshot: confirmed.scope_snapshot
      }

      with {:ok, transformed} <- Loop.retained_transform(transformed, confirmed, true),
           :ok <- Retention.check(response, confirmed.max_payload_bytes, :response),
           {:ok, slot} <-
             response_slots(
               confirmed,
               Enum.drop(transformed.messages, -1),
               response,
               confirmed.run_id,
               confirmed.max_history_bytes,
               confirmed.max_payload_bytes
             ) do
        {:ok, response, Result.progress(%{transformed | tool_return_bytes: slot})}
      end
    else
      _ -> {:error, :invalid_model_response_transform}
    end
  end

  defp effective_response(_, _, _), do: {:error, :invalid_model_response_transform}

  defp response_slots(state, messages, response, run_id, history_limit, payload_limit) do
    if state.continuation_version in [10, 11],
      do: Retention.durable_slots(messages, response, run_id, history_limit, payload_limit),
      else: Retention.slots(messages, response, run_id, history_limit, payload_limit)
  end

  defp valid_response_part?(%Part.Text{content: text}), do: is_binary(text)
  defp valid_response_part?(%Part.Thinking{content: text}), do: is_binary(text)
  defp valid_response_part?(%Part.ToolCall{tool_name: name}), do: is_binary(name)
  defp valid_response_part?(_), do: false

  def request_failed(state, %ExAgent.RequestError{} = reason) do
    model = if is_struct(reason.model), do: reason.model, else: state.model
    state = %{state | model: model, usage_status: :partial}
    reason = %{reason | model: nil}

    case reason.partial_response do
      %Response{} = raw ->
        # The adapter's partial response replaces the provisional request snapshot.
        {bounded_usage, _} = Retention.usage(raw.usage)

        response =
          if Retention.check(raw, state.max_payload_bytes, :response) == :ok,
            do: %{raw | usage: bounded_usage},
            else: Retention.omit_response(raw, state.max_payload_bytes)

        previous = if state.pending_response, do: state.pending_response.usage, else: nil
        usage = replace_request_usage(state.usage, previous, response.usage)
        state = %{state | pending_response: response, usage: usage}
        fail_model_request(state, %{reason | partial_response: response}, response.usage)

      _ ->
        fail_model_request(state, %{reason | partial_response: nil})
    end
  end

  # A bare reason, an exception or a throw from a custom model has the single
  # model failure shape of a run.
  def request_failed(state, reason),
    do: request_failed(state, ExAgent.RequestError.wrap(reason))

  defp fail_model_request(state, reason, usage \\ nil) do
    ExecutionScope.record_usage(state.execution_scope, state.model_request_id, usage, false)
    ExecutionScope.finish_request(state.execution_scope, state.model_request_id)

    cond do
      # The provider answered: its incomplete terminal outranks the deadline.
      match?(%ExAgent.RequestError{reason: {:incomplete_response, _}}, reason) ->
        Run.fail(state, reason.reason)

      ExecutionScope.remaining_timeout(state.execution_scope, :infinity) == 0 ->
        Run.fail(state, :deadline_exceeded)

      true ->
        Run.fail(state, {:model_request_failed, reason})
    end
  end

  defp identify_calls(%Response{} = response) do
    parts =
      Enum.map(response.parts, fn
        %Part.ToolCall{tool_call_id: nil} = call -> %{call | tool_call_id: Run.new_id("call")}
        part -> part
      end)

    response = %{response | parts: parts}
    with :ok <- Response.validate_tool_call_ids(response), do: {:ok, response}
  end

  defp replace_request_usage(acc, _previous, nil), do: acc

  defp replace_request_usage(acc, nil, current), do: Result.merge_usage(acc, current)

  defp replace_request_usage(acc, previous, current) do
    negative = %Usage{
      input_tokens: -(previous.input_tokens || 0),
      output_tokens: -(previous.output_tokens || 0),
      details: negate_details(previous.details)
    }

    acc |> Result.merge_usage(negative) |> Result.merge_usage(current)
  end

  defp negate_details(details) do
    Map.new(details, fn {key, value} ->
      {key,
       cond do
         is_number(value) -> -value
         is_map(value) -> negate_details(value)
         true -> value
       end}
    end)
  end
end
