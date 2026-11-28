defmodule ExAgent.Test.QualificationWire do
  @moduledoc false

  def render(payload, %{responses: items, id: id} = spec, model) do
    response = %{
      "id" => id,
      "object" => "response",
      "model" => model,
      "status" => "completed",
      "output" => items,
      "usage" => %{"input_tokens" => 20, "output_tokens" => 10, "total_tokens" => 30}
    }

    finish = Map.get(spec, :finish, :ok)

    response =
      if finish == :length do
        Map.merge(response, %{
          "status" => "incomplete",
          "incomplete_details" => %{"reason" => "max_output_tokens"}
        })
      else
        response
      end

    if payload["stream"] do
      created = %{"id" => id, "object" => "response", "status" => "in_progress"}
      event = if finish == :length, do: "response.incomplete", else: "response.completed"

      frames = [
        sse("response.created", %{"response" => created}),
        Enum.with_index(items, &responses_item(&1, &2, finish)),
        if(finish, do: sse(event, %{"response" => response}), else: "")
      ]

      {"text/event-stream", IO.iodata_to_binary(frames)}
    else
      {"application/json", Jason.encode!(response)}
    end
  end

  def render(payload, spec, model) do
    finish = Map.get(spec, :finish, "tool_calls")
    usage = Map.get(spec, :usage, %{prompt_tokens: 20, completion_tokens: 10, total_tokens: 30})

    if payload["stream"] do
      packet = fn delta, why ->
        frame(%{delta: delta, finish_reason: why}, model, usage)
      end

      data =
        case spec do
          %{text: text} -> packet.(%{content: text}, nil)
          spec -> chat_deltas(spec, packet)
        end

      reasoning =
        if spec[:thinking], do: packet.(%{reasoning_content: spec.thinking}, nil), else: ""

      terminal = if finish, do: packet.(%{}, finish) <> "data: [DONE]\n\n", else: ""
      {"text/event-stream", reasoning <> data <> terminal}
    else
      message =
        case spec do
          %{text: text} ->
            %{role: "assistant", content: text}

          spec ->
            calls = for item <- Map.get(spec, :calls, [spec]), do: call(item, item.json)
            %{role: "assistant", content: nil, tool_calls: calls}
        end

      message = Map.merge(message, Map.get(spec, :message_extra, %{}))

      message =
        if spec[:thinking], do: Map.put(message, :reasoning_content, spec.thinking), else: message

      {"application/json",
       Jason.encode!(chat(%{message: message, finish_reason: finish}, model, usage))}
    end
  end

  defp chat_deltas(spec, packet) do
    spec
    |> Map.get(:calls, [spec])
    |> Enum.with_index()
    |> Enum.map_join(fn {item, index} ->
      json = item.json

      {initial, rest} =
        case Map.get(item, :start, :name) do
          :name -> {:absent, json}
          :empty -> {"", json}
          :prefix -> {String.slice(json, 0, 1), String.slice(json, 1..-1//1)}
          :full -> {json, ""}
          :whitespace -> {json, " \n\t"}
          :suffix -> {json, "!"}
          :none -> {:absent, ""}
        end

      start = Map.put(call(item, initial), :index, index)

      packet.(%{tool_calls: [start]}, nil) <>
        Enum.map_join(String.codepoints(rest), fn part ->
          packet.(%{tool_calls: [%{index: index, function: %{arguments: part}}]}, nil)
        end)
    end)
  end

  defp call(item, args) do
    f = if args == :absent, do: %{name: item.name}, else: %{name: item.name, arguments: args}
    %{id: Map.get(item, :id, "call-g2"), type: "function", function: f}
  end

  defp frame(choice, model, usage),
    do: "data: " <> Jason.encode!(chat(choice, model, usage)) <> "\n\n"

  defp chat(choice, model, usage) do
    body = %{id: "synthetic-response", model: model, choices: [Map.put(choice, :index, 0)]}
    if usage == :none, do: body, else: Map.put(body, :usage, usage)
  end

  defp responses_item(%{"type" => "function_call"} = item, index, :length) do
    [
      sse("response.output_item.added", %{
        "output_index" => index,
        "item" => %{item | "arguments" => "", "status" => "in_progress"}
      }),
      sse("response.function_call_arguments.delta", %{
        "item_id" => item["id"],
        "output_index" => index,
        "delta" => item["arguments"]
      })
    ]
  end

  defp responses_item(%{"type" => "function_call"} = item, index, _) do
    sse("response.output_item.done", %{"output_index" => index, "item" => item})
  end

  defp responses_item(%{"content" => [%{"text" => text}]} = item, index, _) do
    {head, tail} = String.split_at(text, div(String.length(text), 2))

    [
      sse("response.output_item.added", %{
        "output_index" => index,
        "item" => %{item | "content" => [], "status" => "in_progress"}
      }),
      Enum.map([head, tail], fn fragment ->
        sse("response.output_text.delta", %{
          "item_id" => item["id"],
          "output_index" => index,
          "content_index" => 0,
          "delta" => fragment
        })
      end),
      sse("response.output_item.done", %{"output_index" => index, "item" => item})
    ]
  end

  defp sse(type, data),
    do: "event: #{type}\ndata: #{Jason.encode!(Map.put(data, "type", type))}\n\n"
end
