defmodule ExAgent.Event.Buffer do
  @moduledoc false

  @linear_limit 32
  @compile {:inline, next: 1, unpack: 1}

  def empty, do: []

  def options!(false, _label), do: nil

  def options!(opts, label) do
    expectation = "must be false or [max_events: 1..65536, max_bytes: 1..67108864]"
    unless Keyword.keyword?(opts), do: ExAgent.Options.invalid!(label, :event_buffer, expectation)

    case Keyword.validate(opts, max_events: 1024, max_bytes: 524_288) do
      {:ok, buffer} ->
        unless is_integer(buffer[:max_events]) and buffer[:max_events] in 1..65_536 and
                 is_integer(buffer[:max_bytes]) and buffer[:max_bytes] in 1..67_108_864,
               do: ExAgent.Options.invalid!(label, :event_buffer, expectation)

        Map.new(buffer)

      {:error, _} ->
        ExAgent.Options.invalid!(label, :event_buffer, expectation)
    end
  end

  def push(%{event_buffer: nil} = state, event), do: %{state | event_floor: event.seq}

  # Transient tool data reaches live subscribers only.
  def push(state, %ExAgent.Event{type: :tool_data, payload: %{transient: true}}), do: state

  def push(%{event_buffer: limits} = state, event) do
    bytes = :erlang.external_size(event)

    if bytes > limits.max_bytes do
      %{state | events: empty(), event_count: 0, event_bytes: 0, event_floor: event.seq}
    else
      # Store one owned binary per event. Projected JSON fields may be slices
      # of another encoding, even when canonical history already owns its text.
      encoded = :erlang.term_to_binary(event)
      entry = if byte_size(encoded) == bytes, do: encoded, else: {encoded, bytes}

      %{
        state
        | events: insert(state.events, event.seq, entry),
          event_count: state.event_count + 1,
          event_bytes: state.event_bytes + bytes
      }
      |> trim_events(limits)
      |> index_events()
    end
  end

  # The newest-first list only scans entries after the cursor. Check the
  # threshold after eviction so promotion includes only retained events.
  defp insert(events, seq, entry) when is_list(events), do: [{seq, entry} | events]

  defp insert(events, seq, entry), do: :gb_trees.insert(seq, entry, events)

  defp index_events(%{events: events, event_count: count} = state)
       when is_list(events) and count > @linear_limit do
    %{state | events: :gb_trees.from_orddict(Enum.reverse(events))}
  end

  defp index_events(state), do: state

  defp trim_events(state, %{max_events: max_events, max_bytes: max_bytes} = limits) do
    if state.event_count > max_events or state.event_bytes > max_bytes do
      {seq, entry, events} = take_oldest(state.events)
      {_encoded, bytes} = unpack(entry)

      trim_events(
        %{
          state
          | events: events,
            event_count: state.event_count - 1,
            event_bytes: state.event_bytes - bytes,
            event_floor: seq
        },
        limits
      )
    else
      state
    end
  end

  defp take_oldest(events) when is_list(events) do
    {{seq, entry}, rest} = List.pop_at(events, -1)
    {seq, entry, rest}
  end

  defp take_oldest(events), do: :gb_trees.take_smallest(events)

  def head(state), do: state.emitter_id <> ":" <> Integer.to_string(state.seq)

  def page(state, cursor, limit, max_bytes \\ nil) do
    head = head(state)
    # Version, LIST_EXT header and NIL_EXT tail cost seven bytes in total.
    remaining = if max_bytes, do: max_bytes - 7, else: state.event_bytes

    case cursor do
      nil ->
        read(state, 0, limit, remaining, head)

      {:ok, emitter, seq}
      when emitter == state.emitter_id and seq >= state.event_floor and seq <= state.seq ->
        read(state, seq, limit, remaining, head)

      _ ->
        {:error, {:cursor_expired, head}}
    end
  end

  defp read(state, seq, limit, remaining, head) do
    case collect(iterator(state.events, seq), limit, remaining, []) do
      {:ok, []} ->
        {:ok, %{items: [], cursor: head}}

      {:ok, [last | _] = items} ->
        {:ok, %{items: Enum.reverse(items), cursor: ExAgent.Event.cursor(last)}}

      error ->
        error
    end
  end

  defp iterator(events, seq) when is_list(events), do: {:linear, after_cursor(events, seq, [])}
  defp iterator(events, seq), do: :gb_trees.iterator_from(seq + 1, events)

  defp after_cursor([{seq, _} = entry | rest], cursor, acc) when seq > cursor,
    do: after_cursor(rest, cursor, [entry | acc])

  defp after_cursor(_events, _cursor, acc), do: acc

  defp next({:linear, [{seq, entry} | rest]}), do: {seq, entry, {:linear, rest}}
  defp next({:linear, []}), do: :none
  defp next(events), do: :gb_trees.next(events)

  # Preserve the external_size/1 budget even if its upper bound differs
  # from the encoded length.
  defp unpack(encoded) when is_binary(encoded), do: {encoded, byte_size(encoded)}
  defp unpack(entry), do: entry

  defp collect(_events, 0, _remaining, acc), do: {:ok, acc}

  defp collect(events, limit, remaining, acc) do
    case next(events) do
      {_, entry, rest} ->
        {encoded, bytes} = unpack(entry)

        cond do
          bytes - 1 <= remaining ->
            event = :erlang.binary_to_term(encoded)
            collect(rest, limit - 1, remaining - (bytes - 1), [event | acc])

          acc == [] ->
            {:error, {:event_too_large, bytes + 6}}

          true ->
            {:ok, acc}
        end

      :none ->
        {:ok, acc}
    end
  end
end
