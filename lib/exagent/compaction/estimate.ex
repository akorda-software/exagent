defmodule ExAgent.Compaction.Estimate do
  @moduledoc false

  alias ExAgent.Message.{Part, Request, Response}

  def messages(messages) do
    Enum.reduce(messages, 0, fn
      %Request{parts: parts, instructions: instructions}, total ->
        total + 8 + value(instructions) + Enum.reduce(parts, 0, &(part(&1) + &2))

      %Response{} = response, total ->
        total + 8 + response_size(response.parts, response.continuation)
    end)
  end

  # Native Anthropic and Responses reconstruct thoughts from the portable
  # continuation. The visible Thinking parts are for the application only.
  defp response_size(parts, %{"profile" => profile, "reasoning" => items})
       when profile in ["anthropic_messages_v1", "openai_responses_v1"] and is_list(items) do
    visible = for part <- parts, not is_struct(part, Part.Thinking), do: part(part)
    Enum.sum(visible) + Enum.reduce(items, 0, &(reasoning_item(&1) + &2))
  end

  defp response_size(parts, %{"profile" => "gemini_v1"}) do
    Enum.reduce(parts, 0, fn
      %Part.Thinking{signature: nil}, total ->
        total

      %Part.Thinking{} = thought, total ->
        total + part(thought)

      other, total ->
        total + part(other) + value((Map.get(other, :metadata) || %{})["thought_signature"])
    end)
  end

  defp response_size(parts, continuation) do
    Enum.reduce(parts, 0, &(part(&1) + &2)) + details_size(continuation)
  end

  defp details_size(%{"reasoning_details" => details}) when is_list(details),
    do: Enum.reduce(details, 0, &(detail_size(&1) + &2))

  defp details_size(nil), do: 0
  defp details_size(opaque), do: value(opaque)

  # OpenRouter's normalized fields can mirror data in the provider map. The
  # stock encoder merges those fields into one object for the wire.
  defp detail_size(%{"provider" => "openrouter"} = d) do
    detail = %ReqLLM.Message.ReasoningDetails{
      text: d["text"],
      signature: d["signature"],
      encrypted?: d["encrypted"],
      provider_data: d["provider_data"],
      index: d["index"],
      format: d["format"]
    }

    value(ReqLLM.Message.ReasoningDetails.to_openai_compatible(detail))
  end

  defp detail_size(other), do: value(other)

  defp reasoning_item(%{"kind" => "responses_reasoning", "encrypted_content" => nil}), do: 0
  defp reasoning_item(item), do: value(item)

  def request_parameters(params) do
    advertised = Map.get(params, :function_tools, []) ++ Map.get(params, :output_tools, [])
    tools(advertised) + native_output(params)
  end

  defp native_output(%{output_mode: :native, output_object: %{json_schema: schema}})
       when is_map(schema),
       do: value(schema)

  defp native_output(_params), do: 0

  # Only the advertised definition is context; never count/inspect a callable or
  # a prepared validator, which may be large and is not transmitted to the model.
  def tools(tools) do
    Enum.reduce(tools, 0, fn tool, total ->
      definition = Map.take(tool, [:name, :description, :parameters_json_schema])
      total + 12 + value(definition)
    end)
  end

  defp part(%Part.ToolCall{tool_name: name, args: args, tool_call_id: id}),
    do: 4 + value(name) + value(args) + value(id)

  defp part(%Part.JobNotice{} = notice), do: 4 + value(Part.JobNotice.text(notice))

  defp part(%Part.ToolReturn{tool_name: name, content: content, tool_call_id: id}),
    do: 4 + value(name) + value(content) + value(id)

  defp part(%Part.Retry{tool_name: name, content: content, tool_call_id: id}),
    do: 4 + value(name) + value(content) + value(id)

  defp part(%Part.Thinking{content: content, signature: signature}),
    do: 4 + value(content) + value(signature)

  defp part(%{content: content}), do: 4 + value(content)

  def content(term), do: value(term)

  defp value(nil), do: 0
  defp value(%ExAgent.Tool.Content{parts: parts}), do: value(parts)
  defp value(binary) when is_binary(binary), do: div(byte_size(binary) + 3, 4)

  defp value(term) do
    case Jason.encode_to_iodata(term) do
      {:ok, encoded} -> div(IO.iodata_length(encoded) + 3, 4)
      {:error, _} -> value(inspect(term, limit: :infinity, printable_limit: :infinity))
    end
  end
end
