defmodule ExAgent.Chat.AGUITest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.{
    Catalog,
    Chat,
    Coordination,
    Event,
    Guardrail,
    Jobs,
    Message,
    Permissions,
    PubSub,
    RequestError,
    Server,
    Store,
    Tool
  }

  alias ExAgent.Chat.AGUI
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test

  test "streams a complete run with ordered text, interleaved tools and state patches" do
    {state, events} =
      encode(encoder(), [
        event(1, :run_started, %{prompt: "private input"}),
        event(2, :run_step_started, %{step: 1}),
        event(3, :text_delta, visible("Checking")),
        event(4, :text_delta, visible(" stock.")),
        event(5, :tool_call_started, %{tool: "stock", call_ref: "a", args: %{"sku" => "A"}}),
        event(6, :tool_call_started, %{tool: "stock", call_ref: "b", args: %{"sku" => "B"}}),
        event(7, :tool_call_finished, returned("b", %{"count" => 2})),
        event(8, :tool_call_finished, returned("a", "sold out")),
        event(9, :run_step_finished, %{step: 1, outcome: :continued}),
        event(10, :run_step_started, %{step: 2}),
        event(11, :text_delta, visible("B ")),
        event(12, :text_delta, visible("is available.")),
        event(13, :run_finished, success("B is available."))
      ])

    assert events == [
             start("wire"),
             %{"type" => "STATE_SNAPSHOT", "snapshot" => %{"step" => nil}},
             patch(1),
             %{
               "type" => "TEXT_MESSAGE_START",
               "messageId" => "wire:text:3",
               "role" => "assistant"
             },
             %{
               "type" => "TEXT_MESSAGE_CONTENT",
               "messageId" => "wire:text:3",
               "delta" => "Checking"
             },
             %{
               "type" => "TEXT_MESSAGE_CONTENT",
               "messageId" => "wire:text:3",
               "delta" => " stock."
             },
             %{
               "type" => "TOOL_CALL_START",
               "toolCallName" => "stock",
               "toolCallId" => "a",
               "parentMessageId" => "wire:text:3"
             },
             %{"type" => "TOOL_CALL_ARGS", "toolCallId" => "a", "delta" => ~s({"sku":"A"})},
             %{"type" => "TOOL_CALL_END", "toolCallId" => "a"},
             %{
               "type" => "TOOL_CALL_START",
               "toolCallName" => "stock",
               "toolCallId" => "b",
               "parentMessageId" => "wire:text:3"
             },
             %{"type" => "TOOL_CALL_ARGS", "toolCallId" => "b", "delta" => ~s({"sku":"B"})},
             %{"type" => "TOOL_CALL_END", "toolCallId" => "b"},
             %{
               "type" => "TOOL_CALL_RESULT",
               "toolCallId" => "b",
               "messageId" => "wire:tool:7",
               "content" => ~s({"count":2}),
               "metadata" => %{
                 "exagent" => %{"status" => "succeeded", "contentWithheld" => false}
               }
             },
             %{
               "type" => "TOOL_CALL_RESULT",
               "toolCallId" => "a",
               "messageId" => "wire:tool:8",
               "content" => "sold out",
               "metadata" => %{
                 "exagent" => %{"status" => "succeeded", "contentWithheld" => false}
               }
             },
             %{"type" => "TEXT_MESSAGE_END", "messageId" => "wire:text:3"},
             patch(2),
             %{
               "type" => "TEXT_MESSAGE_START",
               "messageId" => "wire:text:11",
               "role" => "assistant"
             },
             %{"type" => "TEXT_MESSAGE_CONTENT", "messageId" => "wire:text:11", "delta" => "B "},
             %{
               "type" => "TEXT_MESSAGE_CONTENT",
               "messageId" => "wire:text:11",
               "delta" => "is available."
             },
             %{"type" => "TEXT_MESSAGE_END", "messageId" => "wire:text:11"},
             finished("wire", %{"type" => "success"}) |> Map.put("result", "B is available.")
           ]

    assert AGUI.finished?(state)
  end

  test "a pause closes the attempt and a later edit belongs to a new wire run" do
    request = %{
      kind: :approval,
      id: "review",
      call_ref: "call",
      tool: "stock",
      args: %{"private" => true}
    }

    terminal = event(3, :run_paused, %{status: :paused, persistence: %{status: :confirmed}})

    decision =
      event(4, :approval_decided, %{
        action: :edit,
        approval_id: "review",
        call_ref: "call",
        tool: "stock",
        args: %{"private" => true}
      })

    {state, events} =
      encode(encoder(), [
        event(1, :run_started),
        event(2, :approval_requested, %{pending: [request, request]}),
        terminal,
        decision
      ])

    assert events == [
             start("wire"),
             %{"type" => "STATE_SNAPSHOT", "snapshot" => %{"step" => nil}},
             %{
               "type" => "CUSTOM",
               "name" => "exagent.approval",
               "value" => %{
                 "status" => "requested",
                 "items" => [%{"id" => "review", "callRef" => "call", "tool" => "stock"}]
               }
             },
             finished("wire", %{
               "type" => "interrupt",
               "interrupts" => [%{"id" => "review", "reason" => "approval_required"}]
             })
           ]

    assert AGUI.finished?(state)
    assert {^state, []} = AGUI.push(state, decision)

    {state, events} =
      encode(encoder(run_id: "resume"), [
        decision,
        event(5, :run_started),
        event(6, :run_finished, %{
          status: :succeeded,
          persistence: %{status: :confirmed},
          output_kind: :structured,
          output: %{"count" => 7}
        })
      ])

    assert events == [
             start("resume"),
             %{"type" => "STATE_SNAPSHOT", "snapshot" => %{"step" => nil}},
             %{
               "type" => "CUSTOM",
               "name" => "exagent.approval",
               "value" => %{
                 "status" => "decided",
                 "action" => "edit",
                 "approvalId" => "review",
                 "callRef" => "call",
                 "tool" => "stock"
               }
             },
             %{
               "type" => "TEXT_MESSAGE_START",
               "messageId" => "resume:text:6",
               "role" => "assistant"
             },
             %{
               "type" => "TEXT_MESSAGE_CONTENT",
               "messageId" => "resume:text:6",
               "delta" => ~s({"count":7})
             },
             %{"type" => "TEXT_MESSAGE_END", "messageId" => "resume:text:6"},
             finished("resume", %{"type" => "success"}) |> Map.put("result", %{"count" => 7})
           ]

    assert AGUI.finished?(state)
  end

  test "confirmed deferrals link the native interrupt to the admitted tool call" do
    {state, events} =
      encode(encoder(), [
        event(1, :run_started),
        event(2, :tool_call_started, %{tool: "scan", call_ref: "active", args: %{}}),
        event(3, :tool_call_finished, %{call_ref: "active", status: :deferred}),
        event(4, :approval_requested, %{
          pending: [%{kind: :deferred, id: "wait", call_ref: "active", tool: "scan"}]
        }),
        event(5, :run_paused, %{status: :paused, persistence: %{status: :confirmed}})
      ])

    assert AGUI.finished?(state)

    assert Enum.map(events, & &1["type"]) ==
             ~w(RUN_STARTED STATE_SNAPSHOT TOOL_CALL_START TOOL_CALL_ARGS TOOL_CALL_END RUN_FINISHED)

    assert List.last(events) ==
             finished("wire", %{
               "type" => "interrupt",
               "interrupts" => [
                 %{
                   "id" => "wait",
                   "reason" => "deferred_result_required",
                   "toolCallId" => "active"
                 }
               ]
             })

    {state, resumed} =
      encode(encoder(run_id: "resume"), [
        event(6, :deferred_result_supplied, %{deferral_id: "wait", call_ref: "active"}),
        event(7, :run_started),
        event(8, :tool_call_finished, returned("active", "scan complete")),
        event(9, :run_finished, success("Done."))
      ])

    assert AGUI.finished?(state)

    assert Enum.map(resumed, & &1["type"]) ==
             ~w(RUN_STARTED STATE_SNAPSHOT TOOL_CALL_RESULT TEXT_MESSAGE_START
                TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED)

    assert %{"toolCallId" => "active", "content" => "scan complete"} = Enum.at(resumed, 2)
  end

  test "settled cancellation and uncertainty close with distinct terminals" do
    state = encoder()
    assert {_, []} = AGUI.push(state, cancelled(:cancelled, :unconfirmed))

    for status <- [:cancelled_before_start, :cancelled] do
      {state, events} = AGUI.push(state, cancelled(status))
      assert AGUI.finished?(state)
      assert List.last(events) == finished("wire", %{"type" => "cancelled"})
    end

    {state, events} = AGUI.push(state, cancelled(:uncertain))
    assert AGUI.finished?(state)
    assert %{"type" => "RUN_ERROR", "code" => "cancellation_uncertain"} = List.last(events)
  end

  test "Server projects a durable timer as a passive Chat and AG-UI pause" do
    start_supervised!({Store.ETS, name: __MODULE__})
    at = System.system_time(:millisecond) + 60_000
    call = %ToolCall{tool_name: "wait", tool_call_id: "timer-call", args: %{}}

    tool =
      Tool.new(
        name: "wait",
        takes_ctx: false,
        requires_deferral: true,
        call: fn _ ->
          {:defer, %{"opaque" => "private timer metadata"}, kind: :timer, wake_at: at}
        end
      )

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}]}, tools: [tool])

    server =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: "chat",
         namespace: "tenant",
         store: {Store.ETS, __MODULE__},
         continuation: continuation()}
      )

    {chat, cursor} = source(server)
    assert {:ok, %{status: :paused, run_id: run}} = Server.chat(server, "Wait")
    assert {:ok, batch} = Server.events_since(server, cursor)

    assert {:ok, [%{kind: :timer, wake_at: ^at, deferral_id: id, call_ref: ref} = item]} =
             Server.pending(server)

    projected = Chat.put_controls(chat, [], [item], nil)

    assert projected.deferrals == [
             %{id: id, call_ref: ref, tool: "wait", kind: :timer, wake_at: at}
           ]

    assert %Event{payload: %{pending: [%{deferral_kind: :timer, wake_at: ^at}]}} =
             Enum.find(batch.items, &(&1.type == :approval_requested))

    {state, events} = encode(AGUI.new(chat, run), batch.items)
    assert AGUI.finished?(state)

    assert %{"value" => %{"items" => [%{"id" => ^id, "wakeAt" => ^at, "callRef" => ^ref}]}} =
             Enum.find(events, &(&1["name"] == "exagent.timer"))

    assert %{
             "outcome" => %{
               "interrupts" => [%{"id" => ^id, "reason" => "timer_wait", "toolCallId" => ^ref}]
             }
           } =
             List.last(events)

    refute Jason.encode!(events) =~ "private timer metadata"
  end

  test "a run-level decision reports the action while awaiting a terminal" do
    for action <- [:cancel, :expire] do
      decision = event(1, :approval_decided, %{action: action, approval_id: nil, call_ref: nil})
      {state, events} = AGUI.push(encoder(), decision)

      refute AGUI.finished?(state)

      assert List.last(events) == %{
               "type" => "CUSTOM",
               "name" => "exagent.approval",
               "value" => %{"status" => "decided", "action" => Atom.to_string(action)}
             }
    end
  end

  test "a pause without confirmed pending items is an error" do
    pause = event(2, :run_paused, %{status: :paused, persistence: %{status: :confirmed}})
    {state, events} = encode(encoder(), [event(1, :run_started), pause])

    assert AGUI.finished?(state)
    assert %{"type" => "RUN_ERROR", "code" => "pause_unavailable"} = List.last(events)
  end

  property "ordered root deltas survive repeated batches and every open message closes" do
    chunks =
      list_of(string(:alphanumeric, min_length: 1, max_length: 12), min_length: 1, max_length: 5)

    check all(
            steps <- list_of(chunks, min_length: 1, max_length: 5),
            ending <- member_of([:success, :failure, :cancel, :pause])
          ) do
      step_events =
        steps
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {chunks, step} ->
          [{:run_step_started, %{step: step}} | Enum.map(chunks, &{:text_delta, visible(&1)})]
        end)

      accepted = steps |> List.last() |> Enum.join()

      events = [
        event(1, :run_started)
        | Enum.with_index(step_events, 2)
          |> Enum.map(fn {{type, payload}, seq} -> event(seq, type, payload) end)
      ]

      foreign = event(10_000, :text_delta, visible("foreign"))

      ignored = [
        %{foreign | namespace: "elsewhere"},
        %{foreign | emitter_id: "stale"},
        %{foreign | agent_id: "another-chat"},
        %{foreign | run_id: "unrelated", root_run_id: "unrelated"},
        %{foreign | parent_run_id: "parent"}
      ]

      ending_events = terminal(ending, length(events) + 1, accepted)

      delivery =
        ignored ++ events ++ events ++ ending_events ++ [List.last(ending_events), foreign]

      {state, encoded} = encode(encoder(), delivery)
      assert AGUI.finished?(state)
      assert hd(encoded) == start("wire")
      assert Enum.count(encoded, &(&1["type"] == "RUN_STARTED")) == 1
      assert Enum.count(encoded, &(&1["type"] in ["RUN_FINISHED", "RUN_ERROR"])) == 1

      assert Enum.filter(encoded, &(&1["type"] == "STATE_DELTA")) ==
               Enum.map(1..length(steps), &patch/1)

      assert complete_messages(encoded) == Enum.map(steps, &Enum.join/1)

      case ending do
        :success -> assert List.last(encoded)["result"] == accepted
        :failure -> assert List.last(encoded)["type"] == "RUN_ERROR"
        :cancel -> assert List.last(encoded)["outcome"] == %{"type" => "cancelled"}
        :pause -> assert List.last(encoded)["outcome"]["type"] == "interrupt"
      end
    end
  end

  property "withheld data and raw error reasons never cross the wire" do
    check all(
            suffix <- string(:alphanumeric, min_length: 1, max_length: 24),
            blocked <- member_of([%{output_guarded?: true}, %{}]),
            ending <- member_of([:failed, :unconfirmed])
          ) do
      secret = "WITHHELD-#{suffix}"
      withheld = %{returned("allowed", secret) | content_withheld: true}

      terminal =
        case ending do
          :failed ->
            event(11, :run_failed, %{reason: secret, partial: %{output: secret}})

          :unconfirmed ->
            event(11, :run_finished, %{success(secret) | persistence: %{status: :unconfirmed}})
        end

      {state, events} =
        encode(encoder(), [
          event(1, :run_started, %{prompt: secret}),
          event(2, :text_delta, Map.put(blocked, :text, secret)),
          event(3, :commentary_delta, visible(secret)),
          event(4, :thinking_delta, %{text: secret}),
          event(5, :tool_call_delta, %{tool: "stock", fragment: secret}),
          event(6, :tool_call_finished, returned("rejected", secret)),
          event(7, :tool_call_started, %{tool: "stock", call_ref: "allowed", args: %{}}),
          event(8, :tool_call_finished, withheld),
          event(9, :model_response, %{response: secret}),
          event(10, :text_delta, %{text: "Reviewed", output_guarded?: true, stream_checked?: true}),
          terminal
        ])

      assert AGUI.finished?(state)
      refute Jason.encode!(events) =~ secret
      assert complete_messages(events) == ["Reviewed"]

      assert [
               %{"content" => "", "metadata" => %{"exagent" => %{"contentWithheld" => true}}}
             ] = Enum.filter(events, &(&1["type"] == "TOOL_CALL_RESULT"))
    end
  end

  property "reviewed summaries and child activity close in order before the root terminal" do
    check all(
            summaries <-
              list_of(string(:alphanumeric, min_length: 1), min_length: 1, max_length: 3),
            child_status <- member_of([:succeeded, :failed, :cancelled, :open]),
            ending <- member_of([:success, :failure, :cancel, :pause])
          ) do
      redact = fn :reasoning_summary, text -> {:ok, "Reviewed: " <> text} end

      events = [
        event(1, :run_started),
        event(2, :run_step_started, %{step: 1}),
        event(3, :thinking_delta, %{text: "HIDDEN ROOT"}),
        child_event(4, :run_started, %{prompt: "HIDDEN PROMPT"}),
        child_event(5, :text_delta, visible("HIDDEN CHILD")),
        child_event(6, :model_response, summary_payload(["HIDDEN CHILD SUMMARY"])),
        event(7, :text_delta, visible("Root answer")),
        event(8, :model_response, summary_payload(summaries))
      ]

      stopped =
        child_event(9, :child_run_stopped, %{status: child_status, reason: "HIDDEN ERROR"})

      events = if child_status == :open, do: events, else: events ++ [stopped]
      endings = terminal(ending, 10, "Root answer")
      delivery = events ++ events ++ endings ++ [stopped]

      {state, wire} = encode(encoder(reasoning: redact), delivery)
      assert AGUI.finished?(state)
      assert complete_messages(wire) == ["Root answer"]
      assert List.last(wire)["type"] in ["RUN_FINISHED", "RUN_ERROR"]
      refute Jason.encode!(wire) =~ "HIDDEN"

      id = "wire:reasoning:8"

      assert reasoning(wire) == [
               %{"type" => "REASONING_START", "messageId" => id},
               %{"type" => "REASONING_MESSAGE_START", "messageId" => id, "role" => "reasoning"},
               %{
                 "type" => "REASONING_MESSAGE_CONTENT",
                 "messageId" => id,
                 "delta" => "Reviewed: " <> Enum.join(summaries, "\n\n")
               },
               %{"type" => "REASONING_MESSAGE_END", "messageId" => id},
               %{"type" => "REASONING_END", "messageId" => id}
             ]

      final = if child_status == :open, do: "unknown", else: Atom.to_string(child_status)
      activity_id = "exagent:child:Y2hpbGQ"
      running = %{"runId" => "child", "parentRunId" => "server", "status" => "running"}

      assert activities(wire) == [
               %{
                 "type" => "ACTIVITY_SNAPSHOT",
                 "activityType" => "exagent.child_run",
                 "messageId" => activity_id,
                 "content" => running,
                 "replace" => true
               },
               %{
                 "type" => "ACTIVITY_DELTA",
                 "activityType" => "exagent.child_run",
                 "messageId" => activity_id,
                 "patch" => [
                   %{"op" => "replace", "path" => "", "value" => %{running | "status" => final}}
                 ]
               }
             ]

      {_, default} = encode(encoder(), delivery)
      assert reasoning(default) == []

      refute Enum.any?(
               wire ++ default,
               &String.starts_with?(&1["type"], ["THINKING_", "SUBAGENT_"])
             )
    end
  end

  test "reasoning requires a redactor and drops ineligible, unreviewed and oversized content" do
    assert_raise ArgumentError, ~r/:reasoning/, fn -> encoder(reasoning: true) end

    event = event(2, :model_response, summary_payload(["summary"]))

    for redactor <- [
          fn _, _ -> :drop end,
          fn _, _ -> raise "private" end,
          fn _, _ -> throw(:private) end,
          fn _, _ -> {:ok, <<255>>} end,
          fn _, _ -> {:ok, String.duplicate("\n", 2048)} end
        ] do
      assert {_, []} = AGUI.push(encoder(reasoning: redactor), event)
    end

    owner = self()
    redact = fn _, _ -> send(owner, :redaction_invoked) end
    oversized = event(1, :model_response, summary_payload([String.duplicate("x", 65_537)]))
    assert {_, []} = AGUI.push(encoder(reasoning: redact), oversized)

    guarded = %{Chat.new("tenant", "chat") | emitter_id: "owner", guarded?: true}
    assert {_, []} = AGUI.push(AGUI.new(guarded, "server", reasoning: redact), event)
    refute_received :redaction_invoked
  end

  test "a streamed child failure publishes status and lets the parent continue" do
    error = %RequestError{provider: :test, reason: {:private, "HIDDEN CHILD FAILURE"}}
    model = %Test{script: [Test.stream([text_delta: "HIDDEN CHILD DRAFT"], {:error, error})]}
    {server, chat, cursor} = delegating_server(model, :failed)

    assert {:ok, %{run_id: root}} =
             Server.chat(server, "go", child_events: :all, stream_text: true)

    assert {:ok, batch} = Server.events_since(server, cursor)

    assert [%Event{run_id: child, parent_run_id: ^root, payload: %{status: :failed}} = stopped] =
             Enum.filter(batch.items, &(&1.type == :child_run_stopped))

    assert stopped.payload == %{status: :failed}
    assert Event.strip_content(stopped).payload == %{status: :failed}

    view = Chat.reduce(chat, batch)
    assert view.status == :idle

    assert view.activities == [
             %{kind: :child_run, id: child, parent_run_id: root, status: :failed}
           ]

    {state, wire} = encode(AGUI.new(chat, root), batch.items)
    assert AGUI.finished?(state)
    assert complete_messages(wire) == ["Parent answer"]

    assert [
             %{"content" => %{"status" => "running"}},
             %{"patch" => [%{"value" => %{"status" => "failed"}}]}
           ] =
             activities(wire)

    refute Jason.encode!(wire) =~ "HIDDEN CHILD"
  end

  test "cancelling a root with a streaming child closes the activity with unknown outcome" do
    owner = self()

    wait = fn ->
      send(owner, {:child_streaming, self()})

      receive do
        :release -> :ok
      after
        2_000 -> raise "child was not cancelled"
      end
    end

    response =
      Message.new_response([%ExAgent.Message.Part.Text{content: "late"}], finish_reason: :stop)

    child = Test.stream([text_delta: "private", await: wait], {:finish, response})
    {server, chat, cursor} = delegating_server(%Test{script: [child]}, :succeeded)

    assert {:ok, %{run_id: root}} =
             Server.send_message(server, "go", child_events: :all, stream_text: true)

    assert_receive {:child_streaming, worker}, 2_000
    ref = Process.monitor(worker)
    assert :ok = Server.abort_run(server, root)
    assert_receive {:DOWN, ^ref, :process, ^worker, _}, 2_000

    assert {:ok, batch} = Server.events_since(server, cursor)
    assert [%{kind: :child_run, status: :unknown}] = Chat.reduce(chat, batch).activities
    {state, wire} = encode(AGUI.new(chat, root), batch.items)
    assert AGUI.finished?(state)

    assert [
             %{"content" => %{"status" => "running"}},
             %{"patch" => [%{"value" => %{"status" => "unknown"}}]}
           ] =
             activities(wire)

    assert List.last(wire)["outcome"] == %{"type" => "cancelled"}
  end

  test "Frame3 delegates publish activity snapshots and deltas in the root attempt" do
    child = ExAgent.new(model: %Test{label: "Reviewed summary"})
    {server, chat, cursor} = durable_delegating_server(child)

    assert {:ok, %{run_id: root_id}} = Server.chat(server, "go", child_events: :all)
    assert {:ok, batch} = Server.events_since(server, cursor)

    assert [
             %Event{type: :run_started, run_id: child_id, root_run_id: ^root_id},
             %Event{type: :child_run_stopped, run_id: child_id, root_run_id: ^root_id} = stopped
           ] = Enum.filter(batch.items, &(&1.parent_run_id == root_id))

    assert stopped.payload == %{status: :succeeded}

    assert [%{id: ^child_id, kind: :child_run, status: :succeeded, parent_run_id: ^root_id}] =
             Chat.reduce(chat, batch).activities

    {encoder, wire} = encode(AGUI.new(chat, root_id), batch.items)
    assert AGUI.finished?(encoder)
    assert complete_messages(wire) == ["Done"]

    assert [
             %{"messageId" => id, "content" => %{"status" => "running"}},
             %{"messageId" => id, "patch" => [%{"value" => %{"status" => "succeeded"}}]}
           ] = activities(wire)

    assert {:ok, history} = Server.history_page(server, projection: :chat)

    assert {restored, {:reset, _rows}} =
             Chat.apply_page(Chat.new(chat.namespace, chat.agent_id), history)

    assert restored.cursor == history.event_cursor
    assert restored.active_run_id == nil
  end

  test "resuming a paused Frame3 delegate updates its activity across AG-UI attempts" do
    parent = self()

    effect =
      Tool.new(
        name: "child_effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(parent, :child_effect)
          "Effect done"
        end
      )

    call = %ToolCall{tool_name: "child_effect", tool_call_id: "effect_1", args: %{}}

    child =
      ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Child done"]}, tools: [effect])

    {server, chat, cursor} =
      durable_delegating_server(child, permissions: Permissions.new!(default: :ask))

    opts = [child_events: :all]
    assert {:ok, %{status: :paused, run_id: root_id}} = Server.chat(server, "go", opts)
    refute_received :child_effect

    assert {:ok, first} = Server.events_since(server, cursor)
    {state, paused} = encode(AGUI.new(chat, root_id), first.items)
    assert AGUI.finished?(state)
    assert [%{"type" => "RUN_STARTED", "runId" => first_id} | _] = paused

    assert [
             %{
               "type" => "ACTIVITY_SNAPSHOT",
               "messageId" => activity_id,
               "content" => %{
                 "runId" => child_id,
                 "parentRunId" => ^root_id,
                 "status" => "running"
               },
               "replace" => true
             },
             %{
               "type" => "ACTIVITY_DELTA",
               "messageId" => activity_id,
               "patch" => [%{"value" => %{"runId" => child_id, "status" => "paused"}}]
             }
           ] = activities(paused)

    assert {:ok, [request]} = Server.pending(server)

    assert {:ok, %{continuation: reference}} =
             Server.decide(server, request, :approve,
               actor: :test_actor,
               authorize: fn :test_actor, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, %{status: :succeeded, run_id: ^root_id}} =
             Server.resume(server, reference, opts)

    assert_received :child_effect
    refute_received :child_effect

    assert {:ok, second} = Server.events_since(server, first.cursor)
    {state, resumed} = encode(AGUI.new(chat, root_id), second.items)
    assert AGUI.finished?(state)
    assert [%{"type" => "RUN_STARTED", "runId" => second_id} | _] = resumed
    assert first_id != second_id

    assert [
             %{
               "type" => "ACTIVITY_SNAPSHOT",
               "messageId" => ^activity_id,
               "content" => %{
                 "runId" => ^child_id,
                 "parentRunId" => ^root_id,
                 "status" => "running"
               },
               "replace" => true
             },
             %{
               "type" => "ACTIVITY_DELTA",
               "messageId" => ^activity_id,
               "patch" => [%{"value" => %{"runId" => ^child_id, "status" => "succeeded"}}]
             }
           ] = activities(resumed)
  end

  test "a submitted background job and its completion notice use the same activity ID" do
    owner = self()
    jobs = start_supervised!(Jobs)

    background =
      Tool.new(name: "lookup", takes_ctx: false, call: fn _ -> "PRIVATE JOB RESULT" end)
      |> Jobs.background(jobs: jobs, notify: fn job, _ctx -> send(owner, {:job_done, job}) end)

    call = %ToolCall{tool_name: "lookup", tool_call_id: "lookup_1", args: %{}}

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}, "Started", "Reported"]},
        tools: [background]
      )

    {server, chat, cursor} = start_chat(agent, pubsub: :local)

    :ok =
      PubSub.subscribe(
        {ExAgent.PubSub.Local, []},
        Event.agent_topic(chat.agent_id, chat.namespace)
      )

    assert {:ok, %{run_id: started}} = Server.chat(server, "go")
    assert_receive {:job_done, %Jobs.Job{id: job_id, status: :succeeded} = job}, 2_000
    assert {:ok, submitted} = Server.events_since(server, cursor)
    {_, first} = encode(AGUI.new(chat, started), submitted.items)

    assert [%{kind: :job, id: ^job_id, tool: "lookup", status: :running}] =
             Chat.reduce(chat, submitted).activities

    assert [
             %{
               "messageId" => id,
               "content" => %{"jobId" => ^job_id, "status" => "running", "toolName" => "lookup"}
             }
           ] =
             activities(first)

    assert :ok = Jobs.notify_server(server, job)

    assert_receive {:exagent_event,
                    %Event{type: :run_finished, request_id: ^job_id, run_id: reported}},
                   2_000

    assert {:ok, delivery} = Server.events_since(server, submitted.cursor)
    {state, second} = encode(AGUI.new(chat, reported), delivery.items)
    assert AGUI.finished?(state)

    assert [
             %{
               "type" => "ACTIVITY_SNAPSHOT",
               "messageId" => ^id,
               "content" => %{"jobId" => ^job_id, "status" => "succeeded", "toolName" => "lookup"}
             }
           ] =
             activities(second)

    view = chat |> Chat.reduce(submitted) |> Chat.reduce(delivery)
    assert [%{kind: :job, id: ^job_id, status: :succeeded}] = view.activities
    refute Jason.encode!(first ++ second) =~ "PRIVATE JOB RESULT"
  end

  test "Server C7 retains the call identity across approval and resumed execution" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = {Store.ETS, __MODULE__}

    call = %ToolCall{
      tool_name: "stock",
      tool_call_id: "private-provider-id",
      args: %{"sku" => "A"}
    }

    tool =
      Tool.new(
        name: "stock",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, %{"sku" => "A"} -> {:ok, %{"count" => 7}} end
      )

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Checked."]}, tools: [tool])

    server =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: "chat",
         namespace: "tenant",
         store: store,
         continuation: continuation()}
      )

    {chat, cursor} = source(server)
    opts = [permissions: Permissions.new!(default: :ask), stream_text: true]
    assert {:ok, %{status: :paused, run_id: server_run_id}} = Server.chat(server, "Check", opts)
    assert {:ok, first} = Server.events_since(server, cursor)
    assert {:ok, [request]} = Server.pending(server)
    {state, paused} = encode(AGUI.new(chat, server_run_id), first.items)
    assert AGUI.finished?(state)

    assert List.last(paused)["outcome"]["interrupts"] == [
             %{"id" => request.approval_id, "reason" => "approval_required"}
           ]

    assert {:ok, %{continuation: reference}} =
             Server.decide(server, request, :approve,
               actor: :test_actor,
               authorize: fn :test_actor, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, %{output: "Checked.", run_id: ^server_run_id}} =
             Server.resume(server, reference, opts)

    assert {:ok, second} = Server.events_since(server, first.cursor)
    {state, resumed} = encode(AGUI.new(chat, server_run_id), second.items)
    assert AGUI.finished?(state)

    assert [%{"type" => "RUN_STARTED", "threadId" => "chat", "runId" => first_id} | _] = paused
    assert [%{"type" => "RUN_STARTED", "threadId" => "chat", "runId" => second_id} | _] = resumed
    assert first_id != second_id
    assert List.last(paused)["runId"] == first_id
    assert List.last(resumed)["runId"] == second_id

    assert [
             %{"value" => %{"status" => "decided", "action" => "approve", "callRef" => ref}},
             %{"type" => "TOOL_CALL_START", "toolCallId" => ref},
             %{"type" => "TOOL_CALL_ARGS", "toolCallId" => ref, "delta" => ~s({"sku":"A"})},
             %{"type" => "TOOL_CALL_END", "toolCallId" => ref},
             %{"type" => "TOOL_CALL_RESULT", "toolCallId" => ref, "content" => ~s({"count":7})}
           ] =
             Enum.filter(
               resumed,
               &(&1["type"] == "CUSTOM" or String.starts_with?(&1["type"], "TOOL_"))
             )

    assert ref == request.call_ref
    assert List.last(resumed)["result"] == "Checked."
    refute Jason.encode!(paused ++ resumed) =~ "private-provider-id"
  end

  test "Server output guard blocks the terminal and its unchecked stream" do
    agent =
      ExAgent.new(
        model: %Test{script: ["private candidate"]},
        capabilities: [Guardrail.output("publish", fn _ -> {:tripwire, "private reason"} end)]
      )

    server = start_supervised!({Server, agent: agent, agent_id: "chat", namespace: "tenant"})
    {chat, cursor} = source(server)

    assert {:error, %ExAgent.RunError{}} =
             Server.chat(server, "private prompt", stream_text: true)

    assert {:ok, batch} = Server.events_since(server, cursor)
    assert [%Event{run_id: id}] = Enum.filter(batch.items, &(&1.type == :run_failed))
    assert Enum.any?(batch.items, &(&1.type == :text_delta and &1.payload.output_guarded?))

    {state, events} = encode(AGUI.new(chat, id), batch.items)
    assert AGUI.finished?(state)
    assert %{"type" => "RUN_ERROR", "code" => "run_failed"} = List.last(events)
    refute Jason.encode!(events) =~ "private"
  end

  test "Server with only a stream guard emits checked text and suppresses reasoning summaries" do
    summary = %{
      "kind" => "responses_reasoning",
      "id" => "reasoning-id",
      "encrypted_content" => nil,
      "summary" => [%{"type" => "summary_text", "text" => "Private reasoning."}]
    }

    response =
      Message.new_response([%Message.Part.Text{content: "Checked."}],
        finish_reason: :stop,
        continuation: %{
          "version" => 5,
          "profile" => "openai_responses_v1",
          "provider" => "openai",
          "model" => "synthetic",
          "endpoint" => nil,
          "reasoning_mode" => "enabled",
          "reasoning_effort" => nil,
          "routing" => nil,
          "arguments_codec" => nil,
          "message_metadata" => %{},
          "reasoning_details" => [],
          "reasoning" => [summary]
        }
      )

    agent =
      ExAgent.new(
        model: %Test{script: [response]},
        capabilities: [Guardrail.stream("publish", fn _ -> :ok end)]
      )

    {server, chat, cursor} = start_chat(agent)

    assert {:ok, %{output: "Checked.", run_id: id}} =
             Server.chat(server, "review", stream_text: true)

    assert {:ok, batch} = Server.events_since(server, cursor)

    assert Enum.any?(batch.items, fn
             %Event{type: :model_response, payload: %{response: response}} ->
               get_in(response, ~w(continuation reasoning)) == [summary]

             _ ->
               false
           end)

    test = self()

    redact = fn :reasoning_summary, text ->
      send(test, :redaction_invoked)
      {:ok, text}
    end

    {state, events} = encode(AGUI.new(chat, id, reasoning: redact), batch.items)
    assert AGUI.finished?(state)
    assert complete_messages(events) == ["Checked."]
    assert reasoning(events) == []
    refute_received :redaction_invoked
  end

  defp source(server) do
    {:ok, page} = Server.history_page(server, projection: :chat, include_draft: true)
    {chat, _update} = Chat.apply_page(Chat.new("tenant", "chat"), page)
    {chat, page.event_cursor}
  end

  defp continuation do
    %{
      durability: :ephemeral,
      lease_ms: 60_000,
      expires_at: nil,
      deadline_at: nil,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "agui", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp complete_messages(events) do
    {nil, messages} =
      Enum.reduce(events, {nil, []}, fn
        %{"type" => "TEXT_MESSAGE_START", "messageId" => id}, {nil, messages} ->
          {{id, ""}, messages}

        %{"type" => "TEXT_MESSAGE_CONTENT", "messageId" => id, "delta" => text},
        {{id, draft}, messages} ->
          {{id, draft <> text}, messages}

        %{"type" => "TEXT_MESSAGE_END", "messageId" => id}, {{id, text}, messages} ->
          {nil, [text | messages]}

        %{"type" => type}, {nil, messages} when type in ["RUN_FINISHED", "RUN_ERROR"] ->
          {nil, messages}

        %{"type" => type}, acc
        when type not in ~w(TEXT_MESSAGE_START TEXT_MESSAGE_CONTENT TEXT_MESSAGE_END RUN_FINISHED RUN_ERROR) ->
          acc
      end)

    Enum.reverse(messages)
  end

  defp encode(state, events) do
    {frames, state} =
      Enum.map_reduce(events, state, fn event, acc ->
        {acc, frames} = AGUI.push(acc, event)
        {frames, acc}
      end)

    {state, Enum.concat(frames)}
  end

  defp reasoning(events), do: Enum.filter(events, &String.starts_with?(&1["type"], "REASONING_"))
  defp activities(events), do: Enum.filter(events, &String.starts_with?(&1["type"], "ACTIVITY_"))

  defp child_event(seq, type, payload),
    do: %{event(seq, type, payload) | run_id: "child", parent_run_id: "server"}

  defp summary_payload(summaries) do
    %{
      response: %{
        "parts" => [%{"type" => "thinking", "content" => "HIDDEN THINKING"}],
        "continuation" => %{
          "reasoning" => [
            %{"kind" => "anthropic_thinking", "text" => "HIDDEN RAW REASONING"},
            %{
              "kind" => "responses_reasoning",
              "encrypted_content" => "HIDDEN CIPHERTEXT",
              "summary" => Enum.map(summaries, &%{"type" => "summary_text", "text" => &1})
            }
          ]
        }
      }
    }
  end

  defp durable_delegating_server(child, opts \\ []) do
    start_supervised!({Store.ETS, name: __MODULE__})
    root_config = continuation()
    keys = [:definition, :policy, :model_ref, :model_codec]

    child_config = %{
      Map.take(root_config, keys)
      | definition: %{"id" => "child", "version" => "1"}
    }

    delegate = Coordination.delegation_tool(child, [continuation: child_config] ++ opts)

    call = %ToolCall{
      tool_name: "delegate",
      tool_call_id: "delegate_1",
      args: %{"prompt" => "child"}
    }

    root = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "Done"]}, tools: [delegate])

    catalog =
      Catalog.new([
        {root_config.definition, root, Map.take(root_config, keys)},
        {child_config.definition, child, child_config}
      ])

    start_chat(root,
      store: {Store.ETS, __MODULE__},
      continuation: root_config,
      catalog: catalog
    )
  end

  defp delegating_server(model, expected) do
    child = ExAgent.new(model: model)

    delegate =
      Tool.new(
        name: "delegate",
        takes_ctx: true,
        call: fn ctx, _ ->
          result = ExAgent.run_child(ctx, child, "Private child input")
          if expected == :failed, do: assert({:error, %ExAgent.RunError{}} = result)
          "Child settled"
        end
      )

    call = %ToolCall{tool_name: "delegate", tool_call_id: "delegate_1", args: %{}}

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}, "Parent answer"]},
        tools: [delegate]
      )

    start_chat(agent)
  end

  defp start_chat(agent, opts \\ []) do
    server = start_supervised!({Server, [agent: agent, namespace: "tenant"] ++ opts})
    assert {:ok, %{agent_id: agent_id}} = Server.health(server)
    assert {:ok, page} = Server.history_page(server, projection: :chat, include_draft: true)
    {view, _} = Chat.apply_page(Chat.new("tenant", agent_id), page)
    {server, view, view.cursor}
  end

  defp encoder(opts \\ []) do
    chat = %{Chat.new("tenant", "chat") | emitter_id: "owner", guarded?: false}
    AGUI.new(chat, "server", Keyword.merge([thread_id: "thread", run_id: "wire"], opts))
  end

  defp event(seq, type, payload \\ %{}) do
    Event.new(
      seq: seq,
      type: type,
      run_id: "server",
      root_run_id: "server",
      namespace: "tenant",
      agent_id: "chat",
      emitter_id: "owner",
      payload: payload
    )
  end

  defp start(id),
    do: %{
      "type" => "RUN_STARTED",
      "threadId" => "thread",
      "runId" => id,
      "protocolVersion" => "1.0"
    }

  defp finished(id, outcome),
    do: %{"type" => "RUN_FINISHED", "threadId" => "thread", "runId" => id, "outcome" => outcome}

  defp patch(step),
    do: %{
      "type" => "STATE_DELTA",
      "delta" => [%{"op" => "replace", "path" => "/step", "value" => step}]
    }

  defp visible(text), do: %{text: text, output_guarded?: false}

  defp success(text),
    do: %{status: :succeeded, output_text: text, persistence: %{status: :confirmed}}

  defp returned(ref, content),
    do: %{call_ref: ref, status: :succeeded, content: content, content_withheld: false}

  defp cancelled(status, confirmation \\ :confirmed, seq \\ 1) do
    event(seq, :server_request_cancelled, %{
      status: status,
      persistence: %{mode: :atomic, status: confirmation, revision: 4}
    })
  end

  defp terminal(:success, seq, text), do: [event(seq, :run_finished, success(text))]
  defp terminal(:failure, seq, _), do: [event(seq, :run_failed)]
  defp terminal(:cancel, seq, _), do: [cancelled(:cancelled, :confirmed, seq)]

  defp terminal(:pause, seq, _) do
    [
      event(seq, :approval_requested, %{pending: [%{kind: :approval, id: "review"}]}),
      event(seq + 1, :run_paused, %{status: :paused, persistence: %{status: :confirmed}})
    ]
  end
end
