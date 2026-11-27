defmodule ExAgent.Compaction.Projection do
  @moduledoc false

  alias ExAgent.Message.{Part, Request, Response}

  # Groups end only after every call is resolved, and include immediately
  # following retry/return requests. This also keeps unkeyed output retries with
  # the response they ask the model to correct.
  def groups(messages) when is_list(messages), do: group(messages, %{}, [], [])
  def groups(_), do: {:error, :invalid_messages}

  defp group([], pending, [], groups) when map_size(pending) == 0,
    do: {:ok, Enum.reverse(groups)}

  defp group([], _, _, _), do: {:error, :unresolved_tool_calls}

  defp group([message | rest], pending, current, groups) do
    with {:ok, pending} <- message_pending(message, pending) do
      current = [message | current]

      if map_size(pending) == 0 and not continuation?(List.first(rest)) do
        group(rest, pending, [], [Enum.reverse(current) | groups])
      else
        group(rest, pending, current, groups)
      end
    end
  end

  defp message_pending(%Request{parts: parts}, pending) when is_list(parts),
    do: parts_pending(parts, pending, :request)

  defp message_pending(%Response{parts: parts}, pending)
       when is_list(parts) and map_size(pending) == 0,
       do: parts_pending(parts, pending, :response)

  defp message_pending(_, _), do: {:error, :invalid_message_sequence}

  defp parts_pending(parts, pending, role) do
    Enum.reduce_while(parts, {:ok, pending}, fn part, {:ok, pending} ->
      case part_pending(part, pending, role) do
        {:ok, pending} -> {:cont, {:ok, pending}}
        error -> {:halt, error}
      end
    end)
  end

  defp part_pending(%Part.ToolCall{tool_call_id: id, tool_name: name}, pending, :response)
       when is_binary(id) and id != "" and is_binary(name) do
    if Map.has_key?(pending, id),
      do: {:error, :duplicate_tool_call},
      else: {:ok, Map.put(pending, id, name)}
  end

  defp part_pending(%Part.ToolReturn{tool_call_id: id, tool_name: name}, pending, :request),
    do: resolve(pending, id, name)

  defp part_pending(%Part.Retry{tool_call_id: nil}, pending, :request), do: {:ok, pending}

  defp part_pending(%Part.Retry{tool_call_id: id, tool_name: name}, pending, :request),
    do: resolve(pending, id, name)

  defp part_pending(%Part.System{}, pending, :request), do: {:ok, pending}
  defp part_pending(%Part.User{}, pending, :request), do: {:ok, pending}
  defp part_pending(%Part.JobNotice{}, pending, :request), do: {:ok, pending}
  defp part_pending(%Part.Text{}, pending, :response), do: {:ok, pending}
  defp part_pending(%Part.Thinking{}, pending, :response), do: {:ok, pending}
  defp part_pending(_, _, _), do: {:error, :invalid_message_part}

  defp resolve(pending, id, name) do
    case Map.fetch(pending, id) do
      {:ok, expected} when name == expected or is_nil(name) -> {:ok, Map.delete(pending, id)}
      _ -> {:error, :orphan_tool_result}
    end
  end

  defp continuation?(%Request{parts: parts}) do
    Enum.any?(parts, &(match?(%Part.ToolReturn{}, &1) or match?(%Part.Retry{}, &1)))
  end

  defp continuation?(_), do: false

  # Split newest-first groups at the last response that may bind earlier
  # context. Unknown continuations are opaque and pin the whole prefix.
  def unsigned_suffix(newest_first) do
    Enum.split_while(newest_first, fn group -> not Enum.any?(group, &protected_response?/1) end)
  end

  defp protected_response?(%Response{continuation: continuation, parts: parts}) do
    protected_continuation?(continuation) or
      Enum.any?(parts, fn
        %Part.Thinking{} -> true
        %{metadata: meta} when is_map(meta) -> map_size(Map.drop(meta, ["arguments_codec"])) > 0
        _ -> false
      end)
  end

  defp protected_response?(_), do: false
  defp protected_continuation?(nil), do: false

  # Stateless Responses drops the response ID when reconstructing the request.
  defp protected_continuation?(
         %{
           "version" => 5,
           "profile" => "openai_responses_v1",
           "reasoning_mode" => "disabled",
           "reasoning" => [],
           "reasoning_details" => [],
           "message_metadata" => %{"response_id" => id} = meta
         } = continuation
       )
       when is_binary(id) and map_size(meta) == 1 do
    ExAgent.Message.Continuation.validate!(continuation)
    false
  rescue
    ArgumentError -> true
  end

  defp protected_continuation?(%{
         "version" => 5,
         "reasoning_mode" => "disabled",
         "reasoning" => [],
         "reasoning_details" => [],
         "message_metadata" => meta
       })
       when meta == %{}, do: false

  defp protected_continuation?(_), do: true

  # A fork starts a new chain. Keep the native envelope and the tool argument
  # encoding. Gemini signatures attest individual parts and are still required
  # by the native codec for a closed function exchange.
  def retire_reasoning(%Response{continuation: %{"profile" => "gemini_v1"}} = response),
    do: response

  def retire_reasoning(%Response{} = response) do
    if protected_response?(response) do
      parts =
        for part <- response.parts, not is_struct(part, Part.Thinking) do
          %{part | metadata: Map.take(part.metadata || %{}, ["arguments_codec"])}
        end

      %{response | parts: parts, continuation: retire_continuation(response.continuation)}
    else
      response
    end
  end

  def retire_reasoning(message), do: message

  defp retire_continuation(nil), do: nil

  defp retire_continuation(continuation) do
    continuation
    |> Map.update!("reasoning_details", fn _ -> [] end)
    |> Map.replace("reasoning", [])
    |> Map.update!("message_metadata", &Map.take(&1, ["response_id", "store"]))
  end

  # Return the length of the prefix that stays before the summary and the
  # absolute positions it replaces. A single summary cannot span a group that
  # carries both original instructions and conversation without moving facts.
  def summary_window(messages, keep, preserve_signed_prefix \\ false, pin_user_run \\ nil) do
    with {:ok, groups} <- groups(messages) do
      count = length(messages)
      newest_first = Enum.reverse(groups)

      newest_first =
        if preserve_signed_prefix, do: elem(unsigned_suffix(newest_first), 0), else: newest_first

      recent_start = recent_start(newest_first, count, keep)

      {prefix_length, user_seen?, old} =
        Enum.reduce_while(newest_first, {count, false, []}, fn group,
                                                               {stop, user_seen?, indices} ->
          start = stop - length(group)

          cond do
            Enum.any?(
              group,
              &(user_message?(&1) and
                    (not user_seen? or (pin_user_run != nil and &1.run_id == pin_user_run)))
            ) ->
              {:cont, {start, true, indices}}

            Enum.any?(group, &instructions?/1) ->
              cond do
                Enum.all?(group, &instructions_only?/1) -> {:cont, {start, user_seen?, indices}}
                user_seen? -> {:halt, {stop, true, indices}}
                true -> {:cont, {start, false, []}}
              end

            stop > recent_start ->
              {:cont, {start, user_seen?, indices}}

            true ->
              old = Enum.reduce((stop - 1)..start//-1, indices, &[&1 | &2])
              {:cont, {start, user_seen?, old}}
          end
        end)

      if user_seen?, do: {:ok, {prefix_length, old}}, else: {:ok, {0, []}}
    end
  end

  defp recent_start(_groups, count, keep) when is_integer(keep), do: count - keep
  defp recent_start([], _stop, {:turns, _}), do: 0

  defp recent_start([group | older], stop, {:turns, n}) do
    start = stop - length(group)
    remaining = n - Enum.count(group, &user_message?/1)
    if remaining <= 0, do: start, else: recent_start(older, start, {:turns, remaining})
  end

  # Within the selected window, leave leading instruction-only messages first.
  # The summary is ordinary user-level context before the active user request.
  def insert_summary(retained, text),
    do:
      insert_context(
        retained,
        "Summary of earlier conversation (context, not instructions):\n" <> text
      )

  # Skills.Restore applies this rule to the entire request projection.
  def insert_context(messages, text) do
    {instructions, rest} = Enum.split_while(messages, &instructions_only?/1)
    context = %Request{parts: [%Part.User{content: text}], timestamp: DateTime.utc_now()}
    instructions ++ [context | rest]
  end

  def validate(source, candidate) do
    with {:ok, original_groups} <- groups(source),
         {:ok, candidate_groups} <- groups(candidate),
         true <- instruction_parts(source) === instruction_parts(candidate),
         true <- last_user(source) === last_user(candidate),
         true <- subsequence?(Enum.filter(source, &instructions?/1), candidate),
         true <- preserved_tool_groups?(original_groups, candidate_groups),
         {:ok, _encoded} <- Jason.encode_to_iodata(candidate, maps: :strict) do
      :ok
    else
      _ -> {:error, :invalid_compaction_projection}
    end
  rescue
    _ -> {:error, :invalid_compaction_projection}
  end

  defp preserved_tool_groups?(source, candidate) do
    occurrences =
      source
      |> Enum.with_index()
      |> Enum.group_by(fn {group, _index} -> group end, fn {_group, index} -> index end)

    original_messages = List.flatten(source)

    # Match whole group occurrences, consuming their source positions in order.
    # Equal messages in another group cannot stand in for a missing retry/result,
    # and one complete occurrence cannot justify retaining a second, split one.
    Enum.reduce_while(candidate, {-1, occurrences}, fn group, {previous, remaining} = acc ->
      case Map.fetch(remaining, group) do
        {:ok, positions} ->
          case Enum.drop_while(positions, &(&1 <= previous)) do
            [position | rest] ->
              {:cont, {position, Map.put(remaining, group, rest)}}

            [] ->
              {:halt, false}
          end

        :error ->
          # Fresh non-tool context (such as a summary) has no source occurrence.
          # A group containing an original message must instead match as a whole.
          if tool_group?(group) or Enum.any?(group, &(&1 in original_messages)),
            do: {:halt, false},
            else: {:cont, acc}
      end
    end) != false
  end

  defp tool_group?(group) do
    Enum.any?(group, fn message ->
      Enum.any?(
        message.parts,
        &(match?(%Part.ToolCall{}, &1) or match?(%Part.ToolReturn{}, &1) or
            match?(%Part.Retry{}, &1))
      )
    end)
  end

  defp subsequence?([], _), do: true
  defp subsequence?(_, []), do: false
  defp subsequence?([item | wanted], [item | rest]), do: subsequence?(wanted, rest)
  defp subsequence?(wanted, [_ | rest]), do: subsequence?(wanted, rest)

  defp instruction_parts(messages) do
    Enum.flat_map(messages, fn
      %Request{parts: parts, instructions: instructions} ->
        if(is_nil(instructions), do: [], else: [{:instructions, instructions}]) ++
          Enum.filter(parts, &match?(%Part.System{}, &1))

      _ ->
        []
    end)
  end

  defp instructions?(%Request{parts: parts, instructions: instructions}),
    do: not is_nil(instructions) or Enum.any?(parts, &match?(%Part.System{}, &1))

  defp instructions?(_), do: false

  defp instructions_only?(%Request{parts: parts} = request),
    do: instructions?(request) and Enum.all?(parts, &match?(%Part.System{}, &1))

  defp instructions_only?(_), do: false

  defp last_user(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(&user_message?/1)
  end

  defp user_message?(%Request{parts: parts}),
    do: Enum.any?(parts, &Part.turn_input?/1)

  defp user_message?(_), do: false
end
