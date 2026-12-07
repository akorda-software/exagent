defmodule ExAgent.Coordination.CloudEventTest do
  use ExUnit.Case, async: true
  use ExUnitProperties
  alias ExAgent.Coordination.Signal

  @fixture Path.expand("../fixtures/coordination/flattened_extension_cloudevent.json", __DIR__)

  test "reads a third-party serializer's flattened extension and version" do
    assert {:ok, signal} = Signal.from_cloudevent(File.read!(@fixture))
    assert signal.id == "fixture-order-17"
    assert signal.metadata == %{"tenantid" => "t-9", "producer_schema_version" => 1}
    assert {:ok, wire} = Signal.to_cloudevent(signal)
    assert wire["specversion"] == "1.0"
    assert wire["tenantid"] == "t-9"
    assert {:ok, ^signal} = Signal.from_cloudevent(Jason.encode!(wire))
  end

  property "structured JSON round-trips the entire supported Signal without coercion" do
    scalar = one_of([integer(), float(), string(:utf8), boolean(), constant(nil)])
    data = tree(scalar, fn child -> one_of([list_of(child), map_of(string(:utf8), child)]) end)

    check all(
            value <- data,
            metadata <- map_of(string(:utf8), data),
            optional <- member_of([nil, "opaque"])
          ) do
      signal =
        Signal.new!("order.paid", value,
          source: "/orders",
          subject: optional,
          correlation_id: optional,
          causation_id: optional,
          metadata: Map.merge(metadata, %{"tenantid" => "blue", "subject" => 42})
        )

      assert {:ok, event} = Signal.to_cloudevent(signal)
      assert event["specversion"] == "1.0"
      assert event["tenantid"] == "blue"
      assert {:ok, ^signal} = Signal.from_cloudevent(event)
      assert {:ok, ^signal} = event |> Jason.encode!() |> Signal.from_cloudevent()
    end
  end

  test "checks raw byte length before invoking the JSON decoder, even for invalid JSON" do
    limit = 1_048_576
    assert {:error, :too_large} = Signal.from_cloudevent(:binary.copy(<<255>>, limit + 1))
    assert {:error, :invalid_json} = Signal.from_cloudevent(:binary.copy(<<255>>, limit))
    assert {:error, :too_large} = Signal.from_cloudevent("xxx", max_bytes: 2)
    assert {:error, :too_large} = Signal.from_cloudevent(%{"x" => 1}, max_bytes: 2)
  end

  test "native trace context, reserved metadata names and nested JSON round-trip together" do
    metadata = %{
      "traceparent" => "host",
      "exagentmetadata" => %{"a" => [nil]},
      "exagentnativetrace" => false,
      traceparent: "native"
    }

    signal = Signal.new!("event", nil, source: "/", metadata: metadata)
    assert {:ok, %{"traceparent" => "native"} = event} = Signal.to_cloudevent(signal)
    assert {:ok, ^signal} = event |> Jason.encode!() |> Signal.from_cloudevent()
  end

  test "rejects information it cannot represent with content-free reasons" do
    signal = Signal.new!("test", %{"secret" => true}, source: "/a")
    assert {:ok, event} = Signal.to_cloudevent(signal)

    for version <- ["1.0", "1.0.0", "1.0.24"],
        do: assert({:ok, ^signal} = Signal.from_cloudevent(%{event | "specversion" => version}))

    for version <- ["1", "1.1", "1.0.x", "1.0.0.0", nil],
        do:
          assert(
            {:error, :unsupported_version} =
              Signal.from_cloudevent(%{event | "specversion" => version})
          )

    for field <- ["id", "source", "time", "type"] do
      assert {:error, :invalid_attribute} = Signal.from_cloudevent(Map.delete(event, field))
    end

    assert {:error, :invalid_json} = Signal.from_cloudevent(~s({"id":1,"id":2}))

    assert {:error, :unsupported_content} =
             Signal.from_cloudevent(Map.put(event, "data_base64", "AA=="))

    assert {:error, :unsupported_content} =
             Signal.from_cloudevent(Map.put(event, "dataschema", "urn:schema"))

    assert {:error, :invalid_attribute} = Signal.to_cloudevent(%{signal | source: nil})

    for bad <- [%{secret: "private"}, self(), <<255>>, {:private, 1}] do
      assert {:error, :unrepresentable} = Signal.to_cloudevent(%{signal | data: bad})
    end

    assert {:error, :unrepresentable} =
             Signal.to_cloudevent(%{signal | metadata: %{private: "secret"}})

    assert_raise ArgumentError, fn -> Signal.from_cloudevent(event, accept_unknown: true) end
  end
end
