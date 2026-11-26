defmodule ExAgent.Run.CodeMode do
  @moduledoc false

  alias ExAgent.{ExecutionScope, Run, Tool}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Run.{Handoff, ToolBatch, ToolExecution}
  alias ExAgent.Tool.Identity

  def run(config, args, ctx, state, parent_call) do
    with {:ok, %{"calls" => steps}} <- Tool.JSON.normalize(args),
         {:ok, program} <- prepare(steps, config, state) do
      execute(program, %{}, ctx, state, call_ref(state, parent_call))
    else
      {:error, reason} -> {:tool_error, notice(reason)}
    end
  end

  # Check the whole program's syntax and offered tools before any nested effect.
  defp prepare(steps, config, state) do
    steps
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {%{"tool" => name, "args" => args} = step, index},
                                       {:ok, acc} ->
      bindings = Map.get(step, "bindings", %{})

      cond do
        name not in config.tools or not nested_tool?(name, state) ->
          {:halt, {:error, {index, name, :unavailable_tool}}}

        not valid_bindings?(bindings, args, index) ->
          {:halt, {:error, {index, name, :invalid_binding}}}

        true ->
          {:cont, {:ok, [{index, name, args, bindings} | acc]}}
      end
    end)
    |> case do
      {:ok, steps} -> {:ok, Enum.reverse(steps)}
      error -> error
    end
  end

  defp nested_tool?(name, state) do
    match?(
      %Tool{
        kind: :function,
        result_mode: :json,
        delegation: nil,
        code_mode: nil,
        requires_deferral: false
      },
      ToolExecution.find_tool(state, name)
    ) and is_nil(Handoff.destination(state, name))
  end

  defp valid_bindings?(bindings, args, index) when is_map(args) and is_map(bindings) do
    Enum.all?(bindings, fn
      {key, fields} when is_map(fields) and map_size(fields) > 0 ->
        valid_bindings?(fields, Map.get(args, key, %{}), index)

      {key, [call | path]} when is_integer(call) and call >= 0 and call < index ->
        not Map.has_key?(args, key) and
          Enum.all?(path, &(is_binary(&1) or (is_integer(&1) and &1 >= 0)))

      _ ->
        false
    end)
  end

  defp valid_bindings?(_, _, _), do: false

  defp execute([{index, name, args, bindings} | later], results, ctx, state, program_ref) do
    with {:ok, args} <- bind(args, bindings, results),
         call = %ToolCall{tool_name: name, tool_call_id: Run.new_id("nested"), args: args},
         observer = step_observer(state, program_ref, index + 1, call),
         {:ok, value} <- invoke(call, ctx, state, observer) do
      case later do
        [] -> {:ok, value}
        _ -> execute(later, Map.put(results, index, value), ctx, state, program_ref)
      end
    else
      {:error, reason} -> {:tool_error, notice({index, name, reason})}
      :error -> {:tool_error, notice({index, name, :missing_value})}
      {:stop, status, reason} -> {:stop, status, reason, notice({index, name, :stopped})}
    end
  end

  defp invoke(call, ctx, state, observer) do
    case ToolBatch.run_nested(call, ctx, state, observer) do
      {:ok, %ToolReturn{status: status}, true, _reason} ->
        {:error, {:status, status}}

      {:ok, %ToolReturn{status: status}, false, reason} when not is_nil(reason) ->
        {:stop, status, reason}

      {:ok, %ToolReturn{status: :succeeded, content_withheld: false, payload_omitted: nil} = part,
       false, nil} ->
        case Tool.JSON.result_data(part.content) do
          {:ok, value} -> {:ok, value}
          {:error, [%{keyword: "jason_decimal"}]} -> {:error, :jason_decimal}
          {:error, _} -> {:error, :invalid_result}
        end

      {:ok, %ToolReturn{content_withheld: true}, false, nil} ->
        {:error, :withheld}

      {:ok, %ToolReturn{payload_omitted: omitted}, false, nil} when not is_nil(omitted) ->
        {:error, :omitted}

      {:ok, %ToolReturn{status: status}, false, nil} ->
        {:error, {:status, status}}

      {:error, reason} ->
        {:stop, :not_executed, reason}
    end
  end

  # Record the raw confirmation before any fallible result hook can run.
  # The scope owns this evidence and outlives the capped program task.
  defp step_observer(state, program_ref, step, call) do
    scope = state.execution_scope
    key = {__MODULE__, program_ref}
    effect = ToolExecution.find_tool(state, call.tool_name).effect
    ref = call_ref(state, call)

    fn
      %ToolReturn{status: status} when status in [:succeeded, :tool_error, :failed] ->
        receipt = %{
          program_call_ref: program_ref,
          step: step,
          call_ref: ref,
          effect: effect,
          status: status
        }

        with {:ok, previous} <- ExecutionScope.working_get(scope, key) do
          ExecutionScope.working_put(scope, key, {step}, [receipt | previous || []])
        end

      _ ->
        :ok
    end
  end

  def take_steps(%{continuation: nil} = state, parts) do
    Enum.flat_map(parts, fn part ->
      case ToolExecution.find_tool(state, part.tool_name) do
        %Tool{code_mode: %Tool.CodeMode{}} ->
          case ExecutionScope.working_take(
                 state.execution_scope,
                 {__MODULE__, call_ref(state, part)}
               ) do
            steps when is_list(steps) -> Enum.reverse(steps)
            _ -> []
          end

        _ ->
          []
      end
    end)
  end

  def take_steps(_state, _parts), do: []

  defp call_ref(state, call),
    do: Identity.call_ref(state.run_id, state.model_request_id, call.tool_call_id)

  defp bind(args, bindings, results) do
    Enum.reduce_while(bindings, {:ok, args}, fn {key, binding}, {:ok, acc} ->
      case bound_value(acc, key, binding, results) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp bound_value(args, key, fields, results) when is_map(fields),
    do: bind(Map.get(args, key, %{}), fields, results)

  defp bound_value(_args, _key, path, results), do: lookup(results, path)

  defp lookup(value, []), do: {:ok, value}

  defp lookup(map, [key | path]) when is_map(map) do
    with {:ok, value} <- Map.fetch(map, key), do: lookup(value, path)
  end

  defp lookup(list, [key | path]) when is_list(list) and is_integer(key) do
    with {:ok, value} <- Enum.fetch(list, key), do: lookup(value, path)
  end

  defp lookup(_, _), do: :error

  defp notice({index, name, reason}) do
    detail = notice(reason)
    "Step #{index + 1} (#{inspect(name, printable_limit: 128)}) failed. #{detail}"
  end

  defp notice(:unavailable_tool), do: "The tool is unavailable for nested calls."

  defp notice(:invalid_binding),
    do: "A binding must name an earlier call, an optional JSON path and an unset argument."

  defp notice(:missing_value),
    do: "A previous result did not contain the bound value. Earlier calls may have completed."

  defp notice({:status, status}),
    do: "The nested call stopped with status #{status}. Earlier calls may have completed."

  defp notice(:jason_decimal),
    do: Tool.JSON.decimal_decoder_repair() <> " Earlier calls may have completed."

  defp notice(:invalid_result),
    do: "The nested result could not be read as JSON. Earlier calls may have completed."

  defp notice(:withheld), do: "The nested result was withheld. Earlier calls may have completed."

  defp notice(:omitted),
    do: "The nested result exceeded retention. Earlier calls may have completed."

  defp notice(:stopped),
    do: "The runtime stopped the nested call. Earlier calls may have completed."

  defp notice(_), do: "The tool program has invalid arguments."
end
