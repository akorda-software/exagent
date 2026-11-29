defmodule ExAgent.OutputStreamSemanticTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Catalog, Event, Message, Output, Run, RunEvent, Server}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Run.{Loop, OutputPreview}

  @schema %{
    type: "object",
    properties: %{
      summary: %{type: "string"},
      vendor: %{type: ["null", "string"]},
      amount: %{type: "integer"}
    }
  }

  test "root text grows through escapes, surrogate pairs and UTF-8 without a partial number" do
    agent = agent(output_stream: [stream_text_fields: [:summary]])
    {state, preview} = preview(agent)

    preview = sample(preview, state, ~S({"summary":"caf\u00))
    assert_preview(%{"summary" => "caf"})

    preview = sample(preview, state, ~S(E9 \uD83D))
    assert_preview(%{"summary" => "café "})

    preview = sample(preview, state, ~S(\uDE))
    refute_received %RunEvent{type: :output_partial}

    preview = sample(preview, state, ~S(80 \"go\"\\\n) <> <<0xC3>>)
    assert_preview(%{"summary" => "café 🚀 \"go\"\\\n"})

    preview = sample(preview, state, <<0xA9>>)
    summary = "café 🚀 \"go\"\\\né"
    assert_preview(%{"summary" => summary})

    preview = sample(preview, state, ~s(","amount":1))
    preview = sample(preview, state, "2")
    refute_received %RunEvent{type: :output_partial}

    _ = sample(preview, state, "3}")
    assert_preview(%{"summary" => summary, "amount" => 123})
  end

  test "without an opted-in text field only complete members are visible" do
    for opts <- [nil, []] do
      {state, preview} = preview(agent(output_stream: opts))
      preview = sample(preview, state, ~s({"summary":"pre))
      refute_received %RunEvent{type: :output_partial}
      _ = sample(preview, state, ~s(view"}))
      assert_preview(%{"summary" => "preview"})
    end
  end

  test "a not_null field must be complete and non-null even when it streams text" do
    agent = agent(output_stream: [stream_text_fields: [:vendor, :summary], not_null: ["vendor"]])
    {state, preview} = preview(agent)

    preview = sample(preview, state, ~s({"summary":"intro","vendor":"Ac))
    refute_received %RunEvent{type: :output_partial}

    preview = sample(preview, state, ~s(me","amount":0))
    assert_preview(%{"vendor" => "Acme", "summary" => "intro"})

    _ = sample(preview, state, "}")
    assert_preview(%{"vendor" => "Acme", "summary" => "intro", "amount" => 0})

    {_state, preview} = preview(agent)
    _ = sample(preview, state, ~s({"vendor":null,"summary":"withheld"}))
    refute_received %RunEvent{type: :output_partial}
  end

  test "lenient prompted previews recognize prose, BOM and comments in streams and Server" do
    first = "\uFEFFResults follow:\n```json\n{/* block { [ */\"vendor\":\"shop\",// line }\n"
    first = first <> ~S("summary":"pending // text)
    tail = ~S( said /* still text */"}) <> "\n```"
    raw = first <> tail
    final = %{"vendor" => "shop", "summary" => "pending // text said /* still text */"}

    lenient =
      agent(
        model: text_model([first, tail], raw),
        output_repair: :lenient,
        output_stream: [stream_text_fields: [:summary], not_null: [:vendor]]
      )

    expected = [%{"vendor" => "shop", "summary" => "pending // text"}, final]
    events = lenient |> ExAgent.run_stream("extract") |> Enum.to_list()
    assert stream_previews(events) == expected
    assert {:result, %{output: ^final}} = List.last(events)

    server = start_supervised!({Server, agent: lenient})
    assert {:ok, %{output: ^final}} = Server.chat(server, "extract", stream_text: true)
    assert {:ok, %{items: items}} = Server.events_since(server, nil)

    assert for(%Event{type: :output_partial, payload: %{output: output}} <- items, do: output) ==
             expected

    strict = %{
      lenient
      | output_repair: :none,
        model: text_model([first, tail], Jason.encode!(final))
    }

    assert stream_previews(Enum.to_list(ExAgent.run_stream(strict, "extract"))) == []
  end

  test "tolerant previews reject array objects and stop at a second root object" do
    agent = agent(output_repair: :lenient, output_stream: [stream_text_fields: [:summary]])
    {state, preview} = preview(agent)

    _ = sample(preview, state, ~s([{"summary":"array object"}]))
    refute_received %RunEvent{type: :output_partial}

    {state, preview} = preview(agent)
    preview = sample(preview, state, ~s([1,2] first {"summary":"first"}))
    assert_preview(%{"summary" => "first"})

    _ = sample(preview, state, ~s( second {"summary":"different"))
    refute_received %RunEvent{type: :output_partial}

    {state, preview} = preview(agent)
    _ = sample(preview, state, ~s({"summary":"one"} {"summary":"another"}))
    refute_received %RunEvent{type: :output_partial}
  end

  test "lenient prompted streaming waits for the first complete closing think tag" do
    agent = agent(output_repair: :lenient, output_stream: [stream_text_fields: [:summary]])
    {state, preview} = preview(agent)
    start = "\uFEFF \t<th"
    thought = ~s(ink>plan {"summary":"private draft"})
    partial_tag = "</thi"
    suffix = ~s(nk>{"summary":"pub)
    tail = ~s(lic"})

    preview = sample(preview, state, start)
    preview = sample(preview, state, thought)
    preview = sample(preview, state, partial_tag)
    refute_received %RunEvent{type: :output_partial}

    preview = sample(preview, state, suffix)
    assert_preview(%{"summary" => "pub"})
    _ = sample(preview, state, tail)
    assert_preview(%{"summary" => "public"})

    chunks = [start, thought, partial_tag, suffix, tail]
    raw = IO.iodata_to_binary(chunks)
    model = text_model(chunks, raw)
    events = agent |> Map.put(:model, model) |> ExAgent.run_stream("extract") |> Enum.to_list()

    assert stream_previews(events) == [%{"summary" => "public"}]
    refute Enum.any?(events, &match?({:thinking_delta, _}, &1))

    assert {:result,
            %{
              output: %{"summary" => "public"},
              output_repair: %{kinds: [:bom, :leading_think_block]}
            }} = List.last(events)
  end

  test "a lenient prompted union selects its branch when the outer key closes" do
    other = %{type: "object", properties: %{summary: %{type: "string"}}}
    output = [Output.tool(@schema, name: "bill"), Output.tool(other, name: "note")]

    agent =
      agent(
        output: output,
        output_repair: :lenient,
        output_stream: [stream_text_fields: [:summary], not_null: [:vendor]]
      )

    {state, preview} = preview(agent)
    preview = sample(preview, state, ~s(Result {"no))
    assert preview.name == nil

    preview = OutputPreview.text(preview, ~s(te"), state)
    assert preview.name == "note"

    # Only the other branch offers the vendor gate.
    preview = sample(preview, state, ~s( /* outside the branch */ : { "summary": "show))
    assert_preview(%{"summary" => "show"})
    _ = sample(preview, state, ~s(n"}}))
    assert_preview(%{"summary" => "shown"})
  end

  test "tool branch previews can stream a field inside the arguments envelope" do
    output = [Output.tool(@schema, name: "bill"), :text]

    {state, preview} =
      agent(
        output: output,
        output_mode: :tool,
        output_stream: [stream_text_fields: [:summary], not_null: [:vendor]]
      )
      |> preview()

    preview =
      OutputPreview.tool(
        preview,
        %{
          index: 0,
          name: "bill",
          arguments_codec: :arguments_envelope,
          fragment: ~s({"arguments":{"vendor":"one","summary":"tool)
        },
        state
      )

    assert_preview(%{"summary" => "tool", "vendor" => "one"})

    assert OutputPreview.tool(preview, %{index: 1, name: "other", fragment: ~s( private")}, state) ==
             preview

    refute_received %RunEvent{type: :output_partial}
  end

  test "definition and catalogue boundaries validate fields in all declaring branches" do
    plain = %{type: "string"}

    for field <- [
          %{type: "integer"},
          Map.put(plain, :enum, ["allowed"]),
          Map.put(plain, :const, "one"),
          Map.put(plain, :format, "date"),
          Map.put(plain, :pattern, "[A-Z]"),
          Map.put(plain, :minLength, 0),
          %{anyOf: [%{type: "string", minLength: 3}, %{type: "null"}]}
        ] do
      restricted = %{type: "object", properties: %{summary: field}}

      for output <- [
            restricted,
            [Output.tool(@schema, name: "a"), Output.tool(restricted, name: "b")]
          ] do
        assert_raise ArgumentError, ~r/:stream_text_fields/, fn ->
          agent(output: output, output_stream: [stream_text_fields: [:summary]])
        end
      end
    end

    for opts <- [
          %{not_null: [:vendor]},
          [include_state: true],
          [complete_fields: [:vendor]],
          [not_null: [:vendor], not_null: []],
          [not_null: [:missing]],
          [stream_text_fields: [""]],
          [stream_text_fields: nil]
        ] do
      assert_raise ArgumentError, ~r/:output_stream/, fn -> agent(output_stream: opts) end
    end

    assert_raise ArgumentError, ~r/:output_stream/, fn ->
      agent(output: :text, output_mode: :tool, output_stream: [])
    end

    assert_raise ArgumentError, fn ->
      agent(
        output: %{type: "object", properties: []},
        output_stream: [not_null: [:vendor]]
      )
    end

    assert %ExAgent{} =
             agent(output_stream: [stream_text_fields: [:summary], not_null: [:vendor]])

    invalid = %{agent() | output_stream: [not_null: [:missing]]}
    assert_raise ArgumentError, ~r/:output_stream/, fn -> ExAgent.run(invalid, "boundary") end

    ref = %{"id" => "preview", "version" => "1"}

    binding = %{
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{dump: &Map.from_struct/1, load: &Map.merge/2}
    }

    assert_raise ArgumentError, ~r/:output_stream/, fn ->
      Catalog.new([{ref, invalid, binding}])
    end
  end

  defp agent(opts \\ []) do
    [model: %TestModel{}, output_mode: :prompted, output: @schema]
    |> Keyword.merge(opts)
    |> ExAgent.new()
  end

  defp preview(agent) do
    owner = self()

    state = %Run{
      agent: agent,
      params: Loop.parameters(agent, []),
      run_step: 1,
      on_event: &send(owner, &1)
    }

    {state, OutputPreview.new(state)}
  end

  defp sample(preview, state, text),
    do: preview |> OutputPreview.text(text, state) |> OutputPreview.flush(state)

  defp assert_preview(data) do
    assert_received %RunEvent{type: :output_partial, data: %{output: ^data}}
    refute_received %RunEvent{type: :output_partial}
  end

  defp text_model(chunks, final) do
    response = Message.new_response([%Part.Text{content: final}], finish_reason: :stop)

    %TestModel{
      script: [TestModel.stream(Enum.map(chunks, &{:text_delta, &1}), {:finish, response})]
    }
  end

  defp stream_previews(events),
    do: for({:output_partial, %{output: output}} <- events, do: output)
end
