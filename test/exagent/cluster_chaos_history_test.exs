defmodule ExAgent.ClusterChaosHistoryTest do
  use ExUnit.Case, async: true

  alias ExAgent.Retention.Subject
  alias ExAgent.Test.ClusterChaos.History

  @subject History.subject("history", "conversation")
  @other_subject History.subject("history", "other")
  @current ["second-owner", "second-attempt", 2]
  @stale ["first-owner", "first-attempt", 1]

  setup do
    "agent:" <> identity = @subject

    events = [
      write(1, @stale),
      effect(@subject, "once"),
      write(2, @current),
      probe(@current),
      probe(@stale),
      %{"kind" => "ack", "call" => 4, "status" => "ok"},
      %{"kind" => "ack", "call" => 5, "status" => "error"},
      %{
        "kind" => "tombstone",
        "key" => "retention_subject:" <> Subject.key(identity),
        "phase" => "sealed"
      },
      effect(@other_subject, "another"),
      %{"kind" => "call", "details" => %{"usage" => "unknown"}},
      %{
        "kind" => "ack",
        "call" => 10,
        "status" => "ok",
        "usage" => %{"status" => "unknown", "measurement" => nil}
      }
    ]

    %{events: stamp(events)}
  end

  test "accepts a replacement, a rejected stale writer and effects on another subject", %{
    events: events
  } do
    assert :ok = History.verify(events)
  end

  test "a duplicate effect fails even with a second subject", %{events: events} do
    assert {:error, {:duplicate_effect, "once", [_, _]}} =
             History.verify(stamp(events ++ [effect(@other_subject, "once")]))
  end

  test "a repeated or lower committed revision fails", %{events: events} do
    for revision <- [1, 0] do
      mutated = List.update_at(events, 2, &Map.put(&1, "revision", revision))

      assert {:error, {:nonmonotone_revision, {@subject, "lifetime"}, _}} =
               History.verify(mutated)
    end
  end

  test "accepting a second epoch on the current revision fails", %{events: events} do
    mutated = List.update_at(events, 6, &Map.put(&1, "status", "ok"))

    assert {:error, {:multiple_owners, {@subject, "lifetime", 2}, _}} = History.verify(mutated)
  end

  test "a persisted write or external effect after the seal fails", %{events: events} do
    for event <- [write(3, nil), effect(@subject, "late")] do
      assert {:error, {:write_after_seal, %{"subject" => @subject}}} =
               History.verify(stamp(events ++ [event]))
    end
  end

  test "unknown usage rejects measured or masked zeros", %{events: events} do
    for usage <- [
          %{"status" => "reported", "measurement" => %{"input_tokens" => 0}},
          %{"status" => "unknown", "measurement" => %{"output_tokens" => 0}},
          %{
            "status" => "unknown",
            "measurement" => %{"accounting" => %{"cost" => %{"cents" => 0}}}
          }
        ] do
      mutated = List.update_at(events, -1, &Map.put(&1, "usage", usage))
      assert {:error, {:unknown_usage, %{"seq" => 11}}} = History.verify(mutated)
    end
  end

  test "timer history binds each delivery to one due CAS" do
    pending = Map.merge(write(1, nil), %{"timers" => %{"timer" => 100}, "state" => "pending"})

    wake =
      Map.merge(write(2, nil), %{
        "operation" => "wake_timer",
        "state" => "ready",
        "store_time" => 100,
        "timers" => %{}
      })

    delivery = Map.put(authority(2, nil), "kind", "timer_delivery")
    assert :ok = History.verify(stamp([pending, wake, delivery]))

    early = %{wake | "store_time" => 99}
    assert {:error, {:invalid_timer_commit, _}} = History.verify(stamp([pending, early]))

    supplied = %{early | "operation" => "supply_result"}
    assert :ok = History.verify(stamp([pending, supplied]))
    late = %{supplied | "store_time" => 100}
    assert {:error, {:invalid_timer_commit, _}} = History.verify(stamp([pending, late]))

    assert {:error, {:duplicate_timer_delivery, {@subject, "lifetime", 2}, _}} =
             History.verify(stamp([pending, wake, delivery, delivery]))

    assert {:error, {:unconfirmed_timer_delivery, _}} =
             History.verify(stamp([pending, delivery, wake]))

    assert {:error, {:invalid_timer_commit, _}} =
             History.verify(
               stamp([pending, wake, %{pending | "revision" => 3}, %{wake | "revision" => 4}])
             )
  end

  defp write(revision, epoch) do
    Map.merge(authority(revision, epoch), %{"kind" => "store_write", "key" => @subject})
  end

  defp effect(subject, key) do
    %{"kind" => "effect", "subject" => subject, "stage" => "write", "effect_key" => key}
  end

  defp probe(epoch) do
    %{"kind" => "call", "operation" => "authority_probe", "details" => authority(2, epoch)}
  end

  defp authority(revision, epoch) do
    %{"subject" => @subject, "record_id" => "lifetime", "revision" => revision, "epoch" => epoch}
  end

  defp stamp(events) do
    events |> Enum.with_index(1) |> Enum.map(fn {event, seq} -> Map.put(event, "seq", seq) end)
  end
end
