defmodule ExAgent.Event.BufferTest do
  use ExUnit.Case, async: true

  alias ExAgent.Event
  alias ExAgent.Event.Buffer

  test "a retained cursor seeks across transient gaps after count eviction" do
    evicted = Event.new(emitter_id: "source", seq: 1, type: :text_delta)
    first = Event.new(emitter_id: "source", seq: 3, type: :text_delta)
    last = Event.new(emitter_id: "source", seq: 5, type: :run_finished)

    state =
      state(%{max_events: 2, max_bytes: 524_288}, [
        evicted,
        transient(2),
        first,
        transient(4),
        last,
        transient(6)
      ])

    assert is_list(state.events)
    assert {:ok, %{items: [^first], cursor: "source:3"}} = Buffer.page(state, nil, 1)
    assert {:ok, %{items: [^first, ^last], cursor: "source:5"}} = page(state, 1)
    assert {:ok, %{items: [^first, ^last], cursor: "source:5"}} = page(state, 2)
    assert {:ok, %{items: [^last], cursor: "source:5"}} = page(state, 3)
    assert {:ok, %{items: [^last], cursor: "source:5"}} = page(state, 4)
    assert {:ok, %{items: [], cursor: "source:6"}} = page(state, 5)
    assert {:ok, %{items: [], cursor: "source:6"}} = page(state, 6)
    assert {:error, {:cursor_expired, "source:6"}} = page(state, 0)
    assert {:error, {:cursor_expired, "source:6"}} = page(state, 7)
    assert {:error, {:cursor_expired, "source:6"}} = Buffer.page(state, {:ok, "other", 3}, 2)
  end

  test "byte eviction, list framing and an oversized event keep their cursor rules" do
    first = Event.new(emitter_id: "source", seq: 1, type: :text_delta)
    second = Event.new(emitter_id: "source", seq: 2, type: :text_delta)
    third = Event.new(emitter_id: "source", seq: 3, type: :text_delta)

    buffer_bytes = :erlang.external_size(second) + :erlang.external_size(third)
    state = state(%{max_events: 8, max_bytes: buffer_bytes}, [first, second, third])
    assert {:ok, %{items: [^second, ^third], cursor: "source:3"}} = page(state, 1)
    assert {:error, {:cursor_expired, "source:3"}} = page(state, 0)

    exact = :erlang.external_size([second])
    assert {:ok, %{items: [^second], cursor: "source:2"}} = page(state, 1, exact)
    assert {:error, {:event_too_large, ^exact}} = page(state, 1, exact - 1)

    oversized = %{
      third
      | seq: 4,
        payload: %{text: String.duplicate("x", buffer_bytes)}
    }

    state = Buffer.push(%{state | seq: 4}, oversized)
    assert {:error, {:cursor_expired, "source:4"}} = page(state, 3)
    assert {:ok, %{items: [], cursor: "source:4"}} = page(state, 4)

    last = %{third | seq: 5}
    state = Buffer.push(%{state | seq: 5}, last)
    assert {:ok, %{items: [^last], cursor: "source:5"}} = page(state, 4)
  end

  test "indexed pages preserve the gap and byte rules after promotion and eviction" do
    retained =
      for seq <- 1..34 do
        Event.new(emitter_id: "source", seq: 2 * seq, type: :text_delta)
      end

    events = Enum.flat_map(retained, fn event -> [transient(event.seq - 1), event] end)
    state = state(%{max_events: 33, max_bytes: 524_288}, events)
    assert :gb_trees.size(state.events) == 33
    assert {:error, {:cursor_expired, "source:68"}} = page(state, 1)

    [penultimate, last] = Enum.take(retained, -2)
    exact = :erlang.external_size([penultimate, last])
    assert {:ok, %{items: [^penultimate, ^last], cursor: "source:68"}} = page(state, 65, exact)
    assert {:ok, %{items: [^penultimate], cursor: "source:66"}} = page(state, 65, exact - 1)
    assert {:ok, %{items: [^last], cursor: "source:68"}} = page(state, 66)
    assert {:ok, %{items: [], cursor: "source:68"}} = page(state, 68)
  end

  defp transient(seq) do
    Event.new(emitter_id: "source", seq: seq, type: :tool_data, payload: %{transient: true})
  end

  defp page(state, seq, bytes \\ nil), do: Buffer.page(state, {:ok, "source", seq}, 8, bytes)

  defp state(limits, events) do
    initial = %{
      event_buffer: limits,
      events: Buffer.empty(),
      event_count: 0,
      event_bytes: 0,
      event_floor: 0,
      emitter_id: "source",
      seq: 0
    }

    Enum.reduce(events, initial, fn event, state ->
      Buffer.push(%{state | seq: event.seq}, event)
    end)
  end
end
