defmodule ExAgent.Chat.AISDKTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Chat, Event, Server, Store, Tool}
  alias ExAgent.Chat.AISDK
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test
  alias ExAgent.Test.MCPInputFixture

  test "v7 message framing keeps narration transient and replaces the provisional answer" do
    assert Map.new(AISDK.headers()) == %{
             "content-type" => "text/event-stream",
             "cache-control" => "no-cache",
             "connection" => "keep-alive",
             "x-vercel-ai-ui-message-stream" => "v1",
             "x-accel-buffering" => "no"
           }

    events =
      [
        event(1, :run_started),
        event(2, :commentary_delta, %{text: "Progress", output_guarded?: false}),
        event(3, :text_delta, %{text: "Draft", output_guarded?: false}),
        event(3, :text_delta, %{text: "Duplicate", output_guarded?: false}),
        event(4, :thinking_delta, %{text: "Private reasoning"}),
        %{
          event(5, :text_delta, %{text: "Child", output_guarded?: false})
          | parent_run_id: "ancestor",
            root_run_id: "ancestor"
        },
        event(6, :run_finished, terminal("Accepted"))
      ]

    {state, chunks} = encode(encoder(), events, "plain")
    assert {_, ^chunks} = encode(encoder(), events)

    assert [
             %{"type" => "start", "messageId" => "turn"},
             %{"type" => "start-step"},
             %{
               "type" => "data-exagent-commentary",
               "id" => "owner:2",
               "data" => %{"delta" => "Progress"},
               "transient" => true
             },
             %{"type" => "text-start", "id" => id},
             %{"type" => "text-delta", "id" => id, "delta" => "Draft"},
             %{"type" => "reset-step"},
             %{"type" => "text-start", "id" => id},
             %{"type" => "text-delta", "id" => id, "delta" => "Accepted"},
             %{"type" => "text-end", "id" => id},
             %{"type" => "finish-step"},
             %{"type" => "finish"},
             :done
           ] = chunks

    assert AISDK.finished?(state)
    assert {^state, []} = AISDK.push(state, event(7, :run_finished, terminal("Duplicate")))
  end

  test "guarded output exposes only a confirmed projection" do
    {_, chunks} =
      encode(
        encoder(true),
        [
          event(1, :run_started),
          event(2, :text_delta, %{text: "Private candidate", output_guarded?: true}),
          event(3, :commentary_delta, %{text: "Private narration", output_guarded?: true}),
          event(4, :run_finished, %{
            status: :succeeded,
            output_kind: :structured,
            output: %{"value" => 7},
            persistence: %{status: :confirmed}
          })
        ],
        "guarded"
      )

    assert Enum.map(chunks, &type/1) == [
             "start",
             "start-step",
             "text-start",
             "text-delta",
             "text-end",
             "finish-step",
             "finish",
             :done
           ]

    assert %{"delta" => ~s({"value":7})} = Enum.at(chunks, 3)

    {state, chunks} =
      encode(encoder(true), [
        event(1, :run_finished, %{
          terminal("Unconfirmed secret")
          | persistence: %{status: :unconfirmed}
        })
      ])

    assert AISDK.finished?(state)

    assert Enum.map(chunks, &type/1) == [
             "start",
             "start-step",
             "finish-step",
             "finish",
             "error",
             :done
           ]

    refute inspect(chunks) =~ "Unconfirmed secret"
  end

  test "each cancellation has its own acknowledgement semantics" do
    for {status, persistence, expected, finished?} <- [
          {:cancelled_before_start, :confirmed,
           [
             "start",
             "start-step",
             "data-exagent-status",
             "finish-step",
             "finish",
             "abort",
             :done
           ], true},
          {:uncertain, :confirmed,
           ["start", "start-step", "data-exagent-status", "finish-step", "finish", :done], true},
          {:cancelled, :unconfirmed, ["start", "start-step", "data-exagent-status"], false}
        ] do
      event =
        event(1, :server_request_cancelled, %{
          status: status,
          persistence: %{mode: :atomic, status: persistence, revision: 2}
        })

      name = if status == :cancelled_before_start, do: "cancelled"
      {state, chunks} = encode(encoder(), [event], name)
      assert AISDK.finished?(state) == finished?
      assert Enum.map(chunks, &type/1) == expected
    end
  end

  test "reasoning and tool parts survive provisional text and carry public metadata" do
    final =
      Map.merge(terminal("Accepted ✓"), %{
        request_count: 2,
        tool_calls: 4,
        usage_status: :unknown,
        usage: %{"input_tokens" => 0},
        cost_status: :unknown,
        cost_cents: 0
      })

    events = [
      event(1, :run_started),
      event(2, :run_step_started, %{step: 1}),
      event(3, :text_delta, %{text: "First draft", output_guarded?: false}),
      event(4, :thinking_delta, %{text: "Private reasoning"}),
      event(5, :model_response, reasoning()),
      event(6, :tool_call_delta, %{index: 0, fragment: "Private arguments"}),
      event(7, :tool_call_started, call("stock", %{args: %{"sku" => "A"}})),
      event(8, :tool_call_started, call("guarded", %{args: %{}})),
      event(
        9,
        :tool_call_finished,
        call("guarded", %{status: :succeeded, content: "Private return", content_withheld: true})
      ),
      event(
        10,
        :tool_call_finished,
        call("stock", %{status: :succeeded, content: %{"count" => 7}, content_withheld: false})
      ),
      event(
        11,
        :tool_call_finished,
        call("denied", %{status: :denied, content: "Private denial", content_withheld: false})
      ),
      event(
        12,
        :tool_call_finished,
        call("failed", %{status: :unknown, content: "Private error", content_withheld: false})
      ),
      event(13, :run_step_finished, %{step: 1, outcome: :continued}),
      event(14, :run_step_started, %{step: 2}),
      event(15, :text_delta, %{text: "Last draft", output_guarded?: false}),
      event(16, :run_step_finished, %{step: 2, outcome: :succeeded}),
      event(17, :run_finished, final)
    ]

    review = fn :reasoning_summary, "Provider summary" -> {:ok, "Reviewed reasoning"} end
    {state, chunks} = encode(encoder(false, reasoning: review), events, "tools")
    assert AISDK.finished?(state)

    assert [%{"id" => id}, %{"id" => id, "delta" => "Reviewed reasoning"}, %{"id" => id}] =
             Enum.filter(chunks, &(&1 != :done and String.starts_with?(&1["type"], "reasoning-")))

    assert [
             %{
               "type" => "tool-input-available",
               "input" => %{"sku" => "A"},
               "toolCallId" => "call-stock"
             },
             %{"type" => "tool-input-available", "toolCallId" => "call-guarded"},
             %{
               "type" => "tool-output-available",
               "output" => nil,
               "toolCallId" => "call-guarded",
               "toolMetadata" => %{"exagent" => %{"contentWithheld" => true}}
             },
             %{
               "type" => "tool-output-available",
               "output" => %{"count" => 7},
               "toolCallId" => "call-stock"
             },
             %{"type" => "tool-input-start", "toolCallId" => "call-denied"},
             %{
               "type" => "tool-input-delta",
               "toolCallId" => "call-denied",
               "inputTextDelta" => "null"
             },
             %{
               "type" => "tool-output-error",
               "toolCallId" => "call-denied",
               "toolMetadata" => %{"exagent" => %{"status" => "denied"}}
             },
             %{"type" => "tool-input-start", "toolCallId" => "call-failed"},
             %{
               "type" => "tool-input-delta",
               "toolCallId" => "call-failed",
               "inputTextDelta" => "null"
             },
             %{
               "type" => "tool-output-error",
               "toolCallId" => "call-failed",
               "toolMetadata" => %{"exagent" => %{"status" => "unknown"}}
             }
           ] = Enum.filter(chunks, &(&1 != :done and String.starts_with?(&1["type"], "tool-")))

    refute inspect(chunks) =~ "Private"

    assert %{"finishReason" => "stop", "messageMetadata" => %{"exagent" => meta}} =
             Enum.at(chunks, -2)

    assert meta == %{
             "run_id" => "turn",
             "status" => "succeeded",
             "request_count" => 2,
             "tool_calls" => 4,
             "usage_status" => "unknown",
             "cost_status" => "unknown"
           }
  end

  test "raw reasoning stays private and guarded, dropped and oversized summaries stay hidden" do
    events = [
      event(1, :model_response, reasoning()),
      event(2, :thinking_delta, %{text: "Private reasoning"}),
      event(3, :run_finished, terminal("Accepted"))
    ]

    for state <- [
          encoder(),
          encoder(true, reasoning: fn _, _ -> flunk("guarded summary reached the redactor") end),
          encoder(false, reasoning: fn _, _ -> :drop end),
          encoder(false, reasoning: fn _, _ -> {:ok, String.duplicate("x", 4097)} end)
        ] do
      {_, chunks} = encode(state, events)
      refute Enum.any?(chunks, &(&1 != :done and String.starts_with?(&1["type"], "reasoning-")))
    end
  end

  test "a failure closes the step, removes the draft and publishes the finish status before the error" do
    events = [
      event(1, :run_started),
      event(2, :text_delta, %{text: "Unaccepted answer", output_guarded?: false}),
      event(3, :run_failed, %{reason: "Private error"})
    ]

    {state, chunks} = encode(encoder(), events, "failed")
    assert AISDK.finished?(state)
    refute inspect(chunks) =~ "Private error"

    assert [
             %{"type" => "reset-step"},
             %{"type" => "finish-step"},
             %{"type" => "finish", "finishReason" => "error"},
             %{"type" => "error"},
             :done
           ] = Enum.take(chunks, -5)
  end

  test "a host-owned deferral interrupts and resumes with a result without a fabricated approval" do
    pending = %{
      kind: :deferred,
      id: "timer",
      tool: "wait",
      call_ref: "call-wait",
      deferral_kind: :timer,
      wake_at: 42
    }

    first = [
      event(1, :run_started),
      event(2, :tool_call_started, call("wait", %{args: %{}})),
      event(3, :tool_call_finished, call("wait", %{status: :deferred, content: nil})),
      event(4, :approval_requested, %{pending: [pending]}),
      event(5, :run_paused, %{status: :paused, persistence: %{status: :confirmed}})
    ]

    {state, paused} = encode(encoder(), first, "deferral_paused")

    assert AISDK.finished?(state)
    assert Enum.any?(paused, &match?(%{"type" => "finish", "finishReason" => "interrupted"}, &1))
    refute Enum.any?(paused, &match?(%{"type" => "tool-approval-request"}, &1))

    {state, resumed} =
      encode(
        encoder(false, resume_after: pause_cursor(first)),
        first ++
          [
            event(
              6,
              :deferred_result_supplied,
              call("wait", %{deferral_id: "timer", status: :succeeded})
            ),
            event(7, :run_started),
            event(
              8,
              :tool_call_finished,
              call("wait", %{status: :succeeded, content: "Ready", content_withheld: false})
            ),
            event(9, :run_finished, terminal("Accepted"))
          ],
        "deferral_resumed"
      )

    assert AISDK.finished?(state)

    assert Enum.any?(
             resumed,
             &match?(%{"type" => "tool-output-available", "output" => "Ready"}, &1)
           )
  end

  test "a replay cursor must belong to the owner and cannot skip an unconfirmed pause" do
    assert_raise ArgumentError, ~r/:resume_after/, fn ->
      encoder(false, resume_after: "another-owner:2")
    end

    pause = event(2, :run_paused, %{status: :paused, persistence: %{status: :unconfirmed}})

    {state, chunks} =
      encode(encoder(false, resume_after: Event.cursor(pause)), [
        event(1, :run_started),
        pause,
        event(3, :run_finished, terminal("Private, unconfirmed output"))
      ])

    assert AISDK.finished?(state)
    assert Enum.any?(chunks, &match?(%{"type" => "finish", "finishReason" => "error"}, &1))
    refute Enum.any?(chunks, &match?(%{"type" => "text-delta"}, &1))
  end

  for action <- [:approve, :edit, :deny] do
    test "C7 #{action} uses native approval frames with an independently replayable attempt" do
      assert_approval(unquote(action))
    end
  end

  test "C7 message replay keeps completed tool parts through successive pauses" do
    caller = self()

    lookup =
      Tool.new(
        name: "lookup",
        call: fn _, _ ->
          send(caller, :lookup_executed)
          %{"found" => 7}
        end
      )

    review =
      Tool.new(
        name: "review",
        requires_approval: true,
        call: fn _, _ -> %{"accepted" => true} end
      )

    publish =
      Tool.new(
        name: "publish",
        requires_approval: true,
        call: fn _, _ -> %{"published" => true} end
      )

    tools = [lookup, review, publish]

    script =
      Enum.map(tools, fn tool ->
        {:tool_calls,
         [%ToolCall{tool_name: tool.name, tool_call_id: tool.name, args: %{"value" => tool.name}}]}
      end) ++ ["done"]

    {owner, chat, cursor} = start_chat(ExAgent.new(model: %Test{script: script}, tools: tools))

    assert {:ok, %{status: :paused, run_id: run}} = Server.chat(owner, "Prompt")
    assert {:ok, first} = Server.events_since(owner, cursor)
    assert {:ok, [first_request]} = Server.pending(owner)
    {_, paused} = encode(AISDK.new(chat, run), first.items, "c7_history_paused")

    assert {:ok, %{continuation: reference}} =
             Server.decide(
               owner,
               first_request,
               {:approve, args: %{"value" => "edited"}},
               auth(review)
             )

    assert {:ok, %{status: :paused, run_id: ^run}} = Server.resume(owner, reference)
    assert {:ok, second} = Server.events_since(owner, first.cursor)
    assert {:ok, [second_request]} = Server.pending(owner)

    {_, paused_again} =
      encode(
        AISDK.new(chat, run, resume_after: pause_cursor(first.items)),
        first.items ++ second.items,
        "c7_history_paused_again"
      )

    assert {:ok, %{continuation: reference}} =
             Server.decide(owner, second_request, :approve, auth(publish))

    assert {:ok, %{status: :succeeded, run_id: ^run}} = Server.resume(owner, reference)
    assert {:ok, third} = Server.events_since(owner, second.cursor)

    {state, resumed} =
      encode(
        AISDK.new(chat, run, resume_after: pause_cursor(second.items)),
        first.items ++ second.items ++ third.items,
        "c7_history_resumed"
      )

    assert AISDK.finished?(state)
    assert_received :lookup_executed
    refute_received :lookup_executed

    assert [lookup_ref] = completed_tools(paused)
    assert completed_tools(paused_again) == [lookup_ref, first_request.call_ref]

    assert completed_tools(resumed) == [
             lookup_ref,
             first_request.call_ref,
             second_request.call_ref
           ]
  end

  defp assert_approval(action) do
    approve =
      Tool.new(
        name: "review",
        requires_approval: true,
        call: fn _, _ -> %{"accepted" => true} end
      )

    {owner, chat, cursor} = start_chat(MCPInputFixture.agent(approve))
    assert {:ok, %{status: :paused, run_id: run}} = Server.chat(owner, "Prompt")
    assert {:ok, first} = Server.events_since(owner, cursor)
    assert {:ok, [request]} = Server.pending(owner)
    %{approval_id: id, call_ref: ref} = request
    name = if action == :approve, do: "c7_paused"
    {state, paused} = encode(AISDK.new(chat, run), first.items, name)
    assert AISDK.finished?(state)

    assert %{"type" => "tool-approval-request", "toolCallId" => ^ref, "approvalId" => ^id} =
             Enum.find(paused, &match?(%{"type" => "tool-approval-request"}, &1))

    refute Enum.any?(paused, &match?(%{"type" => "tool-input-available"}, &1))

    {name, decision} =
      case action do
        :approve -> {"c7_approved", :approve}
        :edit -> {"c7_edited", {:approve, args: %{"value" => "edited"}}}
        :deny -> {"c7_denied", {:deny, message: "Denied by host"}}
      end

    assert {:ok, %{continuation: reference}} =
             Server.decide(owner, request, decision, auth(approve))

    assert {:ok, %{run_id: ^run, output: "done"}} = Server.resume(owner, reference)
    assert {:ok, second} = Server.events_since(owner, first.cursor)

    {state, resumed} =
      encode(
        AISDK.new(chat, run, resume_after: pause_cursor(first.items)),
        first.items ++ second.items,
        name
      )

    accepted = action != :deny
    assert AISDK.finished?(state)

    assert %{"type" => "tool-approval-response", "approvalId" => ^id, "approved" => ^accepted} =
             Enum.find(resumed, &match?(%{"type" => "tool-approval-response"}, &1))

    type = if accepted, do: "tool-output-available", else: "tool-output-denied"
    assert Enum.any?(resumed, &match?(%{"type" => ^type, "toolCallId" => ^ref}, &1))

    if action == :edit do
      assert Enum.any?(
               resumed,
               &match?(%{"type" => "tool-input-available", "input" => %{"value" => "edited"}}, &1)
             )
    end
  end

  defp start_chat(agent) do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "tenant")
    config = MCPInputFixture.options(store, :ephemeral, "chat")[:continuation]

    owner =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: "chat",
         namespace: "tenant",
         store: store,
         continuation: Map.drop(config, [:id, :store])}
      )

    assert {:ok, page} = Server.history_page(owner, projection: :chat)
    {chat, _} = Chat.apply_page(Chat.new("tenant", "chat"), page)
    {owner, chat, page.event_cursor}
  end

  defp auth(tool),
    do: [actor: :host, tool: tool, authorize: fn :host, _, _ -> {:ok, "reviewer"} end]

  defp completed_tools(chunks),
    do: for(%{"type" => "tool-output-available", "toolCallId" => ref} <- chunks, do: ref)

  defp pause_cursor(events),
    do: events |> Enum.find(&(&1.type == :run_paused)) |> Event.cursor()

  defp encoder(guarded? \\ false, opts \\ []) do
    chat = %{Chat.new("tenant", "chat") | emitter_id: "owner", guarded?: guarded?}
    AISDK.new(chat, "turn", opts)
  end

  defp call(tool, fields), do: Map.merge(%{call_ref: "call-" <> tool, tool: tool}, fields)

  defp reasoning do
    %{
      response: %{
        "continuation" => %{
          "reasoning" => [
            %{
              "kind" => "responses_reasoning",
              "encrypted_content" => "Private ciphertext",
              "summary" => [%{"type" => "summary_text", "text" => "Provider summary"}]
            }
          ]
        }
      }
    }
  end

  defp event(seq, type, payload \\ %{}) do
    Event.new(
      seq: seq,
      type: type,
      run_id: "turn",
      root_run_id: "turn",
      namespace: "tenant",
      agent_id: "chat",
      emitter_id: "owner",
      payload: payload
    )
  end

  defp terminal(text),
    do: %{status: :succeeded, output_text: text, persistence: %{status: :confirmed}}

  defp encode(state, events, name \\ nil) do
    {frames, state} =
      Enum.map_reduce(events, state, fn event, state ->
        {state, frame} = AISDK.push(state, event)
        {frame, state}
      end)

    body = IO.iodata_to_binary(frames)

    if dir = name && System.get_env("EXAGENT_AI_SDK_FIXTURES_DIR") do
      File.write!(Path.join(dir, name <> ".sse"), body)
    end

    chunks =
      body
      |> String.split("\n\n", trim: true)
      |> Enum.map(fn
        "data: [DONE]" -> :done
        "data: " <> json -> Jason.decode!(json)
      end)

    {state, chunks}
  end

  defp type(:done), do: :done
  defp type(part), do: part["type"]
end
