defmodule ExAgent.EventTest do
  use ExUnit.Case, async: true

  alias ExAgent.Event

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
          payload: %{tool_name: "roll_dice", status: :succeeded}
        )

      assert event.seq == 7
      assert event.source == :run
      assert event.run_id == "run_abc"
      assert event.request_id == "req_1"
      assert event.agent_id == "agent_dm"
      assert event.payload.tool_name == "roll_dice"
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
    test "result fields fail independently when a JSON encoder exits" do
      fragment = Jason.Fragment.new(fn _ -> exit(:encoder_unavailable) end)

      response =
        ExAgent.Message.new_response([
          %ExAgent.Message.Part.ToolCall{
            tool_name: "test",
            tool_call_id: "call",
            args: %{"item" => fragment}
          }
        ])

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
