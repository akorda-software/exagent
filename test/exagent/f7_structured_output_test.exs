defmodule ExAgent.F7StructuredOutputTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.{Output, OutputRepair, OutputSchema, Run, RunError}
  alias ExAgent.Continuation.{Frame, Record}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Run.{Loop, OutputPreview}

  @schema %{
    "type" => "object",
    "properties" => %{
      "a" => %{"type" => "string"},
      "note" => %{"type" => ["string", "null"]},
      "enabled" => %{"anyOf" => [%{"type" => "null"}, %{"type" => "boolean"}]},
      "approved" => %{"type" => ["boolean", "null"]},
      "tags" => %{"type" => "array", "items" => %{"type" => "string"}}
    }
  }

  defmodule Card do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:label, :string)
      field(:note, :string)
    end

    def changeset(card, attrs), do: cast(card, attrs, [:label, :note])

    def exagent_field_aliases,
      do: Process.get({__MODULE__, :aliases}, %{label: ["title", "nombre"]})
  end

  defmodule Folder do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:label, :string)
      embeds_one(:primary, Card)
      embeds_many(:cards, Card)
    end

    def changeset(folder, attrs) do
      folder |> cast(attrs, [:label]) |> cast_embed(:primary) |> cast_embed(:cards)
    end

    def exagent_field_aliases, do: %{primary: ["main"], label: ["title"]}
  end

  defmodule ConstrainedCard do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:reference, :integer)
      field(:label, :string)
    end

    def changeset(card, attrs) do
      card = card |> cast(attrs, [:reference, :label]) |> validate_required([:reference])

      if changed?(card, :label), do: validate_length(card, :label, max: 5), else: card
    end

    def exagent_field_aliases, do: %{reference: ["id", "ref"], label: ["title"]}
  end

  defmodule ObserveRequestOutput do
    use ExAgent.Capability

    @impl true
    def before_model_request(_capability, request, ctx) do
      send(ctx.deps, {:request_output_object, request.output.object})
      {:ok, request}
    end
  end

  test "completed output escapes raw controls and converts only true and false to booleans" do
    raw = ~s({"note":"línea\nsegunda\rseparada\tfin","enabled":"  TrUe  ","approved":" FALse "})

    assert {:ok,
            %{
              output: %{
                "note" => "línea\nsegunda\rseparada\tfin",
                "enabled" => true,
                "approved" => false
              },
              output_repair: %{
                kinds: [:unescaped_control_chars, :string_to_boolean],
                repair_version: 1
              }
            }} = execute(raw)

    for value <- ["yes", "1", "0", "false!", "truth"] do
      assert_strict_failure(Jason.encode!(%{"enabled" => value}), @schema)
    end

    assert_strict_failure(~s({"note":"only\btab, CR and LF"}), @schema)

    assert {:ok, %{output_repair: nil}} = execute(~S({"note":"escaped\ntext\tvalue"}))
  end

  test "quote repair uses physical line, object value boundaries and the selected property's type" do
    for note <- [~s(Talleres "El Sol" SL), ~s(dijo "hola, adiós" hoy)] do
      raw = ~s({"note":"#{note}" /* after value */, "a":"keep"})

      assert {:ok,
              %{
                output: %{"note" => ^note, "a" => "keep"},
                output_repair: %{kinds: [:comments, :unescaped_quotes]}
              }} = execute(raw)
    end

    for raw <- [
          ~s({"a": "x" "b": "y"}),
          ~s({"nota": "dijo "hola", "x": 1}),
          ~s({"a": "x" /* missing comma */ "b" /* key */ : "y"}),
          ~s({"note":"dijo "hola" hoy\ncontinuó"}),
          ~s({"note":"dijo "hola" hoy\tcontinuó"}),
          ~s({"note":"dijo "hola" hoy",}),
          ~s({"note":/* before value */"dijo "hola" hoy"}),
          ~s({"tags":["dijo "hola" hoy"]}),
          ~s({"not offered":"dijo "hola" hoy"}),
          ~s({"enabled":"dijo "hola" hoy"})
        ] do
      assert_strict_failure(
        raw,
        Map.put(
          @schema,
          "properties",
          Map.put(@schema["properties"], "nota", %{"type" => "string"})
        )
      )
    end
  end

  property "quote repair conserves the multiset of raw keys outside the quoted span" do
    check all(
            names <-
              uniq_list_of(string(:printable, min_length: 1, max_length: 15), max_length: 8),
            word <- string(?a..?z, min_length: 1, max_length: 18),
            count <- integer(-100..100),
            max_runs: 80
          ) do
      key = "path/~"
      note = ~s(dijo "#{word}, adiós" hoy)
      leaf = %{"type" => "object", "properties" => %{key => %{"type" => "string"}}}

      schema = %{
        "type" => "object",
        "properties" => %{"lines" => %{"type" => "array", "items" => leaf}}
      }

      ordinary = Map.new(names, &{"prefix: " <> &1, count})
      marker = "replace only this quoted value"
      expected = Map.put(ordinary, "lines", [%{key => marker}, %{key => "keep"}])
      encoded = Jason.encode!(expected)
      raw = String.replace(encoded, Jason.encode!(marker), ~s("#{note}"), global: false)
      expected = put_in(expected, ["lines", Access.at(0), key], note)

      assert {:ok, repaired, %{kinds: [:unescaped_quotes]}} =
               OutputRepair.repair({:text, raw}, schema)

      assert key_multiset(repaired) == key_multiset(expected)
      assert repaired == expected
    end
  end

  test "optional aliases survive strict validation and work inside both embed cardinalities" do
    raw =
      ~s({"title":"Folder","main":{"title":"First"},"cards":[{"nombre":"Second"},{"title":"Third"}]})

    assert {:ok,
            %{
              output: %Folder{
                label: "Folder",
                primary: %Card{label: "First"},
                cards: [%Card{label: "Second"}, %Card{label: "Third"}]
              },
              output_repair: %{kinds: [:field_alias]}
            }} = execute(raw, Folder)

    assert {:ok,
            %{
              output: %Folder{
                label: nil,
                primary: nil,
                cards: [%Card{label: nil}, %Card{label: nil}]
              },
              output_repair: nil
            }} =
             execute(raw, Folder, :none)

    assert {:ok, %{output: %Card{label: nil}, output_repair: nil}} =
             execute(~s({"Title":"different bytes"}), Card)

    for {schema, raw} <- [
          {Card, ~s({"label":"canonical","title":"alias"})},
          {Card, ~s({"title":"first","nombre":"second"})},
          {Folder, ~s({"primary":{"label":null,"title":"alias"}})},
          {Folder, ~s({"cards":[{"label":"keep"},{"title":"first","nombre":"second"}]})},
          {[Output.tool(Card, name: "card"), @schema],
           ~s({"card":{"label":"keep","title":"alias"}})}
        ] do
      assert {:ok, %{output: output, output_name: name, output_repair: nil}} =
               execute(raw, schema, :none)

      assert {:ok, %{output: ^output, output_name: ^name, output_repair: nil}} =
               execute(raw, schema, :lenient)
    end
  end

  test "an alias that fails the changeset preserves optional fields from strict output" do
    raw = ~s({"reference":7,"title":"too long"})
    remapped = %{"reference" => 7, "label" => "too long"}
    json_schema = OutputSchema.json_schema(ConstrainedCard)

    assert {:ok, ^remapped} = OutputSchema.validate(json_schema, remapped)
    assert {:error, [%{field: :label}]} = OutputSchema.validate(ConstrainedCard, remapped)

    assert {:ok,
            %{output: %ConstrainedCard{reference: 7, label: nil} = output, output_repair: nil}} =
             execute(raw, ConstrainedCard, :none)

    assert {:ok, %{output: ^output, output_repair: nil}} =
             execute(raw, ConstrainedCard, :lenient)
  end

  test "conflicts on a required field preserve the strict error" do
    assert_strict_failure(~s({"reference":false,"id":7}), ConstrainedCard)
    assert_strict_failure(~s({"id":7,"ref":7}), ConstrainedCard)
  end

  test "tool aliases align optional fields and keep strict successes on conflict or failed validation" do
    for {args, expected, kinds} <- [
          {%{"reference" => 7, "title" => "label"}, "label", [:field_alias]},
          {%{"reference" => 7, "label" => "keep", "title" => "alias"}, "keep", []},
          {%{"reference" => 7, "title" => 123}, nil, []},
          {%{"reference" => 7, "title" => "too long"}, nil, []},
          {%{"reference" => 7, "Title" => "label"}, nil, []}
        ] do
      assert {:ok, %{output: %ConstrainedCard{reference: 7, label: ^expected}} = result} =
               execute_tool(args, ConstrainedCard, :lenient)

      if kinds == [] do
        assert {:ok, %{output: strict, output_repair: nil}} =
                 execute_tool(args, ConstrainedCard, :none)

        assert result.output == strict
        assert result.output_repair == nil
      else
        assert result.output_repair == %{kinds: kinds, repair_version: 1}
      end
    end

    aliases = %{"title" => "first", "nombre" => "second"}

    assert {:ok, %{output: %Card{label: nil}, output_repair: nil}} =
             execute_tool(aliases, Card, :lenient)

    assert {:ok,
            %{
              output: %Folder{primary: %Card{label: "first"}, cards: [%Card{label: "second"}]},
              output_repair: %{kinds: [:field_alias]}
            }} =
             execute_tool(
               %{"main" => %{"title" => "first"}, "cards" => [%{"nombre" => "second"}]},
               Folder,
               :lenient
             )

    bad = %{"id" => 7, "ref" => 8}

    assert {:error, %RunError{reason: reason, output_failure: failure}} =
             execute_tool(bad, ConstrainedCard, :none)

    assert {:error, %RunError{reason: ^reason, output_failure: ^failure}} =
             execute_tool(bad, ConstrainedCard, :lenient)
  end

  test "request hooks see the stable output object for aliased schemas and prompted unions" do
    for {output, raw, name, module} <- [
          {Card, ~s({"title":"kept"}), nil, Card},
          {[Output.tool(Card, name: "card", description: "A card"), @schema],
           ~s({"card":{"title":"kept"}}), "card", nil}
        ] do
      agent = agent(raw, output, :lenient, capabilities: [ObserveRequestOutput])

      assert {:ok, %{output: %{json_schema: json_schema}}} =
               ExAgent.preview_request(agent, "extract")

      assert {:ok,
              %{
                output: %Card{label: "kept"},
                output_name: ^name,
                output_repair: %{kinds: [:field_alias]}
              }} = ExAgent.run(agent, "extract", deps: self())

      expected = %{json_schema: json_schema, module: module}
      assert_received {:request_output_object, ^expected}
    end
  end

  test "alias declarations validate offered fields and collide only at the same object level" do
    for declaration <- [
          %URI{},
          %{"label" => ["title"]},
          %{other: ["title"]},
          %{label: []},
          %{label: ["title" | :bad]},
          %{label: [" "]},
          %{label: [<<255>>]},
          %{label: [:title]},
          %{label: ["note"]},
          %{label: ["title", "title"]},
          %{label: ["title"], note: ["title"]}
        ] do
      Process.put({Card, :aliases}, declaration)

      assert_raise ArgumentError, ~r/exagent_field_aliases/, fn ->
        agent(~s({}), Folder, :lenient)
      end

      assert {:ok, %{output: %Card{}}} = execute(~s({}), Card, :none)
    end
  end

  test "the policy binds active aliases independently of the announced schema" do
    strict = agent(~s({}), Card, :none)
    first = agent(~s({}), Card, :lenient)
    params = Loop.parameters(first, [])
    assert %{"aliases" => digest, "repair" => "lenient"} = params.output_policy
    assert digest =~ ~r/\A[0-9a-f]{64}\z/

    Process.put({Card, :aliases}, %{label: ["title", "nombre"]})
    assert Loop.parameters(first, []).output_policy == params.output_policy

    Process.put({Card, :aliases}, %{label: ["new_name"]})
    assert changed = Loop.parameters(first, [])
    assert changed.output_policy["aliases"] != digest
    assert changed.output_object.json_schema == params.output_object.json_schema
    assert Loop.parameters(strict, []).output_policy == nil
  end

  test "a prompted union advertises its wrapper and selects the requested overlapping branch" do
    union = [Output.tool(Card, name: "credit-note", description: "A credit"), @schema]
    raw = ~s({"credit-note":{"note":"matches both branches"}})

    for format <- [:json_schema, :compact] do
      agent = agent(raw, union, :none, output_schema_format: format)

      assert {:ok, %{output: %Card{note: "matches both branches"}, output_name: "credit-note"}} =
               ExAgent.run(agent, "extract")

      assert {:ok, %{output: preview, instructions: [instruction]}} =
               ExAgent.preview_request(agent, "extract")

      assert %{
               "type" => "object",
               "properties" => %{
                 "credit-note" => %{"description" => "A credit"},
                 "final_result_json" => @schema
               },
               "minProperties" => 1,
               "maxProperties" => 1,
               "additionalProperties" => false
             } = preview.json_schema

      assert instruction =~ "Choose exactly one branch"
      assert String.ends_with?(instruction, preview.rendered_schema)

      case format do
        :compact ->
          assert preview.rendered_schema =~ ~s("credit-note": {)
          assert preview.rendered_schema =~ "// A credit"
          assert preview.rendered_schema =~ "} |"

        :json_schema ->
          assert Record.canonical(preview.json_schema) == {:ok, preview.rendered_schema}
      end

      assert {:ok,
              %{
                "version" => 2,
                "mode" => "prompted",
                "allow_text" => false,
                "outputs" => [
                  %{"kind" => "ecto", "name" => "credit-note"},
                  %{"kind" => "json_schema", "name" => "final_result_json"}
                ]
              }} = Frame.output_descriptor(Loop.parameters(agent, []))
    end
  end

  test "lenient prompted unions repair the selected branch and require a single named wrapper" do
    union = [Output.tool(Card, name: "card"), @schema]
    note = ~s(dijo "hola" hoy)

    raw =
      "Answer:\n```json\n" <> ~s({"card":{/* one */"title":"#{note}","note":"a\nb",}}) <> "\n```"

    agent = agent(raw, union, :lenient, output_schema_format: :compact)

    assert {:ok,
            %{
              output: %Card{label: ^note, note: "a\nb"},
              output_name: "card",
              output_repair: %{kinds: kinds}
            }} =
             ExAgent.run(agent, "extract")

    assert kinds == [
             :markdown_fence,
             :surrounding_text,
             :comments,
             :trailing_comma,
             :unescaped_control_chars,
             :unescaped_quotes,
             :field_alias
           ]

    assert {:ok, %{"policy" => %{"aliases" => _, "repair_version" => 1, "render_version" => 1}}} =
             Frame.output_descriptor(Loop.parameters(agent, []))

    for raw <- [
          ~s({"note":"no wrapper"}),
          ~s({"card":null}),
          ~s({"card":{},"final_result_json":{}}),
          ~s({"card":{},"card":{}}),
          ~s({"wrong":{"note":"unknown branch"}})
        ] do
      assert {:error,
              %RunError{reason: {:output_retries_exhausted, error}, output_failure: failure}} =
               execute(raw, union)

      assert failure.schema =~ "card"
      assert failure.schema =~ "final_result_json"

      assert error =~ ~s("card")
      assert error =~ ~s("final_result_json")
    end
  end

  test "prompted unions reject text, output functions, native mode and lossy compact branches" do
    assert_raise ArgumentError, fn -> agent("{}", [Card, :text, Folder], :none) end
    assert_raise ArgumentError, fn -> agent("{}", [Card], :none) end

    fun = Output.function("function", Card, fn value, _ctx -> {:ok, value} end)
    assert_raise ArgumentError, fn -> agent("{}", [Card, fun], :none) end
    assert_raise ArgumentError, fn -> agent("{}", fun, :none) end
    assert_raise ArgumentError, fn -> agent("{}", [Card, Folder], :none, output_mode: :native) end

    lossy = Map.put(@schema, "allOf", [true])

    for branches <- [[Card, lossy], [lossy, Card]] do
      assert_raise ArgumentError, ~r/:output_schema_format.*allOf/, fn ->
        agent("{}", branches, :none, output_schema_format: :compact)
      end
    end
  end

  test "the streaming preview selects as soon as the outer key closes" do
    agent = agent("{}", [Output.tool(Card, name: "card"), @schema], :none)

    state = %Run{
      agent: agent,
      params: Loop.parameters(agent, []),
      on_event: fn event -> send(self(), event) end
    }

    preview = OutputPreview.new(state)
    preview = OutputPreview.text(preview, ~S({"ca), state)
    assert preview.name == nil
    preview = OutputPreview.text(preview, ~S(rd"), state)
    assert preview.name == "card"

    preview = OutputPreview.text(preview, ~S(:{"note":"visible",), state)
    OutputPreview.flush(preview, state)

    assert_received %ExAgent.RunEvent{
      type: :output_partial,
      data: %{output: %Card{note: "visible"}}
    }

    refute_received %ExAgent.RunEvent{type: :output_partial}
  end

  defp key_multiset(data) when is_map(data) do
    data |> Enum.flat_map(fn {key, value} -> [key | key_multiset(value)] end) |> Enum.sort()
  end

  defp key_multiset(data) when is_list(data), do: Enum.flat_map(data, &key_multiset/1)
  defp key_multiset(_), do: []

  defp assert_strict_failure(raw, schema) do
    assert {:error, %RunError{reason: reason, output_failure: failure}} =
             execute(raw, schema, :none)

    assert {:error, %RunError{reason: ^reason, output_failure: ^failure}} = execute(raw, schema)
  end

  defp execute(raw, output \\ @schema, repair \\ :lenient),
    do: ExAgent.run(agent(raw, output, repair), "extract")

  defp execute_tool(args, output, repair) do
    call = %ToolCall{tool_name: "final_result", tool_call_id: "output", args: args}
    ExAgent.run(agent({:tool_calls, [call]}, output, repair, output_mode: :tool), "extract")
  end

  defp agent(raw, output, repair, opts \\ []) do
    [
      model: %TestModel{script: [raw]},
      output: output,
      output_mode: :prompted,
      output_repair: repair,
      output_retries: 0
    ]
    |> Keyword.merge(opts)
    |> ExAgent.new()
  end
end
