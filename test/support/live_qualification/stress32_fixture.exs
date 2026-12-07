defmodule G3.Stress32.Fixture do
  alias G3.Stress32.{Cases, Transport}

  def reply(:error_surface, tag, _sent) do
    status = %{"missing" => 404, "oversize" => 400, "malformed" => 400, "invalid_key" => 401}[tag]

    {status,
     %{
       "type" => "error",
       "error" => %{"type" => "invalid_request_error", "message" => "synthetic refusal"}
     }}
  end

  def reply(name, tag, sent) do
    last = List.last(sent["messages"])["content"] |> Jason.encode!()
    id = "tool_" <> binary_part(Transport.digest(Jason.encode!(sent["messages"])), 0, 18)

    {parts, usage} =
      case name do
        n when n in [:long_agent, :history_roundtrip, :reasoning_multiturn] ->
          parts =
            case Regex.run(~r/CALL (\w+) (\w+)/, last) do
              [_, tool, cursor] ->
                proved =
                  case Regex.run(~r/PROOF (\d+) \* (\d+) - (\d+) \* (\d+)/, last) do
                    [_, a, b, c, d] ->
                      cursor <>
                        "-" <>
                        Integer.to_string(
                          String.to_integer(a) * String.to_integer(b) -
                            String.to_integer(c) * String.to_integer(d)
                        )

                    nil ->
                      cursor
                  end

                [tool_call(id, tool, %{"cursor" => proved})]

              _ ->
                [_, value] = Regex.run(~r/DONE (ARCH-\d+)/, last)
                [text(value)]
            end

          {parts, usage(240)}

        :prompt_cache ->
          u =
            if tag == "cache1",
              do: %{usage(12) | cache_creation_input_tokens: 26_250},
              else: %{usage(12) | cache_read_input_tokens: 26_250}

          {[text("OK")],
           Map.put(u, :cache_creation, %{
             ephemeral_5m_input_tokens: u.cache_creation_input_tokens,
             ephemeral_1h_input_tokens: 0
           })}

        :large_context ->
          {[text(Enum.join(Cases.needles(), " "))], usage(390_000)}

        :structured_bulk ->
          if tag == "native" do
            {[text(Jason.encode!(Cases.record(2)))], usage(200)}
          else
            "card" <> num = tag
            n = String.to_integer(num)
            card = Cases.record(n)

            card =
              if rem(n, 2) == 0,
                do: update_in(card, ["rows", Access.at(0), "quantity"], &Integer.to_string/1),
                else: card

            {[tool_call(id, "final_result", card)], usage(200)}
          end

        :parallel_tool_calls ->
          if length(sent["messages"]) == 1 do
            {for(n <- 1..6, do: tool_call("#{id}_#{n}", "stamp", %{"ticket" => n})), usage(100)}
          else
            {[text("DONE")], usage(200)}
          end

        :stream_interrupt ->
          {[text("HERON-621")], usage(90)}
      end

    thinking =
      if get_in(sent, ["thinking", "type"]) == "adaptive",
        do: [%{type: "thinking", thinking: "Synthetic evidence", signature: "signature-#{id}"}],
        else: []

    reason = if Enum.any?(parts, &(&1.type == "tool_use")), do: "tool_use", else: "end_turn"

    {200,
     %{
       id: "msg_#{id}",
       type: "message",
       role: "assistant",
       model: Transport.model(),
       content: thinking ++ parts,
       stop_reason: reason,
       stop_sequence: nil,
       usage: usage
     }}
  end

  defp usage(i),
    do: %{
      input_tokens: i,
      service_tier: "standard",
      inference_geo: "global",
      output_tokens: 17,
      cache_creation_input_tokens: 0,
      cache_read_input_tokens: 0
    }

  defp text(s), do: %{type: "text", text: s}

  defp tool_call(id, name, args),
    do: %{type: "tool_use", id: id, name: name, input: %{arguments: args}}

  def stream_events do
    start = %{
      type: "message_start",
      message: %{
        id: "msg_stream",
        type: "message",
        role: "assistant",
        model: Transport.model(),
        content: [],
        usage: usage(100)
      }
    }

    block = %{
      type: "content_block_start",
      index: 0,
      content_block: %{type: "tool_use", name: "stamp", id: "t_stream", input: %{}}
    }

    fragments = ["{\"arguments\":{\"text\":\""] ++ List.duplicate("garden ", 100) ++ ["\"}}"]

    [start, block] ++
      Enum.map(fragments, fn s ->
        %{
          type: "content_block_delta",
          index: 0,
          delta: %{type: "input_json_delta", partial_json: s}
        }
      end) ++
      [
        %{type: "content_block_stop", index: 0},
        %{type: "message_delta", delta: %{stop_reason: "tool_use"}, usage: %{output_tokens: 200}},
        %{type: "message_stop"}
      ]
  end
end
