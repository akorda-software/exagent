defmodule ExAgent.MediaUsageTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Fixture, Message, Model, ModelRequestParameters, Retention}
  alias ExAgent.Message.{Part.Text, Usage}
  alias ExAgent.Models.Test

  @audio "audio_input_milliseconds"
  @images "output_images"
  @moduletag :tmp_dir

  defp report(units) do
    Map.put(%Usage{input_tokens: nil, output_tokens: nil}, :units, units)
  end

  defp entry(value, quality, availability \\ "available"),
    do: %{"value" => value, "quality" => quality, "availability" => availability}

  test "sums only applicable dimensions, preserves an explicit zero and marks a known subtotal partial" do
    measured = report(%{@images => entry(2, "measured"), @audio => entry(0, "normalized")})
    unknown = report(%{@images => entry(nil, "unknown", "unavailable")})
    tokens = %Usage{input_tokens: 4, output_tokens: 2}

    usage = Usage.sum([tokens, measured, unknown])

    assert usage.units == %{
             @images => entry(2, "measured", "partial"),
             @audio => entry(0, "normalized")
           }

    assert usage.accounting["availability"]["input"] == "partial"
    assert Usage.estimated_cost(usage) == nil
    assert Usage.for_export(usage).units == usage.units
  end

  test "round trips the additive field and restores legacy maps without inventing measurements" do
    raw = report(%{@audio => entry(1300, "normalized")})
    message = Message.new_response([%Text{content: "done"}], usage: raw)
    assert {:ok, [^message]} = message |> List.wrap() |> Message.to_json() |> Message.from_json()

    data = Usage.to_map(raw)
    assert Usage.from_map!(data).units == Map.fetch!(raw, :units)

    legacy = Map.delete(data, "units")
    assert Usage.from_map!(legacy).units == %{}
    assert Usage.to_map(Usage.from_map!(legacy)) == legacy
    assert Usage.from_map!(Map.delete(legacy, "accounting")).units == %{}
  end

  test "rejects unknown dimensions and contradictory coverage and retains units under the usage limit" do
    for units <- [
          %{"vendor_mystery" => entry(1, "measured")},
          %{@audio => entry(100, "unknown", "unavailable")},
          %{@images => entry(nil, "measured")},
          %{@images => entry(1.5, "normalized")}
        ] do
      assert Usage.validate(report(units)) == {:error, :invalid_model_usage}
    end

    valid = report(%{@images => entry(1, "measured")})
    oversized = %{valid | details: %{"unbounded" => String.duplicate("x", 8192)}}

    assert {bounded, {:retention_limit_exceeded, %{boundary: :usage}}} =
             Retention.usage(oversized)

    assert bounded.units == valid.units
    assert Retention.bytes(bounded) <= Retention.usage_bytes()
  end

  test "an exact cassette replays media usage in stream events and the terminal", %{tmp_dir: dir} do
    path = Path.join(dir, "media.json")
    usage = report(%{@audio => entry(456, "normalized")})

    terminal =
      Message.new_response([%Text{content: "answer"}], usage: usage, finish_reason: :stop)

    script = Test.stream([{:usage, usage}], {:finish, terminal})
    assert {:ok, writer} = Fixture.open(path, mode: :record, stream_events: :verbatim)

    recorded =
      Model.request_stream(%Test{script: [script]}, [], nil, %ModelRequestParameters{
        fixture: writer
      })
      |> Enum.to_list()

    assert {:ok, %{recorded: 1}} = Fixture.close(writer)
    assert {:ok, reader} = Fixture.open(path, mode: :replay)

    assert [{:usage, %Usage{units: event_units}}, {:response, replayed, _}] =
             Model.request_stream(%Test{script: [:invalid]}, [], nil, %ModelRequestParameters{
               fixture: reader
             })
             |> Enum.to_list()

    assert [{:usage, %Usage{units: ^event_units}}, {:response, ^replayed, _}] = recorded
    assert event_units == replayed.usage.units
    assert event_units[@audio]["value"] == 456
    assert {:ok, %{hits: 1}} = Fixture.close(reader)
  end

  test "sparse observations and incomplete streams retain the unit as a known subtotal" do
    earlier = Usage.qualify(report(%{@audio => entry(456, "normalized")}))
    absent = report(%{})
    lost = report(%{@audio => Usage.unavailable_unit()})
    fresh = report(%{@audio => entry(572, "reported")})

    for incoming <- [absent, lost] do
      assert Usage.preserve_reported(earlier, incoming).units == %{
               @audio => entry(456, "normalized", "partial")
             }
    end

    assert Usage.preserve_reported(earlier, fresh).units == fresh.units
    assert Usage.partial(earlier).units[@audio]["availability"] == "partial"
  end

  test "content-free event export retains measured usage and omits tool content" do
    units = %{@images => entry(1, "measured")}

    event =
      Event.new(
        type: :tool_call_finished,
        seq: 1,
        payload: %{usage: Usage.to_map(report(units)), content: "private"}
      )
      |> Event.strip_content()

    assert event.payload.usage["units"] == units
    assert event.payload.content == nil
  end
end
