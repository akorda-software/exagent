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

    %{
      state
      | events: :queue.in({event, bytes}, state.events),
        event_count: state.event_count + 1,
        event_bytes: state.event_bytes + bytes
    }
    |> trim_events(limits)
  end

  defp trim_events(state, %{max_events: max_events, max_bytes: max_bytes} = limits) do
    if state.event_count > max_events or state.event_bytes > max_bytes do
      {{:value, {event, bytes}}, events} = :queue.out(state.events)

      trim_events(
        %{
          state
          | events: events,
            event_count: state.event_count - 1,
            event_bytes: state.event_bytes - bytes,
            event_floor: event.seq
        },
        limits
      )
    else
      state
    end
  end

  def page(state, cursor, limit) do
    head = state.emitter_id <> ":" <> Integer.to_string(state.seq)

    case cursor do
      nil ->
        read(state, 0, limit, head)

      {:ok, emitter, seq}
      when emitter == state.emitter_id and seq >= state.event_floor and seq <= state.seq ->
        read(state, seq, limit, head)

      _ ->
        {:error, {:cursor_expired, head}}
    end
  end

  defp read(_state, _seq, 0, head), do: {:ok, %{items: [], cursor: head}}

  defp read(state, seq, limit, head) do
    items =
      state.events
      |> Stream.unfold(fn queue ->
        case :queue.out(queue) do
          {{:value, {event, _}}, rest} -> {event, rest}
          {:empty, _} -> nil
        end
      end)
      |> Stream.drop_while(&(&1.seq <= seq))
      |> Enum.take(limit)

    cursor =
      case List.last(items) do
        nil -> head
        event -> ExAgent.Event.cursor(event)
      end

    {:ok, %{items: items, cursor: cursor}}
  end
end
