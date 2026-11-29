defmodule ExAgent.OutputSchema.BuilderTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.OutputSchema.Builder

  test "field options produce a normalized schema and replacements update required" do
    empty = Builder.new()
    assert Builder.build!(empty) == %{"type" => "object", "properties" => %{}, "required" => []}

    builder =
      empty
      |> Builder.put_field(:vendor, :string,
        required: true,
        description: "Registered name",
        format: "hostname",
        min_length: 1,
        max_length: 40,
        pattern: "^[a-z]",
        enum: ["shop"],
        not_enum: ["warehouse"]
      )
      |> Builder.put_field("amount", :number, nullable: false, minimum: 0, maximum: 20.5)
      |> Builder.put_field(:codes, {:array, :integer}, min_items: 1, max_items: 3)

    assert {:ok, schema} = Builder.build(builder)

    assert schema["properties"] == %{
             "vendor" => %{
               "type" => "string",
               "description" => "Registered name",
               "format" => "hostname",
               "minLength" => 1,
               "maxLength" => 40,
               "pattern" => "^[a-z]",
               "enum" => ["shop"],
               "not" => %{"enum" => ["warehouse"]}
             },
             "amount" => %{"type" => "number", "minimum" => 0, "maximum" => 20.5},
             "codes" => %{
               "anyOf" => [
                 %{
                   "type" => "array",
                   "items" => %{"type" => "integer"},
                   "minItems" => 1,
                   "maxItems" => 3
                 },
                 %{"type" => "null"}
               ]
             }
           }

    assert schema["required"] == ["vendor"]

    changed =
      builder
      |> Builder.put_field("vendor", :string, description: "May be omitted")
      |> Builder.put_field(:amount, :integer, required: true, nullable: true)
      |> Builder.drop_field("codes")
      |> Builder.build!()

    assert changed["required"] == ["amount"]
    assert changed["properties"]["vendor"]["description"] == "May be omitted"

    assert changed["properties"]["amount"]["anyOf"] == [
             %{"type" => "integer"},
             %{"type" => "null"}
           ]

    refute Map.has_key?(changed["properties"], "codes")

    dropped = builder |> Builder.drop_field(:vendor) |> Builder.build!()
    assert dropped["required"] == []
    assert Builder.build!(builder) == schema
    assert Builder.build!(empty)["properties"] == %{}
  end

  test "enum and description paths cross nullable arrays and preserve siblings" do
    null = %{"type" => "null", "description" => "Classification not supplied"}

    base = %{
      type: "object",
      required: ["lines"],
      additionalProperties: false,
      properties: %{
        lines: %{
          anyOf: [
            null,
            %{
              type: "array",
              items: %{
                type: "object",
                required: ["category"],
                properties: %{
                  category: %{anyOf: [%{type: "string", enum: ["old"]}, null]},
                  count: %{type: "number"}
                }
              }
            }
          ]
        }
      }
    }

    schema =
      base
      |> Builder.from_schema()
      |> Builder.put_enum([:lines, "category"], ["office"])
      |> Builder.add_enum_values(["lines", :category], ["hardware", "office", "travel", "travel"])
      |> Builder.put_description([:lines, :category], "Classification")
      |> Builder.put_enum([:lines, :count], [1.0, 1, 2])
      |> Builder.add_enum_values([:lines, :count], [2.0, 3])
      |> Builder.build!()

    assert [^null, %{"items" => item}] = schema["properties"]["lines"]["anyOf"]
    assert item["required"] == ["category"]
    assert schema["additionalProperties"] == false

    assert item["properties"] == %{
             "category" => %{
               "anyOf" => [
                 %{"type" => "string", "enum" => ["office", "hardware", "travel"]},
                 null
               ],
               "description" => "Classification"
             },
             "count" => %{"type" => "number", "enum" => [1.0, 2, 3]}
           }

    assert {:ok, _} =
             ExAgent.OutputSchema.validate(schema, %{
               "lines" => [%{"category" => nil, "count" => 1}, %{"category" => "travel"}]
             })
  end

  test "invalid definitions, paths and options fail at their boundary" do
    builder = Builder.new() |> Builder.put_field(:note, :string)

    for schema <- [
          :string,
          %{type: "array"},
          %{type: "object", properties: []},
          %{type: "object", properties: %{bad: %{"type" => "invalid"}}},
          %{type: "object", properties: %{"bad" => %{"$ref" => "#/$defs/missing"}}}
        ] do
      assert_raise ArgumentError, fn -> Builder.from_schema(schema) end
    end

    for name <- ["", nil, <<255>>, 1] do
      assert_raise ArgumentError, fn -> Builder.put_field(builder, name, :string) end
    end

    for options <- [
          [min_length: -1],
          [required: :yes],
          [nullable: nil],
          [pattern: <<255>>],
          [minimum: "0"],
          [maximum: nil],
          [description: "\n "],
          [enum: []],
          [enum: [[:nested]]],
          [not_enum: [:a]],
          [max_items: 1.5],
          [unknown: true],
          [required: true, required: false]
        ] do
      assert_raise ArgumentError, fn -> Builder.put_field(builder, :note, :string, options) end
    end

    assert_raise ArgumentError, fn -> Builder.put_field(builder, :note, :unsupported) end

    assert_raise ArgumentError, ~r/unknown .*field path/, fn ->
      Builder.drop_field(builder, :other)
    end

    for path <- [[], [:note, :nested], ["missing"], [:note | :bad]] do
      assert_raise ArgumentError, fn -> Builder.add_enum_values(builder, path, ["x"]) end
    end

    for value <- [nil, [], [%{}], [<<255>>], ["x" | :bad]] do
      assert_raise ArgumentError, fn -> Builder.put_enum(builder, :note, value) end
    end

    assert_raise ArgumentError, fn -> Builder.put_description(builder, :note, "  \t") end
  end

  test "enum edits reject incompatible declared types at the edit boundary" do
    for {type, valid, invalid} <- [
          {:string, ["first", "second"], [1, 2]},
          {:integer, [1.0, 1, 2], [2.5]},
          {:number, [1, 2.5], ["2.5"]},
          {:boolean, [true, false], [0, 1]}
        ] do
      assert_raise ArgumentError, ~r/:enum.*declared type/, fn ->
        Builder.put_field(Builder.new(), :x, type, enum: invalid)
      end

      assert_raise ArgumentError, ~r/:not_enum.*declared type/, fn ->
        Builder.put_field(Builder.new(), :x, type, not_enum: invalid)
      end

      builder = Builder.put_field(Builder.new(), :x, type, required: true, not_enum: valid)

      assert_raise ArgumentError, ~r/:enum.*declared type/, fn ->
        Builder.put_enum(builder, :x, invalid)
      end

      assert_raise ArgumentError, ~r/:enum.*declared type/, fn ->
        Builder.add_enum_values(builder, :x, invalid)
      end
    end
  end

  test "enum edits allow nil only for declared or implicit null alternatives" do
    for {type, opts} <- [
          {:string, []},
          {:string, [required: true, nullable: true]},
          {%{"type" => ["string", "null"]}, [required: true]},
          {%{"anyOf" => [%{"type" => "null"}, %{"type" => "string"}]}, [required: true]}
        ] do
      builder = Builder.put_field(Builder.new(), :x, type, opts ++ [enum: ["first", nil]])

      assert %{} =
               Builder.build!(Builder.put_field(builder, :other, type, opts ++ [not_enum: [nil]]))

      schema =
        builder
        |> Builder.put_enum(:x, ["second", nil])
        |> Builder.add_enum_values(:x, [nil, "third"])
        |> Builder.build!()

      assert {:ok, _} = ExAgent.OutputSchema.validate(schema, %{"x" => nil})
      assert {:ok, _} = ExAgent.OutputSchema.validate(schema, %{"x" => "third"})
      assert {:error, _} = ExAgent.OutputSchema.validate(schema, %{"x" => 7})
    end

    for option <- [:enum, :not_enum] do
      assert_raise ArgumentError, ~r/declared type/, fn ->
        Builder.put_field(Builder.new(), :x, :string, [nullable: false] ++ [{option, [nil]}])
      end
    end

    builder = Builder.new() |> Builder.put_field(:x, :string, required: true)
    assert_raise ArgumentError, ~r/declared type/, fn -> Builder.put_enum(builder, :x, [nil]) end

    assert_raise ArgumentError, ~r/declared type/, fn ->
      Builder.add_enum_values(builder, :x, [nil])
    end
  end

  test "build validates every edit with JSV and enforces the 64 KiB limit" do
    builder = Builder.new() |> Builder.put_field(:value, :string, description: "x")
    size = builder |> Builder.build!() |> Jason.encode!() |> byte_size()
    max = 65_536
    exact = Builder.put_description(builder, :value, String.duplicate("x", max - size + 1))
    assert byte_size(Jason.encode!(Builder.build!(exact))) == max

    over = Builder.put_description(builder, :value, String.duplicate("x", max - size + 2))
    assert {:error, [%{keyword: "schema", message: message}]} = Builder.build(over)
    assert message =~ "65536"
    assert_raise ArgumentError, ~r/65536/, fn -> Builder.build!(over) end

    invalid = Builder.put_field(builder, :value, %{"type" => "unsupported"})
    assert {:error, [_ | _]} = Builder.build(invalid)
    assert_raise ArgumentError, fn -> Builder.build!(invalid) end
  end

  test "built maps finalize through tool, native and compact lenient prompted modes" do
    schema =
      Builder.new()
      |> Builder.put_field(:amount, :integer, required: true, minimum: 1)
      |> Builder.put_field(:status, :string, enum: ["ready"], description: "Receipt state")
      |> Builder.build!()

    attrs = %{"amount" => 17, "status" => "ready"}
    tool = %ToolCall{tool_name: "final_result", tool_call_id: "final", args: attrs}
    profile = %ExAgent.ModelProfile{supports_tools: true, supports_json_schema_output: true}

    for {mode, response, opts} <- [
          {:tool, {:tool_calls, [tool]}, []},
          {:native, Jason.encode!(attrs), []},
          {:prompted, ~s(Answer {"amount":"17","status":"READY",}),
           [output_schema_format: :compact, output_repair: :lenient]}
        ] do
      agent =
        ExAgent.new(
          [
            model: %TestModel{script: [response], profile: profile},
            output: schema,
            output_mode: mode
          ] ++
            opts
        )

      assert {:ok, %{output: ^attrs, output_mode: ^mode} = result} = ExAgent.run(agent, "extract")

      if mode == :prompted do
        assert result.output_repair.kinds == [
                 :surrounding_text,
                 :trailing_comma,
                 :string_to_integer,
                 :enum_normalization
               ]

        assert {:ok, %{output: %{rendered_schema: compact}}} =
                 ExAgent.preview_request(agent, "extract")

        assert compact =~ "Receipt state"
      end
    end
  end
end
