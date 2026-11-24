defmodule ExAgent.Run.Loop do
  @moduledoc false
  # Step driver: prepares tools and request parameters, advances steps under
  # limits and capability hooks, and dispatches each model response.

  alias ExAgent.{Model, ModelRequestParameters, Tool}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.ExecutionScope
  alias ExAgent.Retention
  alias ExAgent.Run
  alias ExAgent.Run.{ModelRequest, Output, Result, ToolBatch}

  @final_step_instruction "The step limit has been reached and tools can no longer be called. " <>
                            "Give your final answer now with the information you already have."

  def prepare_agent_tools(declared, outputs) do
    Enum.reduce_while(declared, {:ok, %{}}, fn tool, {:ok, tools} ->
      cond do
        Map.has_key?(tools, tool.name) or Enum.any?(outputs, &(&1.name == tool.name)) ->
          {:halt, {:error, {:duplicate_tool_name, tool.name}}}

        true ->
          case Tool.prepare(tool) do
            {:ok, tool} -> {:cont, {:ok, Map.put(tools, tool.name, tool)}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
      end
    end)
  rescue
    error -> {:error, {:execution_failed, error}}
  end

  def prepare_run(state) do
    {mode, outputs, allow_text, object} = Output.output_config(state.agent)

    case prepare_agent_tools(state.agent.tools, outputs) do
      {:ok, tools} ->
        selected? = state.continuation_frame && state.run_step > 0
        tools = if selected?, do: state.prepared_tools, else: tools

        params = %ModelRequestParameters{
          function_tools:
            if(selected?,
              do: Map.values(tools),
              else: Enum.map(state.agent.tools, &Map.fetch!(tools, &1.name))
            ),
          output_tools: outputs,
          output_mode: mode,
          output_object: object,
          allow_text_output: allow_text,
          instructions: state.agent.instructions
        }

        state = %{state | params: params, prepared_tools: tools}

        case {state.continuation_frame, state.continuation_retry} do
          {%{"cursor" => "request"}, %{} = retry} ->
            prepare_model_retry(state, retry)

          {%{"cursor" => cursor}, _} when cursor in ["response", "batch"] ->
            case Output.prepare_request_output(state) do
              {:ok, state} -> handle_response(List.last(state.messages), state)
              {:error, reason} -> Run.fail(state, reason)
            end

          _ ->
            drive(state)
        end

      {:error, reason} ->
        Run.fail(state, reason)
    end
  end

  defp prepare_model_retry(state, retry) do
    with true <- state.run_step < state.max_steps,
         :ok <- check_usage_limits(state),
         {:ok, state} <- ExAgent.Continuation.RequestData.restore(state, retry["data"]) do
      state = %{
        state
        | run_step: state.run_step + 1,
          params: %{state.params | idempotency_key: retry["plan"]["idempotency_key"]}
      }

      Run.emit(state, :run_step_started, %{step: state.run_step})
      request_step(state)
    else
      false -> Run.fail(state, {:max_steps_exceeded, state.max_steps})
      {:error, reason} -> Run.fail(state, reason)
    end
  end

  def retained_transform(transformed, confirmed, response_transform? \\ false) do
    transformed = %{
      transformed
      | max_payload_bytes: confirmed.max_payload_bytes,
        max_history_bytes: confirmed.max_history_bytes,
        tool_return_bytes: confirmed.tool_return_bytes,
        pending_response: confirmed.pending_response,
        continuation: confirmed.continuation,
        continuation_frame: confirmed.continuation_frame
    }

    prefix =
      if response_transform?, do: Enum.drop(confirmed.messages, -1), else: confirmed.messages

    with true <- Enum.take(transformed.messages, length(prefix)) == prefix,
         :ok <- Retention.check(transformed.messages, confirmed.max_history_bytes, :hook),
         :ok <-
           Retention.check(transformed.request_messages, confirmed.max_history_bytes, :projection),
         true <- Retention.executable?(transformed.messages) do
      {:ok, transformed}
    else
      false -> {:error, :invalid_canonical_history_transform}
      error -> error
    end
  end

  def drive(%Run{run_step: step, max_steps: max} = state) when step >= max,
    do: Run.fail(state, {:max_steps_exceeded, max})

  def drive(%Run{} = state) do
    state = Result.refresh_scope(state)

    Run.protect(state, fn ->
      case check_usage_limits(state) do
        :ok ->
          state = %{state | run_step: state.run_step + 1}

          state = %{
            state
            | params: %{state.params | idempotency_key: nil, final_step: final_step?(state)}
          }

          Run.emit(state, :run_step_started, %{step: state.run_step})
          state = Result.progress(state)

          Run.protect(state, fn ->
            transformed = ExAgent.Capabilities.before_model_request(state.capabilities, state)

            case retained_transform(transformed, state) do
              {:ok, transformed} -> request_step(final_step_projection(transformed))
              {:error, reason} -> Run.fail(state, reason)
            end
          end)

        {:error, reason} ->
          Run.fail(state, reason)
      end
    end)
  end

  # The instruction belongs to this request's projection only, so canonical
  # history and later conversations never see it. A persisted retry restores
  # the captured projection instead of rebuilding it.
  defp final_step_projection(state) do
    if final_step?(state) do
      notice = %Request{
        parts: [%Part.User{content: @final_step_instruction}],
        timestamp: DateTime.utc_now()
      }

      %{state | request_messages: (state.request_messages || state.messages) ++ [notice]}
    else
      state
    end
  end

  def final_step?(state),
    do: state.agent.on_max_steps == :final and state.run_step >= state.max_steps

  defp request_step(state) do
    state = Result.refresh_scope(state)
    state = %{state | params: %{state.params | final_step: final_step?(state)}}

    Run.protect(state, fn ->
      with {:ok, state} <- prepare_request_tools(state),
           {:ok, state} <- Output.prepare_request_output(state),
           :ok <- check_model_requirements(state),
           true <-
             is_nil(state.continuation) or
               Retention.executable?(state.request_messages || state.messages),
           :ok <-
             if(state.continuation,
               do:
                 Model.validate_resume(
                   state.model,
                   state.request_messages || state.messages,
                   state.settings,
                   state.params
                 ),
               else: :ok
             ) do
        ModelRequest.request_model(state)
      else
        {:error, reason} -> Run.fail(state, reason)
        false -> Run.fail(state, :omitted_payload_history)
      end
    end)
  end

  defp prepare_request_tools(state) do
    Enum.reduce_while(state.params.function_tools, {:ok, %{}}, fn tool, {:ok, tools} ->
      with %Tool{} <- tool,
           false <-
             Map.has_key?(tools, tool.name) or
               Enum.any?(state.params.output_tools, &(&1.name == tool.name)),
           :ok <- Tool.validate_invocation(tool),
           {:ok, prepared} <- Tool.prepare(tool) do
        {:cont, {:ok, Map.put(tools, tool.name, prepared)}}
      else
        true ->
          {:halt, {:error, {:duplicate_tool_name, tool.name}}}

        {:error, reason} ->
          {:halt, {:error, reason}}

        _ ->
          {:halt, {:error, :invalid_tool_definition}}
      end
    end)
    |> case do
      {:ok, tools} ->
        params = %{
          state.params
          | function_tools: Enum.map(state.params.function_tools, &Map.fetch!(tools, &1.name))
        }

        {:ok, %{state | params: params, prepared_tools: tools}}

      error ->
        error
    end
  end

  def check_model_requirements(state) do
    tools? = state.params.function_tools != [] or state.params.output_tools != []
    native? = state.params.output_mode == :native

    case Model.profile(state.model) do
      %ExAgent.ModelProfile{supports_json_schema_output: supported}
      when native? and supported != true ->
        {:error, {:unsupported, :native_output}}

      %ExAgent.ModelProfile{supports_tools: false} when tools? ->
        {:error, {:unsupported, :tools}}

      %ExAgent.ModelProfile{supports_tools: supported} when is_boolean(supported) ->
        :ok

      _ ->
        {:error, :invalid_model_profile}
    end
  end

  defp check_usage_limits(state), do: ExecutionScope.check_request(state.execution_scope)

  # call_tools_node: decide what to do with the model's response.
  def handle_response(%Response{} = response, %Run{} = state) do
    tool_calls = Response.tool_calls(response)
    text = Response.text(response)

    cond do
      response.finish_reason == :length ->
        Run.fail(state, {:max_tokens_exceeded, response.model_name})

      response.finish_reason == :content_filter ->
        Run.fail(state, {:content_filter, response.model_name})

      response.finish_reason in [:unknown, :incomplete, :error] ->
        Run.fail(state, {:incomplete_model_response, response.finish_reason})

      tool_calls != [] ->
        ToolBatch.handle_tool_calls(tool_calls, state)

      state.params.output_mode == :native ->
        Output.finalize_native(text, state)

      state.params.allow_text_output and text != "" ->
        Output.finalize_text(text, state)

      true ->
        Output.retry_or_fail(state, Output.actionable_hint(state))
    end
  end
end
