defmodule ExAgent.PublicValuesTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Message, ModelSettings, Runtime, Server}
  alias ExAgent.Eval.Report
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Server.Snapshot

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

    response = Message.new_response([%Part.Text{content: "ok"}], usage: usage)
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
