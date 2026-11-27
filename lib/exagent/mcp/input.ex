defmodule ExAgent.MCP.Input do
  @moduledoc false
  alias ExAgent.Continuation.Outcome
  alias ExAgent.MCP.{Binding, Modern}
  alias ExAgent.Tool

  @max_rounds 10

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
