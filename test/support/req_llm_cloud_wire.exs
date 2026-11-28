Code.require_file("live_qualification/wire.exs", __DIR__)

defmodule ExAgent.Test.ReqLLMCloudWire do
  @moduledoc false

  alias ExAgent.Test.QualificationWire

  @signature Base.encode64("fixture-signature")
  def gemini_signature, do: @signature

  def render(:chat, mode, id, turn) do
    finish =
      case turn.finish do
        :tool -> "tool_calls"
        :stop -> "stop"
        :length -> "length"
        nil -> nil
      end

    turn = %{turn | finish: finish}

    turn =
      case turn do
        %{single_delta: true, calls: calls} ->
          %{turn | calls: Enum.map(calls, &Map.put(&1, :start, :full))}

        _ ->
          turn
      end

    case QualificationWire.render(%{"stream" => mode == :stream}, turn, id) do
      {"application/json", body} -> {200, [{"content-type", "application/json"}], body}
      {"text/event-stream", body} -> stream([body], turn)
    end
  end

  def render(:responses, mode, id, turn) do
    items = responses_items(turn)

    response = %{
      id: "resp_fixture",
      object: "response",
      model: id,
      status: if(turn.finish == :length, do: "incomplete", else: "completed"),
      output: items,
      usage: %{input_tokens: 20, output_tokens: 10, total_tokens: 30}
    }

    response =
      if turn.finish == :length,
        do: Map.put(response, :incomplete_details, %{reason: "max_output_tokens"}),
        else: response

    if mode == :stream do
      created = %{response | status: "in_progress", output: []}
      initial = sse("response.created", %{response: created})

      body =
        items
        |> Enum.with_index()
        |> Enum.flat_map(fn {item, index} -> response_item(item, index, turn) end)

      terminal = if turn.finish == :length, do: "response.incomplete", else: "response.completed"
      tail = if turn.finish, do: [sse(terminal, %{response: response})], else: []
      stream([initial | body ++ tail], turn)
    else
      json(response)
    end
  end

  def render(:messages, :buffered, id, turn) do
    turn |> message(id) |> json()
  end

  def render(:messages, :stream, id, turn) do
    stream(Enum.map(message_events(turn, id), &sse(&1.type, &1)), turn)
  end

  def render(:gemini, mode, id, turn) do
    parts =
      case turn do
        %{calls: calls} ->
          Enum.with_index(calls, fn call, index ->
            part = %{
              functionCall: %{id: call.id, name: call.name, args: embedded_args(call.json)}
            }

            if index == 0, do: Map.put(part, :thoughtSignature, @signature), else: part
          end)

        %{text: text} ->
          [%{text: text}]
      end

    finish =
      case turn.finish do
        nil -> nil
        :length -> "MAX_TOKENS"
        _ -> "STOP"
      end

    if mode == :stream do
      # Gemini emits each argument object as one SSE event. Split the HTTP
      # chunk within that event and put the terminal in its own event.
      event = data(gemini(id, parts, nil))
      terminal = if finish, do: [data(gemini(id, [], finish))], else: []
      stream(fragments(event, turn) ++ terminal, turn)
    else
      json(gemini(id, parts, finish))
    end
  end

  def render(:bedrock, :buffered, id, turn), do: render(:messages, :buffered, id, turn)

  def render(:bedrock, :stream, id, turn) do
    headers =
      Enum.map_join(
        [
          {":message-type", "event"},
          {":event-type", "chunk"},
          {":content-type", "application/json"}
        ],
        fn {key, value} -> AWSAuth.EventStream.encode_string_header(key, value) end
      )

    frames =
      for event <- message_events(turn, id) do
        body = Jason.encode!(%{bytes: Base.encode64(Jason.encode!(event))})
        AWSAuth.EventStream.encode_message(headers, body)
      end

    {:stream, "application/vnd.amazon.eventstream", frames, Map.get(turn, :tail, :close)}
  end

  defp responses_items(%{calls: calls}) do
    for call <- calls do
      %{
        type: "function_call",
        id: "fc_" <> call.id,
        call_id: call.id,
        name: call.name,
        arguments: call.json,
        status: "completed"
      }
    end
  end

  defp responses_items(%{text: text}) do
    [
      %{
        type: "message",
        id: "msg_fixture",
        role: "assistant",
        status: "completed",
        phase: "final_answer",
        content: [%{type: "output_text", text: text}]
      }
    ]
  end

  defp response_item(%{type: "function_call"} = item, index, turn) do
    start =
      sse("response.output_item.added", %{
        output_index: index,
        item: %{item | arguments: "", status: "in_progress"}
      })

    deltas =
      for fragment <- fragments(item.arguments, turn) do
        sse("response.function_call_arguments.delta", %{
          item_id: item.id,
          output_index: index,
          delta: fragment
        })
      end

    [start | deltas] ++ [sse("response.output_item.done", %{output_index: index, item: item})]
  end

  defp response_item(%{content: [%{text: text}]} = item, index, _turn) do
    [
      sse("response.output_item.added", %{
        output_index: index,
        item: %{item | content: [], status: "in_progress"}
      }),
      sse("response.output_text.delta", %{
        item_id: item.id,
        output_index: index,
        content_index: 0,
        delta: text
      }),
      sse("response.output_item.done", %{output_index: index, item: item})
    ]
  end

  defp message(turn, id) do
    blocks =
      case turn do
        %{calls: calls} ->
          for call <- calls,
              do: %{
                type: "tool_use",
                id: call.id,
                name: call.name,
                input: embedded_args(call.json)
              }

        %{text: text} ->
          [%{type: "text", text: text}]
      end

    finish =
      case turn.finish do
        :tool -> "tool_use"
        :stop -> "end_turn"
        :length -> "max_tokens"
        nil -> nil
      end

    %{
      id: "msg_fixture",
      type: "message",
      role: "assistant",
      model: id,
      content: blocks,
      stop_reason: finish,
      usage: %{input_tokens: 20, output_tokens: 10}
    }
  end

  defp message_events(turn, id) do
    message = message(turn, id)
    start = %{type: "message_start", message: %{message | content: [], stop_reason: nil}}

    events =
      case turn do
        %{calls: calls} ->
          calls
          |> Enum.with_index()
          |> Enum.flat_map(fn {call, index} ->
            block = %{type: "tool_use", id: call.id, name: call.name, input: %{}}

            deltas =
              for fragment <- fragments(call.json, turn),
                  do: %{type: "input_json_delta", partial_json: fragment}

            block_events(block, deltas, index)
          end)

        %{text: text} ->
          block_events(%{type: "text", text: ""}, [%{type: "text_delta", text: text}], 0)
      end

    tail =
      if message.stop_reason do
        [
          %{
            type: "message_delta",
            delta: %{stop_reason: message.stop_reason},
            usage: %{output_tokens: 10}
          },
          %{type: "message_stop"}
        ]
      else
        []
      end

    [start | events ++ tail]
  end

  defp block_events(block, deltas, index) do
    start = %{type: "content_block_start", index: index, content_block: block}
    body = Enum.map(deltas, &%{type: "content_block_delta", index: index, delta: &1})
    [start | body ++ [%{type: "content_block_stop", index: index}]]
  end

  defp gemini(id, parts, finish) do
    candidate = %{index: 0, content: %{role: "model", parts: parts}}

    if finish do
      %{
        modelVersion: id,
        candidates: [Map.put(candidate, :finishReason, finish)],
        usageMetadata: %{promptTokenCount: 20, candidatesTokenCount: 10, totalTokenCount: 30}
      }
    else
      %{modelVersion: id, candidates: [candidate]}
    end
  end

  # Keep the input bytes intact when the wire embeds arguments as JSON.
  # Syntactically incomplete JSON can only be sent in an SSE fragment or string.
  defp embedded_args(raw) do
    case Jason.decode(raw) do
      {:ok, _} -> Jason.Fragment.new(raw)
      {:error, _} -> raw
    end
  end

  defp fragments(json, %{single_delta: true}), do: [json]

  defp fragments(json, _turn) do
    {head, tail} = String.split_at(json, div(String.length(json), 2))
    [head, tail]
  end

  defp json(body), do: {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  defp data(body), do: "data: " <> Jason.encode!(body) <> "\n\n"
  defp sse(type, body), do: "event: " <> type <> "\n" <> data(Map.put(body, :type, type))
  defp stream(chunks, turn), do: {:stream, chunks, Map.get(turn, :tail, :close)}
end
