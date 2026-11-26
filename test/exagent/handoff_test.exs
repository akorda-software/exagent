defmodule ExAgent.HandoffTest do
  use ExUnit.Case, async: true

  alias ExAgent.{
    ContinuationBindingModel,
    Event,
    Guardrail,
    Handoff,
    Message,
    Permissions,
    PubSub,
    Retention,
    Server,
    Session
  }

  alias ExAgent.{Store, Tool, UsageLimits}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.{Part, Request, Usage}
  alias ExAgent.Models.{Fallback, ReqLLM}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Session.{Participant, TurnPolicy.RoundRobin}
  alias ExAgent.Test.{MCPHTTPServer, WAV}

  @transfer "transfer_to_specialist"
  @image %{
    "type" => "image",
    "media_type" => "image/png",
    "data" => ExAgent.Test.Image.png_base64()
  }

  defmodule TextModel do
    @behaviour ExAgent.Model
    defstruct [:owner]
    def model_name(_), do: "text-only"
    def system(_), do: "test"

    def request(model, messages, _, _) do
      send(model.owner, {:target_history, messages})
      {:ok, Message.new_response([%Part.Text{content: "text only"}], finish_reason: :stop), model}
    end
  end

  defmodule SelectModel do
    use ExAgent.Capability
    defstruct [:model]

    @impl true
    def before_model_request(cap, request, _ctx), do: {:ok, %{request | model: cap.model}}
  end

  defmodule ForbidHandoff do
    @behaviour ExAgent.Session.TurnPolicy
    defstruct [:state]

    @impl true
    def init(opts), do: %__MODULE__{state: RoundRobin.init(opts)}

    @impl true
    def next_participant(policy, ctx) do
      {:ok, id, state} = RoundRobin.next_participant(policy.state, ctx)
      {:ok, id, %{policy | state: state}}
    end

    @impl true
    def can_act?(policy, id, ctx), do: RoundRobin.can_act?(policy.state, id, ctx)

    @impl true
    def handoff(_, _, _), do: {:error, :route_disabled}
  end

  test "the specialist starts after the whole batch and receives a bounded portable view" do
    owner = self()

    lookup =
      Tool.new(
        name: "lookup",
        call: fn _, _ ->
          send(owner, {:lookup_dispatched, self()})

          receive do
            :confirmed -> %{"record" => "ready"}
          after
            5_000 -> raise "lookup not released"
          end
        end
      )

    target = target(owner, instructions: "Specialist instructions")
    handoff = entry(target, max_history_bytes: 1_024)

    source =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn _, params ->
              send(owner, {:inventory, params.function_tools})

              calls = [
                transfer(%{"note" => "Use record"}),
                call("lookup", "sibling", %{"secret" => "args-only"})
              ]

              Message.new_response(
                [
                  %Part.Thinking{content: "private reasoning", signature: "provider-signature"}
                  | calls
                ],
                finish_reason: :tool_calls,
                usage: %Usage{input_tokens: 3, output_tokens: 5}
              )
            end
          ]
        },
        instructions: "Source-only system instruction",
        handoffs: [handoff],
        tools: [lookup]
      )

    previous = %Request{parts: [%Part.User{content: String.duplicate("older ", 320)}]}

    task =
      Task.async(fn -> ExAgent.run(source, "Help me this turn", message_history: [previous]) end)

    assert_receive {:inventory, tools}
    assert Enum.map(tools, & &1.name) == ["lookup", @transfer]
    assert_receive {:lookup_dispatched, worker}
    refute_received {:target_request, _, _}
    send(worker, :confirmed)

    assert {:ok, result} = Task.await(task)
    assert result.output == "Specialist answer"
    assert result.handoff_target == "specialist"
    assert result.request_count == 2
    assert result.tool_calls == 2
    assert result.run_step == 2
    assert result.usage.input_tokens == 4
    assert result.usage.output_tokens == 6
    assert result.model.index == 1
    assert [^previous | _] = result.messages
    assert length(result.new_messages) == 4

    assert_receive {:target_request, [%Request{parts: [system, %Part.User{content: view}]}],
                    params}

    assert system == %Part.System{content: "Specialist instructions"}
    assert params.function_tools == []
    assert Retention.bytes(view) <= 1_024
    assert view =~ "Help me this turn"
    assert view =~ "ready"
    assert view =~ "Use record"

    for marker <- [
          "provider-signature",
          "private reasoning",
          "Source-only",
          "args-only",
          "raw-call-id"
        ] do
      refute view =~ marker
    end

    assert [%Part.ToolReturn{status: :succeeded}, %Part.ToolReturn{status: :succeeded}] =
             Enum.filter(Message.parts(result.new_messages), &is_struct(&1, Part.ToolReturn))
  end

  test "the reviewer edits the note and the same policy governs successor tools" do
    owner = self()

    privileged =
      Tool.new(name: "privileged", call: fn _, _ -> send(owner, :privileged_called) end)

    target =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn messages, params ->
              send(owner, {:target_request, messages, params})
              batch([call("privileged", "admin", %{})])
            end,
            "Handled without privilege"
          ]
        },
        tools: [privileged]
      )

    root = source(target, script: [batch([transfer(%{"note" => "model-original"})])])
    rules = Permissions.new!(rules: [{@transfer, :ask}, {"privileged", :deny}])
    deadline = System.monotonic_time(:millisecond) + 10_000

    approve = fn args ->
      send(owner, {:approval, args})
      {:approve, args: %{"note" => "reviewer-approved"}}
    end

    assert {:ok, %{output: "Handled without privilege", tool_calls: 2, request_count: 3} = result} =
             ExAgent.run(root, "Context",
               permissions: rules,
               approve: approve,
               deadline: deadline
             )

    assert_receive {:approval, %Part.ToolCall{args: %{"note" => "model-original"}}}
    assert_receive {:target_request, [%Request{parts: [%Part.User{content: view}]}], params}
    assert view =~ "reviewer-approved"
    refute view =~ "model-original"
    assert params.deadline == deadline
    refute_received :privileged_called

    assert %Part.ToolReturn{status: :denied} =
             Enum.find(
               Message.parts(result.messages),
               &match?(%Part.ToolReturn{tool_name: "privileged"}, &1)
             )
  end

  test "rejected or unconfirmed batches do not dispatch a successor" do
    owner = self()
    target = target(owner)
    denied = Permissions.new!(rules: [{@transfer, :deny}])

    assert {:ok, %{output: "Stayed", handoff_target: nil}} =
             ExAgent.run(source(target, script: [batch([transfer()]), "Stayed"]), "go",
               permissions: denied
             )

    effect =
      Tool.new(
        name: "effect",
        call: fn _, _ ->
          send(owner, :effect)
          {:unknown, :result_unconfirmed}
        end
      )

    calls = [transfer(), call("effect", "effect", %{})]

    assert {:error, %{reason: {:tool_execution_failed, "effect", :result_unconfirmed}} = error} =
             ExAgent.run(source(target, tools: [effect], script: [batch(calls)]), "go")

    assert ExAgent.RunError.unconfirmed_effect?(error)
    assert_received :effect

    many = [call(@transfer, "one", %{}), call("transfer_to_other", "two", %{}) | tl(calls)]
    ambiguous = source(target, tools: [effect], script: [batch(many)])

    ambiguous = %{
      ambiguous
      | handoffs:
          ambiguous.handoffs ++
            [Handoff.new(id: "other", description: "Other route", agent: target)]
    }

    assert {:error, %{reason: :multiple_handoffs, partial: %{tool_calls: 0}}} =
             ExAgent.run(ambiguous, "go")

    for terminal <- [:cancelled, :content_filter, :length] do
      response = Message.new_response(calls, finish_reason: terminal)

      assert {:error, %{reason: {:incomplete_response, ^terminal}}} =
               ExAgent.run(source(target, tools: [effect], script: [response]), "go")
    end

    refute_received :effect
    refute_received {:target_request, _, _}
  end

  test "max steps and request budgets are consumed throughout the turn" do
    specialist = target(self())

    for root <- [
          source(specialist, usage_limits: %UsageLimits{request_limit: 1}),
          source(%{specialist | usage_limits: %UsageLimits{request_limit: 1}})
        ] do
      assert {:error, %{reason: {:usage_limit_exceeded, :request_limit, 1}, partial: partial}} =
               ExAgent.run(root, "go")

      assert partial.request_count == 1
      assert partial.tool_calls == 1
      assert partial.handoff_target == nil
    end

    assert {:error, %{reason: {:max_steps_exceeded, 1}}} =
             ExAgent.run(source(specialist, max_steps: 1), "go")

    refute_received {:target_request, _, _}
  end

  test "the source final-step policy and output guardrails bind the specialist" do
    owner = self()

    effect = Tool.new(name: "effect", call: fn _, _ -> send(owner, :effect) end)

    specialist =
      ExAgent.new(
        model: %TestModel{script: [batch([call("effect", "effect", %{})])]},
        tools: [effect]
      )

    assert {:error, %{reason: {:max_steps_exceeded, 2}, partial: %{handoff_target: "specialist"}}} =
             ExAgent.run(source(specialist, max_steps: 2, on_max_steps: :final), "go")

    refute_received :effect

    rule = Guardrail.output("answer-policy", fn "Specialist answer" -> {:tripwire, nil} end)

    assert {:error,
            %{reason: {:guardrail_tripped, "answer-policy", :output, nil}, partial: partial}} =
             ExAgent.run(source(target(owner), capabilities: [rule]), "go")

    assert partial.handoff_target == "specialist"
    assert partial.request_count == 2
    assert partial.output == nil
  end

  test "stream orders the transition between old and new steps and has one terminal" do
    target = target(self())
    root = source(target, script: [batch([transfer(%{"note" => "sensitive-note"})])])
    events = ExAgent.run_stream(root, "go") |> Enum.to_list()

    assert [{:run_started, %{run_id: id}} | _] = events
    assert {:result, %{run_id: ^id, handoff_target: "specialist"}} = List.last(events)

    assert {:tool_call_finished, %{call_ref: call_ref, return: %{tool_call_id: "raw-call-id"}}} =
             List.keyfind(events, :tool_call_finished, 0)

    assert [
             {:run_step_finished, %{step: 1, outcome: :continued}},
             {:run_handoff, %{step: 1, from: nil, to: "specialist", call_ref: ^call_ref}},
             {:run_step_started, %{step: 2}},
             {:text_delta, %{step: 2, text: "Specialist "}}
             | _
           ] = Enum.drop_while(events, &(elem(&1, 0) != :run_step_finished))

    assert_receive {:target_request, _, _}

    # The broker pauses at the content-free transition. Halting there prevents
    # the first specialist request.
    root
    |> ExAgent.run_stream("go")
    |> Enum.reduce_while(nil, fn
      {:run_handoff, data}, _ -> {:halt, data}
      _, nil -> {:cont, nil}
    end)
    |> then(&assert(&1.to == "specialist"))

    refute_received {:target_request, _, _}
  end

  test "an explicit grant and actual image input capability are both required" do
    owner = self()
    tool_image = %{@image | "data" => Base.encode64(Base.decode64!(@image["data"]) <> "tool")}

    image_tool =
      Tool.new(
        name: "image",
        result_mode: :multimodal,
        call: fn _, _ ->
          {:content, [%{"type" => "text", "text" => "camera caption"}, tool_image]}
        end
      )

    prompt = [%{"type" => "text", "text" => "Look at this"}, @image]
    response = batch([call("image", "camera", %{}), transfer()])

    for {agent, grant, expected} <- [
          {target(owner), true, [@image, tool_image]},
          {target(owner), false, []},
          {ExAgent.new(model: %TextModel{owner: owner}), true, []}
        ] do
      root =
        source(agent, entry_opts: [share_images: grant], tools: [image_tool], script: [response])

      assert {:ok, result} = ExAgent.run(root, prompt)
      assert result.handoff_target == "specialist"

      messages =
        receive do
          {:target_history, messages} -> messages
          {:target_request, messages, _} -> messages
        after
          1000 -> flunk("missing successor request")
        end

      assert [%Part.User{content: view}] = Message.parts(messages)

      {text, images} =
        case view do
          [%{"type" => "text", "text" => text} | images] -> {text, images}
          text -> {text, []}
        end

      assert images == expected
      assert text =~ "camera caption"
      assert text =~ "Look at this"
      refute text =~ @image["data"]
    end

    swapped = target(owner, capabilities: [%SelectModel{model: %TextModel{owner: owner}}])
    root = source(swapped, entry_opts: [share_images: true])
    assert {:error, %{reason: {:unsupported, :handoff_image_input}}} = ExAgent.run(root, prompt)
    refute_received {:target_history, _}
    refute_received {:target_request, _, _}
  end

  test "an audio grant only selects current clips within the shared attachment budget" do
    older_clip = audio_file(<<129, 130>>, "previous.wav")
    earlier = Message.new_request([%Part.User{content: [older_clip]}])
    small = audio_file(<<128, 131>>, "current.wav")
    extra = audio_file(<<132, 133>>, "extra.wav")
    oversized = audio_file(:binary.copy(<<128>>, 1_024), "large.wav")
    clip = Map.delete(small, "filename")
    budget = 2 * (Retention.bytes(@image) + Retention.bytes(clip))

    prompt = [
      %{"type" => "text", "text" => "Listen to the clip"},
      oversized,
      small,
      extra,
      @image
    ]

    model = audio_model(self())
    agent = ExAgent.new(model: model)

    granted =
      source(agent,
        entry_opts: [share_audio: true, share_images: true, max_history_bytes: budget]
      )

    assert {:ok, %{messages: [^earlier, request | _]}} =
             ExAgent.run(granted, prompt, message_history: [earlier])

    assert [%Part.User{content: ^prompt}] = request.parts
    assert_receive {:audio_request, messages}

    assert [%Part.User{content: [%{"text" => text}, @image, ^clip] = view}] =
             Message.parts(messages)

    assert Retention.bytes(view) <= budget
    assert text =~ "Listen to the clip"
    assert text =~ "[audio attachment]"

    denied = source(agent, entry_opts: [share_images: true])
    assert {:ok, _} = ExAgent.run(denied, prompt, message_history: [earlier])
    assert_receive {:audio_request, messages}
    assert [%Part.User{content: [%{"text" => denied_view}, @image]}] = Message.parts(messages)
    assert denied_view =~ "[audio attachment]"

    for text <- [text, denied_view], file <- [older_clip, oversized, small, extra] do
      refute text =~ file["filename"]
      refute text =~ file["data"]
    end
  end

  test "the effective model and every nested Fallback leaf must support forwarded audio" do
    audio = audio_model(self())
    text_only = %TextModel{owner: self()}
    all_audio = Fallback.new(models: [audio, Fallback.new(models: [audio])])
    mixed = Fallback.new(models: [audio, Fallback.new(models: [audio, text_only])])
    clip = Map.delete(audio_file(<<128, 132>>, "private.wav"), "filename")

    incompatible = [
      ExAgent.new(model: text_only),
      ExAgent.new(model: audio, capabilities: [%SelectModel{model: text_only}]),
      ExAgent.new(model: audio, capabilities: [%SelectModel{model: mixed}])
    ]

    for agent <- incompatible do
      root = source(agent, entry_opts: [share_audio: true])

      assert {:error,
              %{reason: {:unsupported, :handoff_audio_input}, partial: %{request_count: 1}}} =
               ExAgent.run(root, [clip])

      refute_received {:target_history, _}
      refute_received {:audio_request, _}
    end

    agent = ExAgent.new(model: text_only, capabilities: [%SelectModel{model: all_audio}])
    root = source(agent, entry_opts: [share_audio: true])
    assert {:ok, %{output: "Heard the clip", request_count: 2}} = ExAgent.run(root, [clip])
    assert_receive {:audio_request, [%Request{parts: [%Part.User{content: [_, ^clip]}]}]}
    refute_received {:target_history, _}
  end

  test "Server retains the accepted specialist answer and starts the next turn on the source" do
    owner = self()

    root =
      source(target(owner),
        script: [
          batch([transfer(%{"note" => "private note"})]),
          fn messages, _ ->
            send(owner, {:source_again, messages})
            "Source next turn"
          end
        ]
      )

    server = start_supervised!({Server, agent: root})
    assert {:ok, %{event_cursor: cursor}} = Server.history_page(server)
    assert :ok = Server.attach(server, self(), delivery: :demand)

    assert {:ok, %{output: "Specialist answer", run_id: id, handoff_target: "specialist"}} =
             Server.chat(server, "Original prompt", stream_text: true)

    assert_receive {:exagent_events_ready, ^server, notice}

    assert {:ok, %{items: events, cursor: head}} =
             Server.events_since(server, cursor, notice: notice)

    assert :ok = Server.ack_events(server, notice, head)

    assert [%Event{run_id: ^id, root_run_id: ^id, payload: payload} = event] =
             Enum.filter(events, &(&1.type == :run_handoff))

    assert [%Event{type: :tool_call_finished, payload: %{call_ref: call_ref}}] =
             Enum.filter(events, &(&1.type == :tool_call_finished))

    assert payload == %{
             to: "specialist",
             from: nil,
             call_ref: call_ref,
             step: 1
           }

    assert Event.strip_content(event).payload == payload
    refute inspect(event) =~ "private note"

    assert %Event{type: :run_finished, payload: %{handoff_target: "specialist"}} =
             List.last(events)

    assert {:ok, %{items: ["Original prompt", nil, nil, "Specialist answer"], draft: nil}} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert {:ok, %{output: "Source next turn", handoff_target: nil}} =
             Server.chat(server, "Follow-up")

    assert_receive {:source_again, [%Request{} = prior, %Request{} = latest]}
    assert [%Part.User{content: view}] = prior.parts
    assert view =~ "Specialist answer"
    assert [%Part.User{content: "Follow-up"}] = latest.parts
  end

  test "stock adapters send a portable view in both directions across signed history" do
    thinking = %{
      "type" => "thinking",
      "thinking" => "source-only-thought",
      "signature" => "signed-fixture"
    }

    call = %{
      "type" => "tool_use",
      "id" => "anthropic-private-id",
      "name" => @transfer,
      "input" => %{"arguments" => %{"note" => "Forward the issue"}}
    }

    first = anthropic([thinking, call], "tool_use")

    origin =
      start_supervised!({MCPHTTPServer, owner: self(), handler: fn _ -> json(first) end},
        id: :origin
      )

    answer = %{
      "id" => "resp_fixture",
      "object" => "response",
      "model" => "gpt-5.5",
      "status" => "completed",
      "output" => [
        %{
          "id" => "msg_fixture",
          "type" => "message",
          "role" => "assistant",
          "status" => "completed",
          "content" => [
            %{"type" => "output_text", "text" => "Specialist HTTP answer", "annotations" => []}
          ]
        }
      ],
      "usage" => %{"input_tokens" => 11, "output_tokens" => 7, "total_tokens" => 18}
    }

    successor =
      start_supervised!({MCPHTTPServer, owner: self(), handler: fn _ -> json(answer) end},
        id: :successor
      )

    specialist = ExAgent.new(model: req_llm(successor, "/v1", "openai:gpt-5.5"))

    router =
      ExAgent.new(
        model: req_llm(origin, "", "anthropic:claude-sonnet-4-5", reasoning_mode: :enabled),
        handoffs: [entry(specialist)]
      )

    server = start_supervised!({Server, agent: router})

    assert {:ok, %ExAgent.Result{output: "Specialist HTTP answer", messages: messages}} =
             Server.chat(server, "A user question")

    assert Message.to_json(messages) =~ "signed-fixture"
    [%{json: successor_wire}] = MCPHTTPServer.journal(successor)
    wire = Jason.encode!(successor_wire)
    assert wire =~ "A user question"
    assert wire =~ "Forward the issue"

    for marker <- ["signed-fixture", "source-only-thought", "anthropic-private-id"] do
      refute wire =~ marker
    end

    second = anthropic([%{"type" => "text", "text" => "Back on the source"}], "end_turn")
    :ok = MCPHTTPServer.handler(origin, fn _ -> json(second) end)
    assert {:ok, %{output: "Back on the source"}} = Server.chat(server, "A follow-up")
    [_, %{json: source_again}] = MCPHTTPServer.journal(origin)
    assert Jason.encode!(source_again) =~ "Specialist HTTP answer"
    refute Jason.encode!(source_again) =~ "signed-fixture"

    :ok = MCPHTTPServer.handler(origin, fn _ -> json(first) end)
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "handoff-http")
    config = continuation(store)
    permissions = Permissions.new!(rules: [{@transfer, :ask}])

    assert {:ok, %{status: :paused}} =
             ExAgent.run(router, "An approved question",
               continuation: config,
               permissions: permissions
             )

    assert {:ok, [approval]} = ExAgent.Continuation.pending(store, config.id)

    assert {:ok, %{continuation: reference}} =
             ExAgent.Continuation.decide(store, approval, :approve,
               actor: "reviewer",
               authorize: fn actor, :approve, _ -> {:ok, actor} end
             )

    assert {:ok, %{output: "Specialist HTTP answer", messages: history}} =
             ExAgent.resume(router, reference, continuation: config, permissions: permissions)

    assert Message.to_json(history) =~ "signed-fixture"
    assert length(MCPHTTPServer.journal(origin)) == 3
    [_, %{json: recovered_wire}] = MCPHTTPServer.journal(successor)
    wire = Jason.encode!(recovered_wire)
    assert wire =~ "An approved question"
    refute wire =~ "signed-fixture"
  end

  test "Session transfers its volatile actor before the specialist starts" do
    owner = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:exagent, :tool, :stop],
        fn
          _, _, %{tool_name: @transfer, run_id: run_id, call_ref: ref}, _ ->
            send(owner, {:transfer_tool_stop, run_id, ref})

          _, _, _, _ ->
            :ok
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    target =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn messages, _ ->
              send(owner, {:session_specialist, self(), messages})

              receive do
                :finish -> "Specialist answer"
              after
                5_000 -> raise "specialist not released"
              end
            end
          ]
        }
      )

    session = session(source(target), target)
    assert {:ok, "router"} = Session.start(session)
    assert {:ok, %{session_id: id}} = Session.health(session)
    :ok = PubSub.subscribe(PubSub.normalize(:local), Event.session_topic(id))
    task = Task.async(fn -> Session.chat(session, "router", "Help") end)

    assert_receive {:session_specialist, pid, _}
    assert {:ok, "specialist"} = Session.current(session)
    assert {:error, :turn_in_progress} = Session.end_turn(session, "specialist")

    assert_receive {:exagent_event,
                    %Event{
                      type: :session_turn_changed,
                      participant_id: "specialist",
                      run_id: run_id,
                      payload: %{via: :model_handoff, call_ref: ref}
                    }}

    assert_received {:transfer_tool_stop, ^run_id, ^ref}
    send(pid, :finish)

    assert {:ok, %{run_id: ^run_id, output: "Specialist answer", request_count: 2} = result} =
             Task.await(task)

    follow_up =
      Task.async(fn ->
        Session.chat(session, "specialist", "Follow-up", message_history: result.messages)
      end)

    assert_receive {:session_specialist, pid, [%Request{} = view, %Request{} = input]}
    assert [%Part.User{content: transcript}] = view.parts
    assert transcript =~ "Specialist answer"
    assert [%Part.User{content: "Follow-up"}] = input.parts
    send(pid, :finish)
    assert {:ok, %{request_count: 1}} = Task.await(follow_up)

    assert {:ok, "specialist"} = Session.end_turn(session, "specialist")
  end

  test "Session refuses a transfer to a different definition or against its policy" do
    specialist = target(self())
    different = ExAgent.new(model: %TestModel{label: "other"})

    for {target, policy, reason} <- [
          {different, :round_robin, :participant_definition_mismatch},
          {specialist, ForbidHandoff, :route_disabled}
        ] do
      session = session(source(specialist), target, policy)
      assert {:ok, "router"} = Session.start(session)

      assert {:error, %{reason: {:handoff_refused, ^reason}, partial: %{request_count: 1}}} =
               Session.chat(session, "router", "Help")

      assert {:ok, "router"} = Session.current(session)
    end

    refute_received {:target_request, _, _}
  end

  test "C7 rejects handoffs in structural workflows and Session chat before effects" do
    owner = self()
    specialist = target(owner)

    root =
      source(specialist,
        script: [
          fn _, _ ->
            send(owner, :source_io)
            batch([transfer()])
          end
        ]
      )

    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "handoff-test")
    config = continuation(store)
    reason = {:unsupported, :continuation_handoff}

    for {module, fixture} <- [{Composition, :sequence}, {Flow, :flow}] do
      {definition, opts} = apply(ExAgent.PublishedContinuationFixture, fixture, [owner, store])
      definition = %{definition | steps: Enum.map(definition.steps, &%{&1 | agent: root})}
      assert {:error, %{reason: ^reason}} = module.run(definition, "go", opts)
      assert {:error, %{reason: ^reason}} = module.resume(definition, %{}, opts)
    end

    session = session(root, specialist)
    assert {:ok, "router"} = Session.start(session)
    assert {:error, ^reason} = Session.chat(session, "router", "go", continuation: config)

    assert {:error, :not_found} = Store.load_record(store, :agent, config.id)
    refute_received :source_io
    refute_received {:target_request, _, _}
  end

  test "ambiguous handoffs reject the whole batch before the output function or an ordinary tool" do
    owner = self()
    specialist = target(owner)

    output =
      ExAgent.Output.function("finish", %{"type" => "object"}, fn _, _ ->
        send(owner, :output_ran)
        {:ok, "structured"}
      end)

    sibling = Tool.new(name: "sibling", call: fn _, _ -> send(owner, :tool_ran) end)

    calls = [
      transfer(),
      call("finish", "output", %{}),
      call("transfer_to_other", "other", %{}),
      call("sibling", "sibling", %{})
    ]

    agent =
      ExAgent.new(
        model: %TestModel{script: [batch(calls)]},
        handoffs: [entry(specialist), entry(specialist, id: "other")],
        tools: [sibling],
        output: output
      )

    assert {:error, %{reason: :multiple_handoffs, partial: %{tool_calls: 0}}} =
             ExAgent.run(agent, "route")

    refute_received :output_ran
    refute_received :tool_ran
    refute_received {:target_request, _, _}
  end

  test "the specialist sees a fixed notice instead of the rejected argument and its path" do
    owner = self()
    private = "private-field-in-tool-args"

    lookup =
      Tool.new(
        name: "lookup",
        parameters_json_schema: %{"type" => "object", "additionalProperties" => false},
        call: fn _, _ -> send(owner, :lookup_called) end
      )

    calls = [call("lookup", "lookup-1", %{private => true}), transfer()]
    agent = source(target(owner), tools: [lookup], script: [batch(calls)])

    assert {:ok, %{output: "Specialist answer", messages: messages}} = ExAgent.run(agent, "route")
    assert Message.to_json(messages) =~ private
    refute_received :lookup_called
    assert_receive {:target_request, [%Request{parts: [%Part.User{content: view}]}], _}
    assert view =~ "The tool arguments were rejected."
    refute view =~ private
  end

  test "validates destination ids, configurations and collision-free inventory" do
    target = target(self())
    assert_raise ArgumentError, ~r/:id/, fn -> entry(target, id: "with space") end
    assert_raise ArgumentError, ~r/:share_images/, fn -> entry(target, share_images: "yes") end
    assert_raise ArgumentError, ~r/:share_audio/, fn -> entry(target, share_audio: "yes") end

    assert_raise ArgumentError, ~r/:handoffs/, fn ->
      ExAgent.new(model: %TestModel{}, handoffs: [entry(target), entry(target)])
    end

    assert_raise ArgumentError, ~r/:handoffs/, fn ->
      source(target, tools: [Tool.new(name: @transfer, call: fn _, _ -> :ok end)])
    end
  end

  defp call(name, id, args), do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}
  defp transfer(args \\ %{}), do: call(@transfer, "raw-call-id", args)

  defp batch(calls) do
    Message.new_response(calls,
      finish_reason: :tool_calls,
      usage: %Usage{input_tokens: 1, output_tokens: length(calls)}
    )
  end

  defp entry(agent, opts \\ []) do
    Handoff.new(
      Keyword.merge(
        [id: "specialist", agent: agent, description: "Handle the user's issue"],
        opts
      )
    )
  end

  defp source(agent, opts \\ []) do
    {entry_opts, opts} = Keyword.pop(opts, :entry_opts, [])
    {script, opts} = Keyword.pop(opts, :script, [batch([transfer()])])
    ExAgent.new([model: %TestModel{script: script}, handoffs: [entry(agent, entry_opts)]] ++ opts)
  end

  defp target(owner, opts \\ []) do
    model = %TestModel{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [
        fn messages, params ->
          send(owner, {:target_request, messages, params})
          "Specialist answer"
        end
      ]
    }

    ExAgent.new([model: model] ++ opts)
  end

  defp audio_model(owner) do
    %ContinuationBindingModel{
      profile: %ExAgent.ModelProfile{supports_audio_input: true, supports_image_input: true},
      script: [
        fn messages, _ ->
          send(owner, {:audio_request, messages})
          "Heard the clip"
        end
      ]
    }
  end

  defp audio_file(samples, filename) do
    %{
      "type" => "file",
      "media_type" => "audio/wav",
      "data" => Base.encode64(WAV.mono(samples)),
      "filename" => filename
    }
  end

  defp session(root, specialist, policy \\ :round_robin) do
    start_supervised!(
      {Session,
       [
         session_id: ExAgent.Run.new_id("session"),
         policy: policy,
         pubsub: :local,
         participants: [
           Participant.new(id: "router", kind: :agent, ref: root),
           Participant.new(id: "specialist", kind: :agent, ref: specialist)
         ]
       ]}
    )
  end

  defp continuation(store) do
    %{
      store: store,
      id: "handoff",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "fixture", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn _ -> {:ok, %{}} end,
        load: fn model, _ -> {:ok, model} end
      }
    }
  end

  defp json(body), do: {200, [{"content-type", "application/json"}], Jason.encode!(body)}

  defp anthropic(content, stop_reason) do
    %{
      "id" => "msg_fixture",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-sonnet-4-5",
      "content" => content,
      "stop_reason" => stop_reason,
      "usage" => %{"input_tokens" => 11, "output_tokens" => 7}
    }
  end

  defp req_llm(peer, suffix, spec, opts \\ []) do
    url = String.replace_suffix(MCPHTTPServer.url(peer), "/mcp", suffix)
    ReqLLM.new([model: spec, base_url: url, api_key: "fixture"] ++ opts)
  end
end
