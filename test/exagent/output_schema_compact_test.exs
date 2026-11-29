defmodule ExAgent.OutputSchemaCompactTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias ExAgent.{Catalog, Fixture, ModelProfile, OutputSchema, Run}
  alias ExAgent.Continuation.{Frame.Inventory, Record}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.OutputSchema.Compact
  alias ExAgent.Run.{Config, Loop, Output}
  alias ExAgent.TestSupport.StructuredOutputCorpus, as: Corpus

  @schema %{type: "object", properties: %{code: %{type: "integer"}}, required: ["code"]}
  @profile %ModelProfile{supports_tools: true, supports_json_schema_output: true}
  @json ~s({"properties":{"code":{"type":"integer"}},"required":["code"],"type":"object"})
  @json_instruction "Respond only with a JSON object that matches this JSON Schema, " <>
                      "with no text or Markdown fences before or after it:\n\n" <> @json
  @json_retry "Respond only with a JSON object that matches the JSON Schema in the " <>
                "instructions, with no text before or after it."
  @compact_instruction "Respond only with a valid JSON object (double-quoted keys and strings) " <>
                         "matching this schema, with no text or Markdown fences before or after it:\n\n"
  @compact_retry "Respond only with a valid JSON object (double-quoted keys and strings) " <>
                   "matching the schema in the instructions, with no text before or after it."

  # These are the requests and descriptors recorded from v3.0.0.
  for {mode, profile, catalogue, fixture} <- [
        {:prompted, nil, "95e22070d4fb5723e4d3436332491d020f6888bf063ec29451e16b220a456339",
         "036592f90d9c7deca0f79491260de44c0deab48a1a3c391b59e3e0bff8cf8f01"},
        {:native, @profile, "a7951580a163d4210684f01ea1eb85617de1e24f68529ac7380874d849f9fcc5",
         "7ce02975f22385c28441d0a0b20ed5e8b89fa5d0cb867dd832d798421529fa95"}
      ] do
    @tag :tmp_dir
    test "#{mode} default retains the v3.0.0 descriptor and fingerprints", %{tmp_dir: dir} do
      mode = unquote(mode)
      model = %TestModel{script: [~s({"code":17})], profile: unquote(Macro.escape(profile))}
      agent = ExAgent.new(model: model, output: @schema, output_mode: mode)
      params = Loop.parameters(agent, [])

      assert params.output_object == %{
               json_schema: OutputSchema.json_schema(@schema),
               module: nil
             }

      expected =
        ~s({"allow_text":true,"mode":"#{mode}","object":{"json_schema":#{@json}},) <>
          ~s("representation":"json_schema","tools":[]})

      assert {:ok, descriptor} = Inventory.output_descriptor(params)
      assert Record.canonical(descriptor) == {:ok, expected}
      assert params.output_policy == nil

      repaired = Loop.parameters(%{agent | output_repair: :lenient}, [])
      assert {:ok, repaired_descriptor} = Inventory.output_descriptor(repaired)

      assert repaired_descriptor ==
               Map.put(descriptor, "policy", %{
                 "version" => 1,
                 "repair" => "lenient",
                 "repair_version" => 1
               })

      assert {:ok, %{"id" => "f6-golden", "version" => unquote(catalogue)}} =
               Catalog.fingerprint(
                 id: "f6-golden",
                 agent: agent,
                 policy: %{"id" => "policy", "version" => "1"},
                 model_ref: %{"id" => "model", "version" => "1"},
                 model_codec: %{dump: &Map.from_struct/1, load: &Map.merge/2}
               )

      path = Path.join(dir, "fingerprint.json")
      assert {:ok, recording} = Fixture.open(path, mode: :record)
      assert {:ok, _} = ExAgent.run(agent, "Extract code", fixture: recording)
      assert {:ok, %{recorded: 1}} = Fixture.close(recording)
      fingerprint = unquote(fixture)

      assert %{"attempts" => [%{"interactions" => [%{"fingerprint" => ^fingerprint}]}]} =
               path |> File.read!() |> Jason.decode!()

      assert {:ok, replay} = Fixture.open(path)

      assert {:ok, %{output: %{"code" => 17}, output_repair: nil}} =
               ExAgent.run(%{agent | output_repair: :lenient}, "Extract code", fixture: replay)

      assert {:ok, %{hits: 1}} = Fixture.close(replay)
    end
  end

  test "the prompted format controls the actual instruction and corrective retry" do
    owner = self()

    capture = fn messages, _ ->
      send(owner, {:instruction, hd(messages).parts})
      "bad response"
    end

    for {format, instruction, retry} <- [
          {:json_schema, @json_instruction, @json_retry},
          {:compact, @compact_instruction <> "{\n  code: integer,\n}", @compact_retry}
        ] do
      agent =
        ExAgent.new(
          model: %TestModel{script: [capture]},
          output: @schema,
          output_mode: :prompted,
          output_schema_format: format,
          output_retries: 0
        )

      params = Loop.parameters(agent, [])
      strict = Loop.parameters(%{agent | output_schema_format: :json_schema}, [])
      assert %{params | output_policy: nil} == strict

      assert params.output_policy ==
               if(format == :compact,
                 do: %{"version" => 1, "schema_format" => "compact", "render_version" => 1}
               )

      assert [%Part.System{content: ^instruction}] =
               Output.prompted_instructions(%Run{agent: agent, params: params})

      assert {:error, %{reason: {:output_retries_exhausted, ^retry}, partial: result}} =
               ExAgent.run(agent, "Extract code")

      assert_received {:instruction, [%Part.System{content: ^instruction}, %Part.User{}]}
      assert [%Part.User{content: "Extract code"}] = hd(result.messages).parts
      assert [%Part.Retry{content: ^retry}] = List.last(result.messages).parts
    end
  end

  test "compact prompting and lenient finalization compose" do
    agent =
      ExAgent.new(
        model: %TestModel{script: [~s(Here is the code: {"code":"17",})]},
        output: @schema,
        output_mode: :prompted,
        output_schema_format: :compact,
        output_repair: :lenient
      )

    assert {:ok,
            %{
              output: %{"code" => 17},
              output_repair: %{kinds: [:surrounding_text, :trailing_comma, :string_to_integer]}
            }} = ExAgent.run(agent, "Extract code")
  end

  test "the compact renderings of the three benchmark schemas are pinned" do
    assert Compact.render_version() == 1

    assert render(Corpus.SmallBenchmark) ==
             """
             {
               category: "low" | "medium" | "high",
               score: integer, // >= 0, <= 100
               summary?: string | null,
               title: string,
             }
             """
             |> String.trim_trailing()

    assert render(Corpus.InvoiceDraftBenchmark) ==
             """
             {
               currency: "eur" | "usd" | "gbp",
               document_number: string,
               due_date?: string | null, // format: date
               issue_date: string, // format: date
               lines?: {
                 amount: number, // >= 0
                 description: string,
               }[],
               notes?: string | null,
               payment_method?: "transfer" | "card" | "direct_debit" | "cash" | null,
               reference?: string | null,
               supplier_name: string,
               supplier_tax_id?: string | null,
               tax_base: number, // >= 0
               total_amount: number, // >= 0
               vat_amount?: number | null,
               vat_rate: 0 | 4 | 10 | 21,
               withholding_amount?: number | null,
               withholding_rate?: integer | null,
             }
             """
             |> String.trim_trailing()

    assert render(Corpus.NestedOrderBenchmark) ==
             """
             {
               created_at?: string | null, // format: date-time
               items?: {
                 amount: number, // >= 0
                 description: string,
               }[],
               order_id: string,
               priority: "standard" | "express" | "critical",
               recipient: {
                 address: {
                   city: string,
                   country: string,
                   postal_code?: string | null,
                   street?: string | null,
                 },
                 identifier?: string | null,
                 name: string,
                 role: "issuer" | "recipient" | "broker",
               },
               sender: {
                 address: {
                   city: string,
                   country: string,
                   postal_code?: string | null,
                   street?: string | null,
                 },
                 identifier?: string | null,
                 name: string,
                 role: "issuer" | "recipient" | "broker",
               },
             }
             """
             |> String.trim_trailing()
  end

  test "array unions, literals, exclusions, constraints, and quoted names render safely" do
    schema = %{
      "type" => "object",
      "required" => ["9-bad key", "numbers"],
      "properties" => %{
        "9-bad key" => %{
          "type" => ["string", "null"],
          "description" => "  Visible\n  words\t only ",
          "format" => "slug",
          "pattern" => ~S(^[a-z]+\d$),
          "not" => %{"enum" => ["a\"b", "c"]},
          "minLength" => 1,
          "maxLength" => 10
        },
        "empty" => %{"type" => "object", "properties" => %{}},
        "codes" => %{
          "type" => "array",
          "items" => %{"enum" => ["a", "b"]},
          "minItems" => 2,
          "maxItems" => 4
        },
        "const\nkey" => %{"const" => "quoted:\n\""},
        "numbers" => %{
          "type" => "number",
          "minimum" => 0,
          "exclusiveMinimum" => 1,
          "maximum" => 10,
          "exclusiveMaximum" => 9,
          "multipleOf" => 0.5
        },
        "scores" => %{
          "type" => "object",
          "additionalProperties" => %{"type" => ["null", "integer"]}
        }
      }
    }

    expected = ~S"""
    {
      "9-bad key": string | null, // Visible words only, format: slug, minLength: 1, maxLength: 10, not: "a\"b" | "c", pattern: "^[a-z]+\\d$"
      codes?: ("a" | "b")[], // minItems: 2, maxItems: 4
      "const\nkey"?: "quoted:\n\"",
      empty?: Record<string, unknown>,
      numbers: number, // >= 0, > 1, <= 10, < 9, multipleOf: 0.5
      scores?: Record<string, integer | null>,
    }
    """

    assert Compact.render(schema) == {String.trim_trailing(expected), []}
  end

  test "losses are sorted JSON pointers to schema keywords at all depths" do
    node = %{
      "$ref" => "#",
      "allOf" => [%{"if" => true, "then" => true, "else" => true}],
      "anyOf" => [%{"oneOf" => [true]}, %{"type" => "null"}],
      "dependentSchemas" => %{"switch" => %{"contains" => true}},
      "patternProperties" => %{"." => %{"prefixItems" => [true]}}
    }

    schema = %{
      "type" => "object",
      "properties" => %{
        "a~/b" => %{"type" => "array", "items" => node},
        "$ref" => %{"const" => %{"allOf" => []}}
      }
    }

    assert {text, paths} = Compact.render(schema)
    assert text =~ ~s("a~/b"?: unknown[],)
    assert text =~ ~s("$ref"?: {"allOf":[]},)

    assert paths ==
             Enum.map(
               ~w($ref allOf allOf/0/else allOf/0/if allOf/0/then anyOf/0/oneOf
                  dependentSchemas dependentSchemas/switch/contains patternProperties
                  patternProperties/./prefixItems),
               &("/properties/a~0~1b/items/" <> &1)
             )
  end

  test "compact rejects draft-7 tuple keywords at the definition boundary" do
    pair = %{
      "type" => "array",
      "items" => [%{"type" => "integer"}, %{"type" => "string"}]
    }

    for {rule, paths} <- [
          {pair, ["/properties/pair/items"]},
          {Map.put(pair, "additionalItems", false),
           ["/properties/pair/additionalItems", "/properties/pair/items"]}
        ] do
      schema = %{
        "$schema" => "http://json-schema.org/draft-07/schema#",
        "type" => "object",
        "properties" => %{"pair" => rule}
      }

      assert Compact.render(schema) == {"{\n  pair?: unknown,\n}", paths}

      opts = [model: %TestModel{}, output: schema, output_mode: :prompted]
      agent = ExAgent.new(opts)
      diagnostic = Regex.compile!(Regex.escape(Enum.join(paths, ", ")))

      assert_raise ArgumentError, diagnostic, fn ->
        ExAgent.new([{:output_schema_format, :compact} | opts])
      end

      assert_raise ArgumentError, diagnostic, fn ->
        Config.definition!(%{agent | output_schema_format: :compact})
      end
    end
  end

  test "an empty closed object renders as an empty object" do
    closed = %{"type" => "object", "additionalProperties" => false}

    assert Compact.render(closed) == {"{}", []}
    assert Compact.render(Map.put(closed, "properties", %{})) == {"{}", []}
  end

  test "both definition boundaries reject invalid options and lossy compact schemas" do
    owner = self()
    model = %TestModel{profile: @profile, script: [fn -> send(owner, :dispatched) end]}

    for {key, value, output, mode} <- [
          {:output_repair, :soft, @schema, :prompted},
          {:output_repair, :lenient, :text, :tool},
          {:output_repair, :lenient, [:text], :tool},
          {:output_repair, :lenient, :text, :native},
          {:output_schema_format, :short, @schema, :prompted},
          {:output_schema_format, :compact, @schema, :tool},
          {:output_schema_format, :compact, @schema, :native},
          {:output_schema_format, :compact, :text, :prompted}
        ] do
      opts = [model: model, output: output, output_mode: mode]
      diagnostic = Regex.compile!(Atom.to_string(key))
      assert_raise ArgumentError, diagnostic, fn -> ExAgent.new([{key, value} | opts]) end

      agent = Map.put(%ExAgent{model: model, output: output, output_mode: mode}, key, value)
      assert_raise ArgumentError, diagnostic, fn -> Config.definition!(agent) end
      assert_raise ArgumentError, diagnostic, fn -> ExAgent.run(agent, "before IO") end
    end

    for {key, rule} <- [
          {"$ref", "#/$defs/count"},
          {"oneOf", [%{"type" => "integer"}, %{"type" => "string"}]},
          {"allOf", [%{"type" => "integer"}]}
        ] do
      schema = %{
        "$defs" => %{"count" => %{"type" => "integer"}},
        "type" => "object",
        "properties" => %{"code" => %{key => rule}}
      }

      opts = [model: model, output: schema, output_mode: :prompted]
      diagnostic = Regex.compile!(Regex.escape("/properties/code/" <> key))

      assert_raise ArgumentError, diagnostic, fn ->
        ExAgent.new([{:output_schema_format, :compact} | opts])
      end

      agent = %{ExAgent.new(opts) | output_schema_format: :compact}
      assert_raise ArgumentError, diagnostic, fn -> Config.definition!(agent) end
      assert_raise ArgumentError, diagnostic, fn -> ExAgent.run(agent, "before IO") end
    end

    refute_received :dispatched
  end

  property "compact rendering is total and deterministic on recursive schema terms" do
    leaf =
      one_of([
        boolean(),
        integer(),
        string(:printable, max_length: 12),
        member_of(["object", "string", "array", "null", nil, :invalid, <<255>>, self()])
      ])

    keys =
      member_of([
        "code",
        "a/b",
        "$ref",
        "allOf",
        "type",
        "properties",
        "description",
        "anyOf",
        "enum",
        "const",
        "items",
        "required",
        "additionalProperties",
        "pattern"
      ])

    schema =
      tree(leaf, fn child ->
        one_of([
          list_of(child, max_length: 4),
          map_of(keys, child, max_length: 5),
          fixed_map(%{
            "type" => constant("object"),
            "properties" => map_of(keys, child, max_length: 5)
          })
        ])
      end)

    check all(value <- schema, max_runs: 100) do
      assert {text, paths} = Compact.render(value)
      assert is_binary(text) and String.valid?(text)
      assert paths == Enum.sort(Enum.uniq(paths))
      assert Enum.all?(paths, &String.starts_with?(&1, "/"))
      assert Compact.render(value) == {text, paths}
    end
  end

  defp render(module) do
    assert {text, []} = module |> OutputSchema.json_schema() |> Compact.render()
    text
  end
end
