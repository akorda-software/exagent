defmodule ExAgent.CitationTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Event, Fixture, Message, Output, Permissions, Result, RunError}
  alias ExAgent.{SequenceApprovalFixture, Server, Store, Tool}
  alias ExAgent.Message.{Citation, Part, Response, Usage}
  alias ExAgent.Models.Test
  alias Citation.Range

  @answer "Café is documented."
  @range %Range{unit: :byte, start: 0, end: 5}
  @pages %Range{unit: :page, start: 2, end: 3}
  @excerpt "private extract from page two"
  @document "private_document_id"

  defmodule Rewrite do
    use ExAgent.Capability
    defstruct []

    def after_model_request(_, %Response{parts: [part]} = response, _, _) do
      {:ok, %{response | parts: [%{part | content: "Plain " <> part.content}]}}
    end
  end

  defmodule Recover do
    use ExAgent.Capability
    defstruct []

    def on_model_request_error(_, _, _, _) do
      {:recover, Message.new_response([%Part.Text{content: "recovered"}], finish_reason: :stop)}
    end
  end

  test "versioned history accepts legacy responses and checks the citation schema and ranges" do
    citation = citation()
    response = response()
    assert [%{"citations" => [wire]} = entry] = Jason.decode!(Message.to_json([response]))
    assert {:ok, [^response]} = Message.from_json(Jason.encode!([entry]))

    legacy = Map.delete(entry, "citations")

    assert {:ok, [%Response{citations: []} = restored]} =
             Message.from_json(Jason.encode!([legacy]))

    assert Jason.decode!(Message.to_json([restored])) == [legacy]

    for invalid <- [
          nil,
          [Map.put(wire, "data", "attachment content")],
          [%{wire | "kind" => "other"}],
          [%{wire | "quote" => String.duplicate("x", 1025)}],
          [put_in(wire, ["answer_range", "end"], 4)],
          [put_in(wire, ["answer_range", "end"], byte_size(@answer) + 1)],
          List.duplicate(wire, 33)
        ] do
      assert {:error, :invalid_history} =
               Message.from_json(Jason.encode!([%{entry | "citations" => invalid}]))
    end

    assert_raise ArgumentError, fn ->
      Message.new_response([%Part.Text{content: @answer}],
        citations: [%{citation | answer_range: %{@range | end: 4}}]
      )
    end

    for invalid_url <- ["data:text/plain;base64,UEZERg==", "https://name:secret@example.test/"] do
      assert_raise ArgumentError, fn -> Citation.new(:url, invalid_url) end
    end

    escaped = Citation.new(:attachment, String.duplicate("\a", 1024))

    assert_raise ArgumentError, fn ->
      Message.new_response([%Part.Text{content: @answer}], citations: List.duplicate(escaped, 3))
    end
  end

  test "an after-model rewrite removes the range in the effective response and event" do
    agent =
      ExAgent.new(model: %Test{script: [response()]}, capabilities: [%Rewrite{}])

    assert {:ok, %Result{output: "Plain " <> @answer} = result} = ExAgent.run(agent, "Read")
    assert [%Citation{answer_range: nil, source_range: @pages}] = Result.citations(result)
    response = List.last(result.messages)
    assert [%Citation{answer_range: nil, source_range: @pages}] = Response.citations(response)

    assert %{response: %{"citations" => [%{"answer_range" => nil}]}} =
             Event.payload(:model_response, %{step: 1, response: response})
  end

  test "output validators preserve original history ranges and project only verifiable output ranges" do
    for {validation, expected} <- [
          {fn text, _ -> {:ok, text} end, @range},
          {fn text, _ -> {:ok, "Summary " <> text} end, nil}
        ] do
      agent = ExAgent.new(model: %Test{script: [response()]}, output_validators: [validation])
      assert {:ok, %{output_mode: :text} = result} = ExAgent.run(agent, "Read")
      assert [%Citation{answer_range: ^expected, quote: @excerpt}] = Result.citations(result)

      assert [%Citation{answer_range: @range}] =
               result.messages |> List.last() |> Response.citations()

      projected = Event.result_payload(result)
      wire_range = if expected, do: %{"unit" => "byte", "start" => 0, "end" => 5}

      assert [%{"source" => @document, "quote" => @excerpt, "answer_range" => ^wire_range}] =
               projected.citations

      assert [_, %{"citations" => [%{"answer_range" => %{"start" => 0, "end" => 5}}]}] =
               projected.new_messages
    end
  end

  test "an output function cannot transfer an answer range even if it returns the same bytes" do
    response = response([call("publish")])
    schema = %{"type" => "object", "additionalProperties" => false}

    agent =
      ExAgent.new(
        model: %Test{script: [response]},
        output: Output.function("publish", schema, fn _, _ -> {:ok, @answer} end)
      )

    assert {:ok, %{output: @answer, output_name: "publish", output_mode: :tool} = result} =
             ExAgent.run(agent, "Read")

    assert [%Citation{answer_range: nil, source_range: @pages}] = Result.citations(result)
    assert [%Citation{answer_range: @range}] = Response.citations(response)
  end

  test "prompted output keeps its structured mode when a validator returns the original JSON" do
    text = ~s({"value":"cited"})
    range = %Range{unit: :byte, start: 10, end: 15}
    citation = Citation.new(:document, @document, answer_range: range)

    response =
      Message.new_response([%Part.Text{content: text}],
        citations: [citation],
        finish_reason: :stop
      )

    schema = %{"type" => "object", "properties" => %{"value" => %{"type" => "string"}}}

    agent =
      ExAgent.new(
        model: %Test{script: [response]},
        output: schema,
        output_mode: :prompted,
        output_validators: [fn %{"value" => "cited"}, _ -> {:ok, text} end]
      )

    assert {:ok, %{output: ^text, output_mode: :prompted} = result} =
             ExAgent.run(agent, "Read")

    assert [%Citation{answer_range: ^range}] =
             result.new_messages |> List.last() |> Response.citations()

    assert [%Citation{source: @document, answer_range: nil}] = Result.citations(result)

    assert %{output_mode: :prompted, citations: [%{"answer_range" => nil}]} =
             Event.result_payload(result)
  end

  test "a text completion from a structured output union keeps its answer range" do
    agent =
      ExAgent.new(
        model: %Test{script: [response()]},
        output: [ExAgent.Test.DefaultOutput, :text]
      )

    assert {:ok, %Result{output: @answer, output_mode: :text} = result} =
             ExAgent.run(agent, "Read")

    assert [%Citation{answer_range: @range}] = Result.citations(result)
  end

  for streamed? <- [false, true] do
    @streamed? streamed?
    test "discarding an invalid citation preserves an incomplete terminal and its usage (streamed: #{@streamed?})" do
      valid = citation()
      invalid = %{valid | answer_range: %{@range | end: 100}}
      incomplete = valid |> Map.delete(:quote) |> Map.put(:extra, "unrelated")

      response = %Response{
        parts: [%Part.Text{content: "truncated"}],
        citations: [invalid, incomplete, valid],
        finish_reason: :length,
        usage: %Usage{input_tokens: 21, output_tokens: 9}
      }

      agent = ExAgent.new(model: %Test{script: [response]}, capabilities: [%Recover{}])

      assert {:error,
              %RunError{
                reason: {:incomplete_response, :length},
                partial: %Result{
                  usage: %Usage{input_tokens: 21, output_tokens: 9},
                  pending_response: %Response{finish_reason: :length, citations: [^valid]}
                }
              }} = ExAgent.run(agent, "Read", stream_text: @streamed?)
    end
  end

  @tag :tmp_dir
  test "a cassette redactor can shorten an answer with a cited range", %{tmp_dir: dir} do
    path = Path.join(dir, "shortened.json")
    agent = ExAgent.new(model: %Test{script: [response()]})
    redact = fn response -> %{response | parts: [%Part.Text{content: "safe"}]} end
    {:ok, recorder} = Fixture.open(path, mode: :record, redact_response: redact)

    assert {:ok, %Result{output: "safe"} = recorded} =
             ExAgent.run(agent, "Read", fixture: recorder)

    assert [%Citation{source: @document, answer_range: nil, source_range: nil, quote: nil}] =
             Result.citations(recorded)

    assert {:ok, %{recorded: 1}} = Fixture.close(recorder)
    refute File.read!(path) =~ @excerpt
    {:ok, replay} = Fixture.open(path)
    assert {:ok, %Result{output: "safe"} = replayed} = ExAgent.run(agent, "Read", fixture: replay)
    assert Result.citations(replayed) == Result.citations(recorded)
    assert {:ok, %{hits: 1}} = Fixture.close(replay)
  end

  @tag :tmp_dir
  test "a streamed cassette redactor can supply new citations alongside cleaned inherited references",
       %{tmp_dir: dir} do
    path = Path.join(dir, "rewritten.json")
    agent = ExAgent.new(model: %Test{script: [response()]})
    text = "Public information."
    redacted = Citation.new(:document, "public-doc", quote: "Public", answer_range: @range)

    redact = fn response ->
      %{
        response
        | parts: [%Part.Text{content: text}],
          citations: response.citations ++ [redacted]
      }
    end

    {:ok, recorder} = Fixture.open(path, mode: :record, redact_response: redact)

    assert {:ok, %Result{output: ^text} = recorded} =
             ExAgent.run(agent, "Read", fixture: recorder, stream_text: true)

    assert [
             %Citation{source: @document, answer_range: nil, source_range: nil, quote: nil},
             ^redacted
           ] = Result.citations(recorded)

    assert {:ok, %{recorded: 1}} = Fixture.close(recorder)
    bytes = File.read!(path)
    refute bytes =~ @excerpt
    refute bytes =~ @answer

    {:ok, replay} = Fixture.open(path)
    assert {:ok, %Result{output: ^text} = replayed} = ExAgent.run(agent, "Read", fixture: replay)
    assert Result.citations(replayed) == Result.citations(recorded)
    assert {:ok, %{hits: 1}} = Fixture.close(replay)
  end

  test "terminal and model events retain citations in the UI payload and redact them for export" do
    agent = ExAgent.new(model: %Test{script: [response()]})
    assert {:ok, result} = ExAgent.run(agent, "Read")
    response = List.last(result.new_messages)

    for {type, payload, field} <- [
          {:run_finished, Event.result_payload(result), :citations},
          {:model_response, Event.payload(:model_response, %{step: 1, response: response}),
           :response}
        ] do
      event = Event.new(seq: 1, type: type, payload: payload)
      assert Jason.encode!(event) =~ @excerpt

      stripped = Event.strip_content(event)
      assert stripped.payload[field] == nil
      refute Jason.encode!(stripped) =~ @document
      refute Jason.encode!(stripped) =~ @excerpt

      decoded_payload = event.payload |> Jason.encode!() |> Jason.decode!()
      wire_stripped = Event.strip_content(%{event | payload: decoded_payload})
      assert wire_stripped.payload[Atom.to_string(field)] == nil
      refute Jason.encode!(wire_stripped) =~ @excerpt
    end
  end

  test "a restarted Server restores citations in a bounded history page" do
    start_supervised!({Store.ETS, name: __MODULE__})
    adapter = {Store.ETS, __MODULE__}
    agent = ExAgent.new(model: %Test{script: [response()]})
    opts = [agent: agent, agent_id: "citations", store: adapter]
    {:ok, server} = Server.start_link(opts)

    assert {:ok, %Result{output: @answer}} = Server.chat(server, "Read")
    assert {:ok, %{items: events}} = Server.events_since(server, nil)

    assert %Event{payload: %{citations: [%{"source" => @document}]}} =
             Enum.find(events, &(&1.type == :run_finished))

    assert {:ok, snapshot} = Store.load_agent_snapshot(adapter, "citations")
    assert {:ok, [_, %Response{} = response]} = Server.Snapshot.messages(snapshot)
    assert Response.citations(response) == [citation()]

    :ok = GenServer.stop(server)
    {:ok, reopened} = Server.start_link(opts)
    assert {:ok, %{items: [^response]}} = Server.history_page(reopened, limit: 1)
    assert {:ok, %{items: [@answer]}} = Server.history_page(reopened, limit: 1, projection: :chat)
  end

  test "C7 restores typed citations and images without repeating a confirmed effect" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "citations")
    owner = self()

    data =
      Base.encode64(Base.decode64!(ExAgent.Test.Image.png_base64()) <> "fixture image marker")

    image = %{"type" => "image", "media_type" => "image/png", "data" => data}
    citation = citation()
    first_response = response([call("capture")])

    build = fn ->
      ExAgent.new(
        model: %Test{
          script: [
            first_response,
            {:tool_calls, [call("confirm")]},
            fn messages, _ ->
              previous = Enum.find(messages, &match?(%Response{citations: [^citation]}, &1))
              send(owner, {:resumed, previous})
              "confirmed"
            end
          ]
        },
        tools: [
          Tool.new(
            name: "capture",
            result_mode: :multimodal,
            parameters_json_schema: %{"type" => "object"},
            call: fn _, _ ->
              send(owner, :capture)
              {:content, [image]}
            end
          ),
          Tool.new(
            name: "confirm",
            parameters_json_schema: %{"type" => "object"},
            call: fn _, _ ->
              send(owner, :confirm)
              "ok"
            end
          )
        ]
      )
    end

    opts = [
      permissions: Permissions.new!(rules: [{"confirm", :ask}]),
      continuation: %{
        store: store,
        id: "run",
        definition: %{"id" => "citations", "version" => "1"},
        policy: %{"id" => "manual", "version" => "1"},
        model_ref: %{"id" => "test", "version" => "1"},
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 60_000,
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]

    assert {:ok, %Result{status: :paused}} = ExAgent.run(build.(), "Read", opts)
    assert_received :capture
    refute_received :confirm

    assert {:ok, record} = Store.load_record(store, :agent, "run")
    bytes = record["snapshot"]["message_history"]
    assert [_] = :binary.matches(bytes, data)
    assert {:ok, messages} = Message.from_json(bytes)
    assert [_, %Response{citations: [^citation]} = restored_response | _] = messages
    assert restored_response.parts == first_response.parts

    assert %Part.ToolReturn{content: %Tool.Content{parts: [^image]}} =
             Enum.find(Message.parts(messages), &match?(%Part.ToolReturn{}, &1))

    [approval] = Map.keys(record["execution"]["progress"]["approvals"])
    assert {:ok, %{record: approved}} = SequenceApprovalFixture.decide(store, record, approval)

    assert {:ok, %{output: "confirmed", output_mode: :text, messages: history} = result} =
             ExAgent.resume(build.(), SequenceApprovalFixture.reference(approved), opts)

    assert_received :confirm
    assert_received {:resumed, ^restored_response}
    refute_received :capture
    refute_received :confirm
    assert restored_response in history
    assert Result.citations(result) == []
    assert [_] = :binary.matches(Message.to_json(history), data)
  end

  defp citation,
    do:
      Citation.new(:document, @document,
        quote: @excerpt,
        source_range: @pages,
        answer_range: @range
      )

  defp response(parts \\ []),
    do:
      Message.new_response([%Part.Text{content: @answer} | parts],
        citations: [citation()],
        finish_reason: if(parts == [], do: :stop, else: :tool_calls)
      )

  defp call(name), do: %Part.ToolCall{tool_name: name, tool_call_id: "#{name}_1", args: %{}}
end
