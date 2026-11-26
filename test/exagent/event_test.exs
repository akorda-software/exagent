defmodule ExAgent.EventTest do
  use ExUnit.Case, async: true

  alias ExAgent.Event
  alias ExAgent.Tool.Identity

  describe "new/1" do
    test "fills id, occurred_at, version, payload and metadata defaults" do
      event = Event.new(type: :run_started, seq: 0)

      assert %Event{} = event
      assert event.type == :run_started
      assert event.seq == 0
      assert event.version == 2
      assert {event.run_id, event.parent_run_id, event.root_run_id} == {nil, nil, nil}
      assert String.starts_with?(event.id, "evt_")
      assert %DateTime{} = event.occurred_at
      assert event.payload == %{}
      assert event.metadata == %{}
    end

    test "requires :type and :seq" do
      assert_raise ArgumentError, fn -> Event.new(type: :run_started) end
      assert_raise ArgumentError, fn -> Event.new(seq: 0) end
    end

    test "honours explicit fields and correlation ids" do
      event =
        Event.new(
          type: :tool_call_finished,
          seq: 7,
          source: :run,
          run_id: "run_abc",
          request_id: "req_1",
          agent_id: "agent_dm",
          payload: %{tool: "roll_dice", status: :succeeded}
        )

      assert event.seq == 7
      assert event.source == :run
      assert event.run_id == "run_abc"
      assert event.request_id == "req_1"
      assert event.agent_id == "agent_dm"
      assert event.payload.tool == "roll_dice"
    end
  end

  describe "strip_content" do
    test "legacy tool names and provider IDs are omitted from memory and decoded event payloads" do
      private = "legacy-private-model-value"
      identity = %{tool_name: private, tool_call_id: private, call_id: private}

      for {type, payload} <- [
            {:tool_call_delta, %{name: private, fragment: private}},
            {:tool_call_started, Map.put(identity, :args, private)},
            {:tool_call_finished, Map.put(identity, :content, private)},
            {:tool_data, Map.put(identity, :data, private)},
            {:approval_requested, %{pending: [Map.merge(identity, %{kind: :approval, id: "a"})]}},
            {:approval_decided, identity},
            {:deferred_result_supplied, identity}
          ],
          fields <- [payload, Jason.decode!(Jason.encode!(payload))] do
        event = Event.new(type: type, seq: 1, payload: fields)
        refute Jason.encode!(Event.strip_content(event)) =~ private
      end
    end

    test "current and legacy tool references survive decoded payloads and repeated exports" do
      reference = Identity.call_ref("run-1", "request-1", "provider-id")
      legacy = Identity.legacy_call_ref("run-1", "provider-id")
      assert "call_v2_" <> _ = reference
      assert "call_" <> _ = legacy
      refute reference == legacy
      refute reference == Identity.call_ref("run-2", "request-1", "provider-id")
      refute reference == Identity.call_ref("run-1", "request-2", "provider-id")
      refute reference == Identity.call_ref("run-1", "request-1", "other-provider-id")

      for ref <- [reference, legacy] do
        wire = %{"call_ref" => ref, "tool" => "declared-tool", "args" => "private"}
        event = Event.new(type: :tool_call_started, seq: 1, payload: wire)
        stripped = Event.strip_content(event)
        assert stripped.payload == %{wire | "args" => nil}
        assert Event.strip_content(stripped) == stripped
      end
    end

    test "metadata is opt-in on ordinary, unknown and terminal events" do
      private = "private-event-canary"
      metadata = %{"region" => private, "release" => "v3", region: "eu", notes: %{text: private}}
      error = Event.error_payload(private)

      for {type, payload, expected} <- [
            {:text_delta, %{step: 1, text: private}, %{step: 1, text: nil}},
            {:future_type, %{text: private}, %{}},
            {:run_finished, %{output: private}, %{output: nil}},
            {:run_failed, error, %{error | reason: error.diagnostic}}
          ] do
        event = Event.new(type: type, seq: 1, metadata: metadata, payload: payload)
        assert Event.strip_content(event) == %{event | metadata: %{}, payload: expected}

        export = Event.strip_content(event, metadata_keys: [:region, "release", :missing])

        assert export == %{
                 event
                 | metadata: %{"release" => "v3", region: "eu"},
                   payload: expected
               }

        refute Jason.encode!(export) =~ private
      end
    end

    test "invalid export options name the key" do
      event = Event.new(type: :future_type, seq: 0)

      for keys <- [:all, "region", [[:nested]], [:region | :tail]] do
        assert_raise ArgumentError, ~r/option :metadata_keys/, fn ->
          Event.strip_content(event, metadata_keys: keys)
        end
      end

      assert_raise ArgumentError, ~r/\[:metadata_keys\]/, fn ->
        Event.strip_content(event, metadata_keys: [], metadata_keys: [:region])
      end

      assert_raise ArgumentError, ~r/\[:metadata\]/, fn ->
        Event.strip_content(event, metadata: [:region])
      end
    end
  end

  describe "topics" do
    test "agent_topic/1" do
      assert Event.agent_topic("dm") == "exagent:agent:dm"
      assert Event.agent_topic(nil) == "exagent:agent"
    end

    test "session_topic/1" do
      assert Event.session_topic("game_1") == "exagent:session:game_1"
      assert Event.session_topic(nil) == "exagent:session"
    end
  end

  describe "serialization" do
    test "terminal output names are optional and checked for both payload key types" do
      for name <- ["quote-1", "9" <> String.duplicate("_", 63)] do
        assert %{output_name: ^name} =
                 Event.result_payload(%{
                   status: :succeeded,
                   output_mode: :tool,
                   output_name: name
                 })

        for key <- [:output_name, "output_name"] do
          event =
            Event.new(type: :run_finished, seq: 0, payload: %{key => name, output: "private"})

          stripped = Event.strip_content(event)
          assert stripped.payload == %{key => name, output: nil}
          assert Event.strip_content(stripped) == stripped
        end
      end

      for name <- [nil, :quote, "", "private output", String.duplicate("x", 65), <<255>>, %{}] do
        result = %{status: :succeeded, output_mode: :tool, output_name: name}
        refute Map.has_key?(Event.result_payload(result), :output_name)

        for key <- [:output_name, "output_name"] do
          event = Event.new(type: :run_finished, seq: 0, payload: %{key => name})
          assert is_nil(Event.strip_content(event).payload[key])
        end
      end

      refute Map.has_key?(
               Event.result_payload(%{status: :succeeded, output_mode: :text, output: "answer"}),
               :output_name
             )

      paused = Event.new(type: :run_paused, seq: 0, payload: %{output_name: "quote"})
      assert Event.strip_content(paused).payload == %{}
    end

    test "an expanded Ecto projection fits the run's JSON payload limit" do
      output = %ExAgent.Test.DefaultOutput{name: String.duplicate("\n", 300), count: 1}
      limit = 512
      assert ExAgent.Retention.bytes(output) < limit

      assert %{output: %{serialization_error: true}, output_kind: :structured, output_text: nil} =
               Event.result_payload(%{
                 output: output,
                 status: :succeeded,
                 retention: %{max_payload_bytes: limit}
               })
    end

    test "result fields fail independently when a JSON encoder exits" do
      fragment = Jason.Fragment.new(fn _ -> exit(:encoder_unavailable) end)

      response =
        %ExAgent.Message.Response{
          parts: [
            %ExAgent.Message.Part.ToolCall{
              tool_name: "test",
              tool_call_id: "call",
              args: %{"item" => fragment}
            }
          ]
        }

      payload =
        Event.result_payload(%{
          output: ~D[2026-11-22],
          messages: [response],
          new_messages: [response],
          pending_response: response,
          usage: %{"item" => fragment},
          request_count: 1
        })

      assert %{
               output: "2026-11-22",
               output_kind: :structured,
               output_text: nil,
               new_messages: nil,
               pending_response: nil,
               usage: nil,
               request_count: 1
             } = payload

      # v2: the terminal carries the turn, never the whole history or the steps.
      refute Map.has_key?(payload, :messages)
      refute Map.has_key?(payload, :steps)
    end

    test "round-trips through JSON with all envelope fields" do
      timestamp = ~U[2026-09-10 09:00:00Z]

      event =
        Event.new(
          id: "evt_fixed",
          emitter_id: "emitter_fixed",
          occurred_at: timestamp,
          type: :run_finished,
          seq: 3,
          source: :run,
          agent_id: "agent_x",
          run_id: "run_1",
          parent_run_id: "run_0",
          root_run_id: "run_0",
          request_id: "req_1",
          session_id: "session_1",
          participant_id: "participant_1",
          metadata: %{tenant: "synthetic"},
          payload: %{request_count: 2, usage: %{input_tokens: 10, output_tokens: 4}}
        )

      json = Jason.encode!(event)
      decoded = Jason.decode!(json)

      assert decoded == %{
               "version" => 2,
               "id" => "evt_fixed",
               "emitter_id" => "emitter_fixed",
               "namespace" => nil,
               "occurred_at" => "2026-09-10T09:00:00Z",
               "type" => "run_finished",
               "seq" => 3,
               "source" => "run",
               "agent_id" => "agent_x",
               "run_id" => "run_1",
               "parent_run_id" => "run_0",
               "root_run_id" => "run_0",
               "request_id" => "req_1",
               "session_id" => "session_1",
               "participant_id" => "participant_1",
               "metadata" => %{"tenant" => "synthetic"},
               "payload" => %{
                 "request_count" => 2,
                 "usage" => %{"input_tokens" => 10, "output_tokens" => 4}
               }
             }
    end
  end
end
