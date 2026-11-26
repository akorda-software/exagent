defmodule ExAgent.Run.CodeMode do
  @moduledoc false

  alias ExAgent.{Run, Tool}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Run.{Handoff, ToolBatch, ToolExecution}

  def run(config, args, ctx, state) do
    with {:ok, %{"calls" => steps}} <- Tool.JSON.normalize(args),
         {:ok, program} <- prepare(steps, config, state) do
      execute(program, %{}, ctx, state)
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
          {:halt, {:error, :unavailable_tool}}

        not valid_bindings?(bindings, args, index) ->
          {:halt, {:error, :invalid_binding}}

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

  defp valid_bindings?(bindings, args, index) do
    Enum.all?(bindings, fn
      {key, [call | path]} when is_integer(call) and call >= 0 and call < index ->
        not Map.has_key?(args, key) and
          Enum.all?(path, &(is_binary(&1) or (is_integer(&1) and &1 >= 0)))

      _ ->
        false
    end)
  end

  defp execute([{index, name, args, bindings} | later], results, ctx, state) do
    with {:ok, args} <- bind(args, bindings, results),
         call = %ToolCall{tool_name: name, tool_call_id: Run.new_id("nested"), args: args},
         {:ok, value} <- invoke(call, ctx, state) do
      case later do
        [] -> {:ok, value}
        _ -> execute(later, Map.put(results, index, value), ctx, state)
      end
    else
      :error -> {:tool_error, notice(:missing_value)}
      outcome -> outcome
    end
  end

  defp invoke(call, ctx, state) do
    case ToolBatch.run_nested(call, ctx, state) do
      {:ok, %ToolReturn{}, true, _reason} ->
        {:tool_error, notice(:stopped)}

      {:ok, %ToolReturn{status: status}, false, reason} when not is_nil(reason) ->
        {:stop, status, reason}

      {:ok, %ToolReturn{status: :succeeded, content_withheld: false, payload_omitted: nil} = part,
       false, nil} ->
        case Tool.JSON.result_data(part.content) do
          {:ok, value} -> {:ok, value}
          {:error, _} -> {:tool_error, notice(:stopped)}
        end

      {:ok, %ToolReturn{}, false, nil} ->
        {:tool_error, notice(:stopped)}

      {:error, reason} ->
        {:stop, :not_executed, reason}
    end
  end

  defp bind(args, bindings, results) do
    Enum.reduce_while(bindings, {:ok, args}, fn {key, path}, {:ok, acc} ->
      case lookup(results, path) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp lookup(value, []), do: {:ok, value}

  defp lookup(map, [key | path]) when is_map(map) do
    with {:ok, value} <- Map.fetch(map, key), do: lookup(value, path)
  end

  defp lookup(list, [key | path]) when is_list(list) and is_integer(key) do
    with {:ok, value} <- Enum.fetch(list, key), do: lookup(value, path)
  end

  defp lookup(_, _), do: :error

  defp notice(:unavailable_tool), do: "A tool in the program is unavailable for nested calls."

  defp notice(:invalid_binding),
    do: "A binding must name an earlier call, an optional JSON path and a new argument."

  defp notice(:missing_value),
    do: "A previous result did not contain the bound value. Earlier calls may have completed."

  defp notice(:stopped),
    do: "A tool stopped the program. Earlier calls may have completed."

  defp notice(_), do: "The tool program has invalid arguments."
end
