defmodule ExAgent.CitationTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Event, Message, Output, Permissions, Result, SequenceApprovalFixture}
  alias ExAgent.{Server, Store, Tool}
  alias ExAgent.Message.{Citation, Part, Response}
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
      assert {:ok, result} = ExAgent.run(agent, "Read")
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

    assert {:ok, %Result{output: @answer, output_name: "publish"} = result} =
             ExAgent.run(agent, "Read")

    assert [%Citation{answer_range: nil, source_range: @pages}] = Result.citations(result)
    assert [%Citation{answer_range: @range}] = Response.citations(response)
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

    assert {:ok, %Result{output: "confirmed", messages: history} = result} =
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
    do: Message.new_response([%Part.Text{content: @answer} | parts], citations: [citation()])

  defp call(name), do: %Part.ToolCall{tool_name: name, tool_call_id: "#{name}_1", args: %{}}
end
