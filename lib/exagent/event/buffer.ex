defmodule ExAgent.Event.Buffer do
  @moduledoc false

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
      %{state | events: :queue.new(), event_count: 0, event_bytes: 0, event_floor: event.seq}
    else
      # Store one owned binary per event. Projected JSON fields may be slices
      # of another encoding, even when canonical history already owns its text.
      encoded = :erlang.term_to_binary(event)

      %{
        state
        | events: :queue.in({event.seq, encoded, bytes}, state.events),
          event_count: state.event_count + 1,
          event_bytes: state.event_bytes + bytes
      }
      |> trim_events(limits)
    end
  end

  defp trim_events(state, %{max_events: max_events, max_bytes: max_bytes} = limits) do
    if state.event_count > max_events or state.event_bytes > max_bytes do
      {{:value, {seq, _, bytes}}, events} = :queue.out(state.events)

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
    case collect(state.events, seq, limit, remaining, []) do
      {:ok, []} ->
        {:ok, %{items: [], cursor: head}}

      {:ok, [last | _] = items} ->
        {:ok, %{items: Enum.reverse(items), cursor: ExAgent.Event.cursor(last)}}

      error ->
        error
    end
  end

  defp collect(_queue, _seq, 0, _remaining, acc), do: {:ok, acc}

  defp collect(queue, seq, limit, remaining, acc) do
    case :queue.out(queue) do
      {{:value, {event_seq, _, _}}, rest} when event_seq <= seq ->
        collect(rest, seq, limit, remaining, acc)

      {{:value, {_, encoded, bytes}}, rest} when bytes - 1 <= remaining ->
        event = :erlang.binary_to_term(encoded)
        collect(rest, seq, limit - 1, remaining - (bytes - 1), [event | acc])

      {{:value, {_, _, bytes}}, _rest} when acc == [] ->
        {:error, {:event_too_large, bytes + 6}}

      _ ->
        {:ok, acc}
    end
  end
end
