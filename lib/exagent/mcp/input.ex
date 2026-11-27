defmodule ExAgent.MCP.Input do
  @moduledoc false
  alias ExAgent.Continuation.Outcome
  alias ExAgent.MCP.{Binding, Modern}
  alias ExAgent.Run.Capabilities
  alias ExAgent.Tool

  @max_rounds 10
  @max_forms 8
  @max_fields 32
  @object_keys ~w(type title description properties required additionalProperties)
  @field_keys ~w(type title description default enum enumNames oneOf format minLength maxLength
                 minimum maximum exclusiveMinimum exclusiveMaximum multipleOf)

  def callback(%Tool{mcp_input: {call, input}, call: call}), do: input
  def callback(_), do: nil

  def tool?(%Tool{} = tool), do: bound?(tool.execution_binding) and is_function(callback(tool), 4)

  def bound?(binding) when is_map(binding),
    do: binding["protocol_version"] == Modern.version() and Binding.valid?(binding)

  def bound?(_), do: false

  def parse_round(result) do
    params = Map.take(result, ~w(inputRequests requestState))

    cond do
      not valid_state?(params) or map_size(params) == 0 ->
        {:error, :invalid_mcp_input}

      not Map.has_key?(params, "inputRequests") ->
        {:error, :unsupported_mcp_input}

      not is_map(params["inputRequests"]) ->
        {:error, :invalid_mcp_input}

      not forms?(params["inputRequests"]) or not Outcome.meta?(params) ->
        {:error, :unsupported_mcp_input}

      true ->
        {:ok, ExAgent.Retention.detach_slices(params)}
    end
  end

  def defer(round, number) when number <= @max_rounds do
    meta = Map.merge(round, %{"mcp_input_version" => 1, "round" => number})

    if Outcome.meta?(meta),
      do: {:defer, meta, kind: :input},
      else: {:tool_error, "The MCP input request exceeds the continuation limit."}
  end

  def defer(_, _), do: {:tool_error, "The MCP tool exceeded the input round limit."}

  def answers(%{"mcp_input_version" => 1, "round" => number} = meta, responses)
      when is_integer(number) and number in 1..@max_rounds do
    params = Map.drop(meta, ~w(mcp_input_version round))

    with {:ok, ^params} <- parse_round(params),
         {:ok, responses} <- Tool.JSON.normalize(responses),
         true <- Outcome.meta?(responses),
         requests = params["inputRequests"],
         true <- map_size(requests) == map_size(responses),
         true <- Enum.all?(requests, fn {key, request} -> answer?(request, responses[key]) end) do
      {:ok, responses}
    else
      _ -> {:error, :invalid_mcp_input}
    end
  end

  def answers(_, _), do: {:error, :invalid_mcp_input}

  def resume(meta, responses) do
    params = meta |> Map.take(["requestState"]) |> Map.put("inputResponses", responses)
    {params, meta["round"] + 1}
  end

  def review(%{"mcp_input_version" => 1, "inputRequests" => requests}, part, state, notify?)
      when is_map(requests) and map_size(requests) in 1..@max_forms do
    with {:ok, forms} <- collect(requests, &form/1),
         :ok <-
           Capabilities.check_guardrails(
             state,
             :tool_output,
             %{part | content: %{"inputRequests" => requests}},
             notify?
           ) do
      {:ok, forms}
    end
  end

  def review(_, _, _, _), do: {:error, :unsupported_mcp_form}

  defp form({id, %{"method" => "elicitation/create", "params" => params}}) do
    with %{"message" => message, "requestedSchema" => schema} <- params,
         true <-
           text?(id, 256) and text?(message, 4096) and Map.get(params, "mode", "form") == "form",
         %{"type" => "object", "properties" => fields} <- schema,
         true <-
           is_map(fields) and map_size(fields) <= @max_fields and keys?(schema, @object_keys),
         true <- is_boolean(Map.get(schema, "additionalProperties", true)),
         required when is_list(required) <- Map.get(schema, "required", []),
         true <- Enum.count_until(required, @max_fields + 1) <= @max_fields,
         true <- Enum.all?(required, &Map.has_key?(fields, &1)),
         {:ok, fields} <- collect(fields, &field(&1, required)) do
      {:ok, %{id: id, message: message, fields: fields}}
    else
      _ -> {:error, :unsupported_mcp_form}
    end
  end

  defp form(_), do: {:error, :unsupported_mcp_form}

  defp field({name, %{"type" => type} = schema}, required)
       when type in ~w(string integer number boolean) do
    label = Map.get(schema, "title", name)
    description = Map.get(schema, "description", "")

    with true <- text?(name, 256) and text?(label, 256) and text?(description, 2048),
         true <- keys?(schema, @field_keys),
         true <- Enum.all?(Map.take(schema, ~w(default)), fn {_, value} -> scalar?(value) end),
         {:ok, choices} <- choices(type, schema) do
      {:ok,
       %{
         name: name,
         label: label,
         description: description,
         type: type,
         required?: name in required,
         choices: choices
       }}
    else
      _ -> {:error, :unsupported_mcp_form}
    end
  end

  defp field(_, _), do: {:error, :unsupported_mcp_form}

  defp choices("string", %{"oneOf" => options} = schema) do
    with true <- not Map.has_key?(schema, "enum") and choices_list?(options),
         true <-
           Enum.all?(options, fn
             %{"const" => value, "title" => label} = entry when map_size(entry) == 2 ->
               text?(value, 256) and text?(label, 256)

             _ ->
               false
           end) do
      {:ok, Enum.map(options, &{&1["const"], &1["title"]})}
    end
  end

  defp choices("string", %{"enum" => values} = schema) do
    labels = Map.get(schema, "enumNames", values)

    if choices_list?(values) and choices_list?(labels) and length(values) == length(labels) and
         Enum.all?(values ++ labels, &text?(&1, 256)),
       do: {:ok, Enum.zip(values, labels)},
       else: {:error, :unsupported_mcp_form}
  end

  defp choices("boolean", schema)
       when not is_map_key(schema, "enum") and not is_map_key(schema, "oneOf"),
       do: {:ok, [{"true", "Yes"}, {"false", "No"}]}

  defp choices(_, schema) when not is_map_key(schema, "enum") and not is_map_key(schema, "oneOf"),
    do: {:ok, []}

  defp choices(_, _), do: {:error, :unsupported_mcp_form}

  defp choices_list?(values),
    do:
      is_list(values) and values != [] and
        Enum.count_until(values, @max_fields + 1) <= @max_fields

  defp text?(value, limit),
    do: is_binary(value) and byte_size(value) <= limit and String.valid?(value)

  defp scalar?(value), do: is_binary(value) or is_boolean(value) or is_number(value)

  defp keys?(map, keys),
    do: map_size(map) <= length(keys) and Enum.all?(Map.keys(map), &(&1 in keys))

  defp collect(map, fun) do
    Enum.reduce_while(Enum.sort(map), {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  def request?(params) do
    valid_state?(params) and
      (not Map.has_key?(params, "inputResponses") or is_map(params["inputResponses"]))
  end

  defp valid_state?(params),
    do: not Map.has_key?(params, "requestState") or is_binary(params["requestState"])

  defp forms?(requests) do
    map_size(requests) > 0 and
      Enum.all?(requests, fn
        {id, %{"method" => "elicitation/create", "params" => params}} when is_binary(id) ->
          is_map(params) and is_binary(params["message"]) and
            Map.get(params, "mode", "form") == "form" and
            match?(%{"type" => "object"}, params["requestedSchema"])

        _ ->
          false
      end)
  end

  defp answer?(%{"params" => %{"requestedSchema" => schema}}, %{
         "action" => "accept",
         "content" => content
       })
       when is_map(content) do
    with {:ok, validator} <- Tool.Validator.prepare(schema),
         {:ok, _} <- Tool.Validator.validate(content, validator),
         do: true,
         else: (_ -> false)
  end

  defp answer?(_, %{"action" => action} = answer) when action in ["decline", "cancel"],
    do: not Map.has_key?(answer, "content") or is_map(answer["content"])

  defp answer?(_, _), do: false
end
