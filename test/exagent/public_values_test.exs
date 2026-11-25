defmodule ExAgent.PublicValuesTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Message, ModelSettings, Runtime, Server}
  alias ExAgent.Eval.Report
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Server.Snapshot

  test "run stop telemetry keeps the qualified receipt and releases application usage details" do
    handler = make_ref()

    :ok =
      :telemetry.attach(
        handler,
        [:exagent, :run, :stop],
        &__MODULE__.observe_usage/4,
        {handler, self()}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    private = String.duplicate("private-label", 128)

    usage = Usage.normalized(%{input_tokens: 2, cached_tokens: 1, total_cost: 0.001})
    usage = put_in(usage.details["custom"], private)

    reply =
      Message.new_response([%Part.Text{content: "done"}], usage: usage, finish_reason: :stop)

    assert {:ok, %{run_id: run, usage: original}} =
             ExAgent.run(ExAgent.new(name: "usage-export", model: %Test{script: [reply]}), "go")

    assert_receive {^handler, ^run, public}
    assert public.accounting == original.accounting
    assert %{"cents" => 0.1, "quality" => "estimated"} = public.accounting["cost"]
    assert public.accounting["availability"]["output"] == "unavailable"
    assert public.output_tokens == nil
    assert public.details == %{"cached_tokens" => 1}
    assert :erlang.external_size(public.details) < 64
  end

  test "composite participant IDs stay inside the Session when events are exported" do
    id = "private-member"
    :ok = ExAgent.PubSub.subscribe(ExAgent.PubSub.normalize(:local), Event.session_topic(id))

    session =
      start_supervised!({ExAgent.Session, session_id: id, pubsub: :local, participants: []})

    private = %{note: String.duplicate("host only", 32_768)}
    assert :ok = ExAgent.Session.join(session, id: private)

    assert_receive {:exagent_event,
                    %Event{type: :participant_joined, participant_id: ^private} = joined}

    occurred_at = %{joined.occurred_at | zone_abbr: private.note}
    exported = Event.strip_content(%{joined | occurred_at: occurred_at})
    assert exported.participant_id == nil
    assert exported.occurred_at == joined.occurred_at
    assert exported.payload.participant_id == nil
    assert :erlang.external_size(exported) < 2_048

    for id <- [0, "member"] do
      event = %{joined | participant_id: id, payload: %{participant_id: id}}

      assert %Event{participant_id: ^id, payload: %{participant_id: ^id}} =
               Event.strip_content(event)
    end

    assert_raise ArgumentError, fn -> Event.strip_content(%{joined | request_id: private}) end
  end

  def observe_usage(_, _, %{agent: "usage-export"} = meta, {handler, parent}),
    do: send(parent, {handler, meta.run_id, meta.usage})

  def observe_usage(_, _, _, _), do: :ok

  test "checkpoint operations use the same closed vocabulary for wire and native errors" do
    for operation <- [:agent, "agent", :session, "session", :unknown, "private context"] do
      payload = %{
        type: :checkpoint,
        operation: operation,
        persistence: %{error: %{operation: operation}}
      }

      for form <- [payload, Jason.decode!(Jason.encode!(payload))] do
        clean =
          Event.new(seq: 1, type: :run_failed, payload: form)
          |> Event.strip_content()
          |> Jason.encode!()
          |> Jason.decode!()

        expected =
          if operation in [:agent, "agent", :session, "session"], do: to_string(operation)

        assert clean["payload"]["operation"] == expected
        assert clean["payload"]["persistence"]["error"]["operation"] == expected
      end
    end
  end

  test "a checkpointed Server rejects unreadable parts before dispatch and can accept its next turn" do
    parent = self()

    agent =
      ExAgent.new(
        model: %Test{
          script: [
            fn _, _ ->
              send(parent, :dispatched)
              "ok"
            end
          ]
        }
      )

    server =
      start_supervised!({Server, agent: agent, agent_id: "reject-bad-history", store: :ets})

    bad_status = %Part.ToolReturn{
      tool_name: "tool",
      tool_call_id: "id",
      content: nil,
      status: :typo
    }

    bad_text = %Part.Text{content: %{"content" => "wrong type"}}

    for {msg, constructor} <- [
          {%Message.Request{parts: [bad_status]}, &Message.new_request/1},
          {%Message.Response{parts: [bad_text]}, &Message.new_response/1}
        ] do
      assert_raise ArgumentError, fn -> constructor.(msg.parts) end
      assert_raise ArgumentError, fn -> ExAgent.run(agent, "go", message_history: [msg]) end
      assert_raise ArgumentError, fn -> Server.chat(server, "go", message_history: [msg]) end
      assert {:error, :invalid_history} = Message.from_json(Message.to_json([msg]))
    end

    refute_received :dispatched
    assert {:ok, []} = Server.history(server)
    assert {:ok, %{output: "ok"}} = Server.chat(server, "go")
    assert_received :dispatched
  end

  test "history rejects ambiguous argument names before and after serialization" do
    call = %Part.ToolCall{tool_name: "read", args: %{rows: [%{"size" => 1, size: 2}]}}
    message = %Message.Response{parts: [call]}
    assert_raise ArgumentError, fn -> Message.new_response([call]) end
    refute Message.valid_history?([message])
    assert_raise Jason.EncodeError, fn -> Message.to_json([message]) end
    assert {:error, :invalid_checkpoint_response} = Message.checkpoint_response_json(message)

    raw =
      ~S([{"__type__":"response","parts":[{"__type__":"tool_call","tool_name":"read","args":{"rows":[{"size":1,"\u0073ize":2}]}}]}])

    assert {:error, :invalid_history} = Message.from_json(raw)
    assert {:ok, [_]} = Message.from_json(String.replace(raw, "0073", "0074"))

    fragment = Jason.Fragment.new(~s({"size":1,"size":2}))
    part = %Part.ToolReturn{tool_name: "read", tool_call_id: "id", content: [fragment]}
    assert_raise ArgumentError, fn -> Message.to_json([%Message.Request{parts: [part]}]) end
  end

  test "report export checks the selected version even when invalid fields encode as JSON" do
    for version <- [1, 2] do
      assert {:error, :invalid_report} =
               Report.to_map(%{Report.new([]) | suite: 17}, version: version)

      assert {:ok, map} = Report.to_map(%{Report.new([]) | suite: "production"}, version: version)
      assert {:ok, %Report{suite: "production"}} = Report.from_map(map)
    end
  end

  test "all settings inputs use the same definition and run boundary" do
    model = %Test{script: ["ok"]}
    agent = ExAgent.new(model: model)

    for bad <- [[max_tokens: 0], %{max_tokens: 0}, %ModelSettings{max_tokens: 0}] do
      assert_raise ArgumentError, ~r/max_tokens/, fn ->
        ExAgent.new(model: model, model_settings: bad)
      end

      assert_raise ArgumentError, ~r/max_tokens/, fn ->
        ExAgent.run(agent, "go", model_settings: bad)
      end
    end

    assert_raise ArgumentError, ~r/max_tokens/, fn ->
      ExAgent.run_stream(%{agent | model_settings: %ModelSettings{max_tokens: 0}}, "go")
    end

    assert_raise ArgumentError, ~r/max_tokens/, fn ->
      ModelSettings.merge(%ModelSettings{max_tokens: 0}, %ModelSettings{max_tokens: 5})
    end

    fields = [temperature: 1, top_p: 1, presence_penalty: 0, frequency_penalty: -1]
    expected = struct!(ModelSettings, fields)

    for input <- [expected, fields, Map.new(fields)] do
      assert ModelSettings.new(input) == expected
    end
  end

  test "message constructors accept only portable messages for their role" do
    assert_raise ArgumentError, fn -> Message.new_request([%Part.Text{content: "bad role"}]) end
    assert_raise ArgumentError, fn -> Message.new_response([%Part.User{content: "bad role"}]) end
    assert_raise ArgumentError, fn -> Message.new_response([], usage: 4) end
    assert_raise ArgumentError, fn -> Message.new_request([], timestamp: "yesterday") end

    assert_raise ArgumentError, fn ->
      Message.new_response([], continuation: %{"version" => -1})
    end

    assert_raise ArgumentError, fn ->
      Message.new_response([%Part.Text{content: "x", metadata: %{pid: self()}}])
    end

    assert_raise ArgumentError, fn ->
      Message.new_request([
        %Part.ToolReturn{tool_call_id: "c", tool_name: "t", content: nil, status: :typo}
      ])
    end
  end

  test "snapshot construction checks every portable field" do
    for opts <- [
          [agent_id: 7],
          [agent_id: "a", metadata: []],
          [agent_id: "a", metadata: %{pid: self()}],
          [agent_id: "a", revision: -1],
          [agent_id: "a", provider_state: "secret"],
          [agent_id: "a", usage: 1],
          [agent_id: "a", history: [%Message.Request{parts: [%Part.Text{content: "no"}]}]]
        ] do
      assert_raise ArgumentError, fn -> Snapshot.new(opts) end
    end
  end

  test "invalid history and malformed JSON have distinct closed reasons" do
    for input <- ["{", <<255>>, :not_bytes],
        do: assert(Message.from_json(input) == {:error, :invalid_json})

    for input <- ["null", "{}", "[null]", ~s([{"__type__":"unknown"}])],
        do: assert(Message.from_json(input) == {:error, :invalid_history})

    assert {:ok, []} = Message.from_json("[]")
  end

  test "the report map is a versioned representation" do
    assert {:ok, %{"format" => "exagent.eval_report"} = doc} = Report.to_map(Report.new([]))
    assert {:ok, %Report{imported: true} = read} = Report.from_map(doc)
    assert Report.to_json(Report.new([])) == {:ok, doc}
    assert Report.from_json(doc) == {:ok, read}
    assert {:error, :invalid_report} = Report.from_map(Jason.encode!(doc))
    assert {:error, :invalid_report} = Report.to_map(%{Report.new([]) | suite: self()})
  end

  @png "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="

  defp image_return(data, status) do
    content = %ExAgent.Tool.Content{
      parts: [%{"type" => "image", "media_type" => "image/png", "data" => data}]
    }

    %Part.ToolReturn{content: content, tool_call_id: "c", tool_name: "camera", status: status}
  end

  test "history decoding releases the input behind retained strings" do
    history = [%Message.Request{parts: [image_return(@png, :succeeded)]}]
    bytes = Message.to_json(history) <> String.duplicate(" ", 2_000_000)
    assert {:ok, [message]} = Message.from_json(bytes)
    data = hd(hd(message.parts).content.parts)["data"]
    assert data == @png
    assert :binary.referenced_byte_size(data) == byte_size(data)
  end

  test "direct struct histories reject invalid typed tool results at run and server admission" do
    agent = ExAgent.new(model: %Test{script: ["ok"]})
    {:ok, owner} = Server.start_link(agent: agent)

    for part <- [
          image_return(String.duplicate("AAAA", 280_000), :succeeded),
          image_return(@png, :failed)
        ] do
      history = [%Message.Request{parts: [part]}]

      assert_raise ArgumentError, ~r/message_history/, fn ->
        ExAgent.run(agent, "go", message_history: history)
      end

      assert_raise ArgumentError, ~r/message_history/, fn ->
        Server.chat(owner, "go", message_history: history)
      end
    end

    assert {:ok, []} = Server.history(owner)
  end

  test "event constructor validates the envelope and cursors are optional" do
    for opts <- [
          [seq: -1],
          [type: nil],
          [version: 3],
          [id: false],
          [source: :other],
          [occurred_at: :now],
          [emitter_id: ""],
          [run_id: 42],
          [payload: []],
          [metadata: nil]
        ] do
      assert_raise ArgumentError, fn ->
        Event.new(Keyword.merge([seq: 0, type: :custom], opts))
      end
    end

    assert nil == Event.cursor(Event.new(seq: 0, type: :custom))
  end

  test "native and decoded payloads have the same export, including nested errors" do
    private = "private-canary"
    error = %{type: :runtime, reason: private, diagnostic: %{type: "timeout", extra: private}}
    partial = %{new_messages: [private], extra: private, request_count: 1}
    nested = Map.merge(error, %{type: :run, partial: partial, extra: private})
    persistence = %{status: :unconfirmed, error: error, extra: private}

    for {type, payload} <- [
          {:text_delta, %{step: 1, text: private}},
          {:session_started, %{first: 1, persistence: persistence}},
          {:server_request_queued, %{position: :back}},
          {:run_failed,
           %{
             type: :checkpoint,
             reason: private,
             result: %{error: nested, status: :error, extra: private, result: %{run_id: private}},
             persistence: persistence
           }},
          {:run_paused, partial},
          {:future_event, %{}}
        ] do
      event = Event.new(type: type, seq: 1, payload: Map.put(payload, :extra, private))
      clean = Event.strip_content(event).payload
      refute inspect(clean) =~ private
      wire = %{event | payload: Jason.decode!(Jason.encode!(event.payload))}

      assert Jason.decode!(Jason.encode!(clean)) ==
               Jason.decode!(Jason.encode!(Event.strip_content(wire).payload))

      if type == :text_delta, do: assert(clean == %{step: 1, text: nil})
      if type == :run_failed, do: assert(clean.result.error.partial.request_count == 1)
    end
  end

  test "terminal, partial and operator views retain qualified counters only" do
    usage = %Usage{
      input_tokens: 1,
      output_tokens: nil,
      details: %{"cached_tokens" => 0, "label" => "private-canary"}
    }

    response =
      Message.new_response([%Part.Text{content: "ok"}], usage: usage, finish_reason: :stop)

    {:ok, server} = Server.start_link(agent: ExAgent.new(model: %Test{script: [response]}))
    assert {:ok, result} = Server.chat(server, "go")
    assert {:ok, summary} = Runtime.info(server, events: 20)
    assert summary.usage.details == %{"cached_tokens" => 0}
    assert summary.usage.accounting["availability"]["output"] == "unavailable"
    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    terminal = Enum.find(events, &(&1.type == :run_finished))
    partial = Event.error_payload(%ExAgent.RunError{reason: :timeout, partial: result})

    for data <- [
          Event.strip_content(terminal).payload.usage,
          Enum.find(summary.events.items, &(&1.type == :run_finished)).payload.usage,
          Event.strip_content(Event.new(type: :run_failed, seq: 1, payload: partial)).payload.partial.usage
        ] do
      assert data["details"] == %{"cached_tokens" => 0}
      assert data["accounting"]["availability"]["cache_read"] == "available"
      assert data["output_tokens"] == nil
    end
  end
end
