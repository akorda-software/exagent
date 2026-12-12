defmodule ExAgent.Coordination.JournalTest do
  use ExUnit.Case, async: true
  alias ExAgent.Coordination.{Bus, Journal, Signal}

  setup do
    %{bus: start_supervised!({Bus, name: __MODULE__.Bus})}
  end

  defp journal(bus, opts) do
    start_supervised!({Journal, [bus: bus, max_message_queue_len: 2_000] ++ opts})
  end

  defp publish(bus, signals) do
    assert {:ok, %{deliveries: deliveries}} = Bus.publish(bus, signals)
    assert Enum.all?(deliveries, &(&1.status == :accepted))
  end

  test "malformed messages leave the journal alive and its cursor unchanged", %{bus: bus} do
    j = journal(bus, [])
    signal = Signal.new!("review.done", %{}, metadata: %{traceparent: nil})
    {:ok, [], cursor} = Journal.events_since(j, :origin, "**", 1)

    send(j, {:signal, Map.delete(signal, :id)})
    send(j, {:signal, %{signal | metadata: %{traceparent: <<255>>}}})
    assert {:ok, [], ^cursor} = Journal.events_since(j, cursor, "**", 1)

    publish(bus, signal)
    assert {:ok, [{_, ^signal}], _} = Journal.events_since(j, cursor, "**", 1)
  end

  test "an expired cursor differs from the earliest retained page after 1000 sends", %{bus: bus} do
    j = journal(bus, max_entries: 100)
    {:ok, [], cursor} = Journal.events_since(j, :origin, "**", 1)
    publish(bus, for(n <- 1..1_000, do: Signal.new!("orders.paid", n)))
    assert {:error, :cursor_expired} = Journal.events_since(j, cursor, "**", 100)
    assert {:ok, page, last} = Journal.events_since(j, :oldest, "**", 101)

    assert Enum.map(page, fn {{_, seq}, event} -> {seq, event.data} end) ==
             Enum.map(901..1_000, &{&1, &1})

    assert {:ok, [], ^last} = Journal.events_since(j, last, "**", 100)
  end

  test "100 envelopes with identical time retain their sequence, topic and causal links", %{
    bus: bus
  } do
    j = journal(bus, [])
    time = ~U[2026-01-01 00:00:00.000Z]
    root = Signal.new!("orders.created", 1, time: time, correlation_id: "trace")
    child = Signal.child!(root, "orders.paid", 2, time: time)
    leaf = Signal.child!(child, "orders.done", 3, time: time)

    publish(bus, [
      root,
      child,
      leaf | for(n <- 4..100, do: Signal.new!("secrets.other", n, time: time))
    ])

    assert {:ok, page, _} = Journal.events_since(j, :origin, "**", 100)

    assert Enum.map(page, fn {{_, seq}, signal} -> {seq, signal.time} end) ==
             Enum.map(1..100, &{&1, time})

    assert {:ok, [{_, ^child}], _} =
             Journal.events_since(j, :origin, "orders.*", 100,
               correlation_id: "trace",
               causation_id: root.id
             )

    assert {:ok, [^root, ^child, ^leaf], :root} = Journal.trace_chain(j, leaf.id, 3)
    assert {:ok, [^child, ^leaf], :limit} = Journal.trace_chain(j, leaf.id, 2)
    assert {:ok, [], :missing} = Journal.trace_chain(j, "unknown", 2)
  end

  test "a saturated or dead journal leaves the other destination independently observable", %{
    bus: bus
  } do
    j =
      start_supervised!({Journal, name: __MODULE__.Recorded, bus: bus, max_message_queue_len: 1})

    {:ok, other} = Bus.subscribe(bus, "**", pid: self())
    s = Signal.new!("orders.paid")
    :sys.suspend(j)

    try do
      publish(bus, s)
      {:ok, %{deliveries: receipts}} = Bus.publish(bus, s)
      assert Enum.any?(receipts, &(&1.target == j and &1.status == :busy))
      assert Enum.any?(receipts, &(&1.subscription_id == other and &1.status == :accepted))
    after
      :sys.resume(j)
    end

    {:ok, _, cursor} = Journal.events_since(j, :origin, "**", 1)
    ref = Process.monitor(j)
    Process.exit(j, :kill)
    assert_receive {:DOWN, ^ref, :process, ^j, :killed}
    {:ok, %{deliveries: receipts}} = Bus.publish(bus, s)
    assert Enum.any?(receipts, &(&1.subscription_id == other and &1.status == :accepted))
    replacement = await_replacement(j)
    assert {:ok, _, _} = Journal.events_since(replacement, :origin, "**", 1)
    publish(bus, s)
    assert {:ok, [_ | _], _} = Journal.events_since(replacement, :origin, "**", 10)
    assert {:error, :cursor_expired} = Journal.events_since(replacement, cursor, "**", 1)
  end

  defp await_replacement(old, tries \\ 100)
  defp await_replacement(_, 0), do: flunk("journal did not restart")

  defp await_replacement(old, tries) do
    case Process.whereis(__MODULE__.Recorded) do
      new when is_pid(new) and new != old ->
        new

      _ ->
        Process.sleep(1)
        await_replacement(old, tries - 1)
    end
  end

  def measure(_, measurements, metadata, {journal, owner}) when journal == self(),
    do: send(owner, {:append, measurements, metadata})

  def measure(_, _, _, _), do: :ok

  test "byte eviction and an oversized envelope expose gaps even when the ring becomes empty", %{
    bus: bus
  } do
    small = Signal.new!("orders.paid", :small)
    j = journal(bus, max_bytes: byte_size(:erlang.term_to_binary(small)) * 2)
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:exagent, :coordination, :journal, :append],
        &__MODULE__.measure/4,
        {j, self()}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    publish(bus, [small, small, small])
    assert {:ok, [{_, ^small}, {pos, ^small}], last} = Journal.events_since(j, :oldest, "**", 99)
    assert pos == last
    :ok = Journal.subscribe(j, "**", self())
    publish(bus, Signal.new!("orders.paid", :binary.copy("x", 5_000)))
    assert_receive {:journal, ^j, {_, 4}}
    assert_received {:append, %{bytes: 0, entries: 0, expired: 3}, %{outcome: :oversized}}
    assert {:error, :cursor_expired} = Journal.events_since(j, pos, "**", 10)
    assert {:ok, [], {_, 4}} = Journal.events_since(j, :oldest, "**", 10)
  end

  test "watches are bounded, one shot and monitored", %{bus: bus} do
    j = journal(bus, max_watchers: 1)
    sleeper = spawn(fn -> Process.sleep(:infinity) end)
    assert :ok = Journal.subscribe(j, "orders.*", sleeper)
    assert :ok = Journal.subscribe(j, "orders.*", sleeper)
    assert {:error, :max_watchers} = Journal.subscribe(j, "**", self())
    ref = Process.monitor(sleeper)
    Process.exit(sleeper, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    # A monitor DOWN from a different sender may still be in transit.
    for _ <- 1..100, reduce: :waiting do
      :ok ->
        :ok

      :waiting ->
        case Journal.subscribe(j, "orders.*", self()) do
          :ok ->
            :ok

          {:error, :max_watchers} ->
            Process.sleep(1)
            :waiting
        end
    end
    |> then(&assert(&1 == :ok))

    publish(bus, [
      Signal.new!("secrets.value"),
      Signal.new!("orders.created"),
      Signal.new!("orders.paid")
    ])

    assert_receive {:journal, ^j, {_, 2}}
    assert {:ok, page, _} = Journal.events_since(j, :origin, "orders.*", 3)
    assert length(page) == 2
    refute_received {:journal, _, _}
  end
end
