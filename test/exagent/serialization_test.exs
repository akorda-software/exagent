defmodule ExAgent.SerializationTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message, as: M
  alias ExAgent.Message.Part

  describe "Message.to_json / from_json round-trip" do
    test "distinct Text and Thinking identities survive actual JSON bytes" do
      history = [
        M.new_response(
          [
            %Part.Text{content: "visible", id: "text-α"},
            %Part.Thinking{content: "synthetic reasoning", signature: "sig-17", id: "thinking-β"}
          ],
          timestamp: ~U[2026-09-10 09:00:00Z],
          model_name: "synthetic",
          finish_reason: :stop
        )
      ]

      json = M.to_json(history)
      assert [%{"parts" => [text, thinking]}] = Jason.decode!(json)
      assert text == %{"__type__" => "text", "content" => "visible", "id" => "text-α"}

      assert thinking == %{
               "__type__" => "thinking",
               "content" => "synthetic reasoning",
               "signature" => "sig-17",
               "id" => "thinking-β"
             }

      assert {:ok, ^history} = M.from_json(json)
    end

    test "legacy parts without identities remain readable and nil identities are not written" do
      json =
        ~s([{"__type__":"response","parts":[{"__type__":"text","content":"legacy text"},{"__type__":"thinking","content":"legacy thought","signature":"legacy signature"}]}])

      assert {:ok, [%M.Response{parts: [text, thinking]}] = restored} = M.from_json(json)
      assert text == %Part.Text{content: "legacy text", id: nil}

      assert thinking == %Part.Thinking{
               content: "legacy thought",
               signature: "legacy signature",
               id: nil
             }

      assert [%{"parts" => parts}] = Jason.decode!(M.to_json(restored))
      assert Enum.all?(parts, &(not Map.has_key?(&1, "id")))
    end

    test "a full conversation survives encode → decode losslessly" do
      conv = [
        M.new_request(
          [
            %Part.System{content: "be brief"},
            %Part.User{content: "hi"}
          ],
          timestamp: nil
        ),
        M.new_response(
          [
            %Part.Thinking{content: "reasoning", signature: "sig1"},
            %Part.ToolCall{
              tool_name: "get_weather",
              args: %{"city" => "Madrid"},
              tool_call_id: "c1",
              kind: :function
            }
          ],
          usage:
            M.Usage.qualify(%M.Usage{input_tokens: 5, output_tokens: 3, details: %{"total" => 8}}),
          model_name: "gpt",
          finish_reason: :tool_calls,
          timestamp: nil
        ),
        M.new_request(
          [
            %Part.ToolReturn{tool_name: "get_weather", content: "sunny", tool_call_id: "c1"},
            %Part.Retry{content: "try again", tool_name: "x", tool_call_id: "c2"}
          ],
          timestamp: nil
        ),
        M.new_response([%Part.Text{content: "It's sunny in Madrid"}],
          model_name: "gpt",
          timestamp: nil
        )
      ]

      json = M.to_json(conv)
      assert {:ok, decoded} = M.from_json(json)

      assert decoded == conv
    end

    test "tool-call args round-trip whether map or JSON string" do
      call = %Part.ToolCall{tool_name: "f", args: ~s({"x":1}), tool_call_id: "i", kind: :function}
      resp = M.new_response([call], model_name: "m", timestamp: nil)

      assert {:ok, [decoded]} = M.from_json(M.to_json([resp]))
      # args stored as-is (a JSON string), then still decodable via args_as_map
      assert Part.ToolCall.args_as_map(hd(decoded.parts)) == {:ok, %{"x" => 1}}
    end

    test "DateTime timestamps round-trip through ISO8601" do
      ts = ~U[2026-01-15 12:30:00Z]
      msg = M.new_request([%Part.User{content: "x"}], timestamp: ts)
      assert {:ok, [decoded]} = M.from_json(M.to_json([msg]))
      assert decoded.timestamp == ts
    end

    test "timestamps preserve historical offsets in seconds and all measured microseconds" do
      zone = "Europe/Madrid"
      now = ~U[2026-01-15 12:30:00.123Z]
      local = DateTime.shift_zone!(now, zone, Tz.TimeZoneDatabase)
      historical = DateTime.shift_zone!(~U[1900-06-01 10:11:12Z], zone, Tz.TimeZoneDatabase)
      assert rem(historical.utc_offset, 60) != 0

      for time <- [historical, %{now | microsecond: {123_456, 2}}, now, local] do
        request = M.new_request([%Part.User{content: "x", timestamp: time}], timestamp: time)
        response = M.new_response([%Part.Text{content: "y"}], timestamp: time)
        json = M.to_json([request, response])
        assert {:ok, [req, resp]} = M.from_json(json)

        for restored <- [req.timestamp, hd(req.parts).timestamp, resp.timestamp] do
          assert DateTime.compare(restored, time) == :eq
        end

        if time in [now, local] do
          assert Enum.all?(Jason.decode!(json), &(&1["timestamp"] == DateTime.to_iso8601(time)))
        end
      end
    end

    test "a timestamp outside the portable year or offset range cannot turn into a missing date" do
      t = %{~U[9999-12-31 23:59:59Z] | time_zone: "Local", zone_abbr: "L"}

      for time <- [
            %{t | year: 10_000},
            %{t | utc_offset: -1},
            %{t | utc_offset: 86_400},
            %{t | utc_offset: -86_399, std_offset: -1}
          ] do
        assert_raise ArgumentError, fn -> M.new_request([], timestamp: time) end
        assert_raise ArgumentError, fn -> M.to_json([%M.Response{parts: [], timestamp: time}]) end
      end
    end

    test "opaque tool-return content degrades to an inspected string (no crash)" do
      msg =
        M.new_request(
          [%Part.ToolReturn{tool_name: "f", content: {:weird, :tuple}, tool_call_id: "i"}],
          timestamp: nil
        )

      assert {:ok, [decoded]} = M.from_json(M.to_json([msg]))
      assert hd(decoded.parts).content == "{:weird, :tuple}"
    end

    test "bad input -> error" do
      assert {:error, _} = M.from_json("not json")
      assert {:error, _} = M.from_json(Jason.encode!(%{"not" => "a list"}))
    end
  end
end
