defmodule ExAgent.Coordination.SignalTest do
  use ExUnit.Case, async: true

  alias ExAgent.Coordination.Signal

  describe "new/3 and new!/3" do
    test "builds a signal with generated id, UTC time, and empty data/metadata defaults" do
      assert {:ok, %Signal{} = sig} = Signal.new("order.eu.paid")
      assert String.starts_with?(sig.id, "sig_")
      assert sig.type == "order.eu.paid"
      assert %DateTime{} = sig.time
      assert sig.source == nil
      assert sig.subject == nil
      assert sig.correlation_id == nil
      assert sig.causation_id == nil
      assert sig.data == %{}
      assert sig.metadata == %{}
    end

    test "accepts explicit data and all envelope options including metadata[:traceparent]" do
      now = ~U[2026-12-05 15:00:00Z]
      tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

      sig =
        Signal.new!(
          "Order_v2.eu-west.paid-1",
          %{total: 250, currency: "EUR"},
          id: "sig_custom_1",
          source: "/webhook/stripe",
          subject: "order-17",
          time: now,
          correlation_id: "corr-99",
          causation_id: "cause-12",
          metadata: %{traceparent: tp, tenant: "acme"}
        )

      assert sig.id == "sig_custom_1"
      assert sig.type == "Order_v2.eu-west.paid-1"
      assert sig.source == "/webhook/stripe"
      assert sig.subject == "order-17"
      assert sig.time == now
      assert sig.correlation_id == "corr-99"
      assert sig.causation_id == "cause-12"
      assert sig.data == %{total: 250, currency: "EUR"}
      assert sig.metadata == %{traceparent: tp, tenant: "acme"}
    end

    test "rejects invalid types with {:error, :invalid_type} in new/3 and ArgumentError in new!/3" do
      invalid_types = [
        "",
        ".",
        ".order",
        "order.",
        "order..paid",
        "order.*",
        "order.**",
        "*",
        "**",
        "order.paid\n",
        "order.paid ",
        "order.café",
        "order/paid",
        :order_paid,
        nil,
        123,
        ["order", "paid"]
      ]

      for bad <- invalid_types do
        assert Signal.valid_type?(bad) == false, "expected invalid: #{inspect(bad)}"
        assert {:error, :invalid_type} = Signal.new(bad, %{}, [])

        assert_raise ArgumentError, ~r/invalid Coordination\.Signal type/, fn ->
          Signal.new!(bad, %{}, [])
        end
      end
    end

    test "validates options strictly at the boundary with ArgumentError" do
      assert_raise ArgumentError, ~r/keyword list/, fn ->
        Signal.new("order.paid", %{}, %{source: "/api"})
      end

      assert_raise ArgumentError, ~r/unknown or duplicate/, fn ->
        Signal.new("order.paid", %{}, bogus: 1)
      end

      assert_raise ArgumentError, ~r/unknown or duplicate/, fn ->
        Signal.new("order.paid", %{}, source: "/a", source: "/b")
      end

      assert_raise ArgumentError, ~r/:id/, fn ->
        Signal.new("order.paid", %{}, id: "")
      end

      assert_raise ArgumentError, ~r/:id/, fn ->
        Signal.new("order.paid", %{}, id: nil)
      end

      assert_raise ArgumentError, ~r/:time/, fn ->
        Signal.new("order.paid", %{}, time: "2026-12-05T00:00:00Z")
      end

      assert_raise ArgumentError, ~r/:time/, fn ->
        Signal.new("order.paid", %{}, time: nil)
      end

      assert_raise ArgumentError, ~r/:source/, fn ->
        Signal.new("order.paid", %{}, source: "")
      end

      assert_raise ArgumentError, ~r/:subject/, fn ->
        Signal.new("order.paid", %{}, subject: 42)
      end

      assert_raise ArgumentError, ~r/:correlation_id/, fn ->
        Signal.new("order.paid", %{}, correlation_id: "")
      end

      assert_raise ArgumentError, ~r/:causation_id/, fn ->
        Signal.new("order.paid", %{}, causation_id: :bad)
      end

      assert_raise ArgumentError, ~r/:metadata/, fn ->
        Signal.new("order.paid", %{}, metadata: [:not, :a, :map])
      end

      assert_raise ArgumentError, ~r/:metadata/, fn ->
        Signal.new("order.paid", %{}, metadata: ~U[2026-12-05 00:00:00Z])
      end

      assert_raise ArgumentError, ~r/:metadata/, fn ->
        Signal.new("order.paid", %{}, metadata: %{traceparent: 123})
      end

      assert_raise ArgumentError, ~r/:metadata/, fn ->
        Signal.new("order.paid", %{}, metadata: %{traceparent: ""})
      end
    end

    test "timestamps must be complete and consistent before UTC normalization" do
      utc = ~U[2026-02-01 10:00:00Z]

      for time <- [
            Map.delete(utc, :second),
            %{utc | day: 30},
            %{utc | hour: 24},
            %{utc | month: :bad},
            %{utc | microsecond: {1, 7}},
            %{utc | time_zone: "Local", utc_offset: 86_400},
            %{utc | time_zone: "Local", utc_offset: -86_399, std_offset: -1},
            %{utc | utc_offset: 3600}
          ] do
        assert_raise ArgumentError, ~r/:time/, fn -> Signal.new("event", %{}, time: time) end
      end

      local = DateTime.shift_zone!(utc, "Europe/Madrid", Tz.TimeZoneDatabase)
      assert {:ok, %{time: ^utc}} = Signal.new("event", %{}, time: local)

      signal = Signal.new!("event", %{}, time: utc)

      for key <- Map.keys(utc) do
        refute Signal.valid?(%{signal | time: Map.delete(utc, key)})
        refute Signal.valid?(%{signal | time: Map.put(utc, key, nil)})
      end
    end

    test "serializes cleanly with Jason" do
      sig = Signal.new!("order.paid", %{total: 42}, source: "/checkout")
      decoded = sig |> Jason.encode!() |> Jason.decode!()
      assert decoded["id"] == sig.id
      assert decoded["type"] == "order.paid"
      assert decoded["source"] == "/checkout"
      assert decoded["data"] == %{"total" => 42}
    end
  end

  describe "child/4 and child!/4" do
    test "chains correlation_id and causation_id across hops and preserves metadata[:traceparent] verbatim" do
      tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

      root =
        Signal.new!(
          "webhook.received",
          %{raw: "secret"},
          source: "/webhook/stripe",
          metadata: %{traceparent: tp, secret_header: "Bearer xyz"}
        )

      assert root.correlation_id == nil
      assert root.causation_id == nil

      assert {:ok, child1} =
               Signal.child(root, "order.validated", %{ok: true},
                 source: "/actor/orders",
                 subject: "order-7",
                 metadata: %{step: 1}
               )

      assert child1.id != root.id
      assert child1.correlation_id == root.id
      assert child1.causation_id == root.id
      assert child1.metadata == %{step: 1, traceparent: tp}
      refute Map.has_key?(child1.metadata, :secret_header)

      child2 = Signal.child!(child1, "order.dispatched", %{carrier: "dhl"})
      assert child2.id != child1.id
      assert child2.correlation_id == root.id
      assert child2.causation_id == child1.id
      assert child2.metadata == %{traceparent: tp}
      assert child2.source == nil
      assert child2.subject == nil
    end

    test "inherits parent's explicit correlation_id when set" do
      root = Signal.new!("job.started", %{}, correlation_id: "req-ext-55")
      {:ok, child} = Signal.child(root, "job.finished")

      assert child.correlation_id == "req-ext-55"
      assert child.causation_id == root.id
      assert child.metadata == %{}
    end

    test "does not inject traceparent when parent lacks one and allows explicit child override" do
      root_no_tp = Signal.new!("a.b")
      {:ok, child_no_tp} = Signal.child(root_no_tp, "c.d")
      assert child_no_tp.metadata == %{}

      tp1 = "00-11111111111111111111111111111111-1111111111111111-01"
      tp2 = "00-22222222222222222222222222222222-2222222222222222-01"
      root_tp = Signal.new!("a.b", %{}, metadata: %{traceparent: tp1})
      {:ok, child_override} = Signal.child(root_tp, "c.d", %{}, metadata: %{traceparent: tp2})
      assert child_override.metadata == %{traceparent: tp2}
    end

    test "rejects invalid child type, non-signal parent, and disallowed causation_id option" do
      root = Signal.new!("order.created")
      assert {:error, :invalid_type} = Signal.child(root, "bad..type")

      assert_raise ArgumentError, ~r/invalid Coordination\.Signal type/, fn ->
        Signal.child!(root, "bad.*")
      end

      assert_raise ArgumentError, ~r/parent/, fn ->
        Signal.child(%{id: "fake"}, "order.paid")
      end

      for missing <- [:id, :correlation_id, :metadata] do
        assert_raise ArgumentError, ~r/parent/, fn ->
          Signal.child(Map.delete(root, missing), "order.paid")
        end
      end

      assert_raise ArgumentError, ~r/unknown or duplicate/, fn ->
        Signal.child(root, "order.paid", %{}, causation_id: "forged")
      end
    end
  end

  describe "strip_content/1" do
    test "empties data and removes non-correlation metadata while keeping correlation keys" do
      tp = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"

      sig =
        Signal.new!(
          "payment.charged",
          %{card_last4: "4242", prompt: "sensitive"},
          source: "/billing",
          subject: "inv-88",
          correlation_id: "corr-1",
          causation_id: "sig_parent",
          metadata: %{
            traceparent: tp,
            correlation_id: "meta-corr",
            causation_id: "meta-cause",
            api_key: "sk-secret",
            user_email: "alice@example.com"
          }
        )

      stripped = Signal.strip_content(sig)

      assert stripped.id == sig.id
      assert stripped.type == sig.type
      assert stripped.source == sig.source
      assert stripped.subject == sig.subject
      assert stripped.time == sig.time
      assert stripped.correlation_id == sig.correlation_id
      assert stripped.causation_id == sig.causation_id
      assert stripped.data == %{}

      assert stripped.metadata == %{
               traceparent: tp,
               correlation_id: "meta-corr",
               causation_id: "meta-cause"
             }
    end

    test "empties non-map data and drops non-string correlation metadata values" do
      sig = %Signal{
        id: "sig_1",
        type: "a.b",
        time: DateTime.utc_now(),
        data: ["raw", "secret"],
        metadata: %{traceparent: %{leaked: "secret"}, other: "drop"}
      }

      stripped = Signal.strip_content(sig)
      assert stripped.data == %{}
      assert stripped.metadata == %{}
    end

    test "undeclared fields cannot retain payloads through stripping" do
      signal = Signal.new!("order.done")
      expanded = Map.put(signal, :debug_data, "private")
      assert Signal.strip_content(expanded) == signal
      refute Signal.valid?(expanded)
    end

    test "raises ArgumentError for non-signal input" do
      assert_raise ArgumentError, ~r/strip_content/, fn ->
        Signal.strip_content(%{data: %{}})
      end
    end
  end
end

defmodule ExAgent.Coordination.SignalAtomSafetyTest do
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.Signal

  test "creating 10,000 signals with distinct types does not grow the atom table" do
    # Warm up any module/regex/function atoms before measuring.
    _ = Signal.new!("warmup.type.0", %{n: 0})

    before_count = :erlang.system_info(:atom_count)

    for i <- 1..10_000 do
      type = "tenant_#{rem(i, 97)}.domain_#{i}.event_#{i * 3}"
      {:ok, sig} = Signal.new(type, %{i: i})
      assert sig.type == type
    end

    after_count = :erlang.system_info(:atom_count)
    assert after_count == before_count
  end
end
