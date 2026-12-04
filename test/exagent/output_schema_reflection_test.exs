defmodule ExAgent.OutputSchemaReflectionTest do
  use ExUnit.Case, async: true

  alias ExAgent.{OutputSchema, Tool}

  defmodule Publication do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:phase, Ecto.Enum, values: [:queued, :ready, :draft, :sent])
      field(:bucket, :string)
      field(:optional_code, :string)
    end

    def changeset(s, attrs) do
      s
      |> cast(attrs, [:phase, :bucket, :optional_code])
      |> validate_required([:phase, :bucket])
      |> validate_inclusion(:phase, [:draft, :ready, :queued, :unknown])
      |> validate_inclusion(:phase, [:queued, :ready, :unknown, :sent])
      |> validate_exclusion(:bucket, ["private", "test"])
      |> validate_exclusion(:bucket, ["test", "archived"])
      |> validate_inclusion(:optional_code, ["a"])
      |> validate_inclusion(:optional_code, ["b"])
    end
  end

  test "composed changesets intersect allowed values and accumulate excluded values" do
    properties = OutputSchema.json_schema(Publication).properties
    assert properties["phase"].enum == ["ready", "queued"]
    assert properties["bucket"].not.enum == ["private", "test", "archived"]
    assert properties["optional_code"].anyOf == [%{type: "string", enum: []}, %{type: "null"}]

    for {phase, bucket, code, allowed?} <- [
          {"ready", "public", nil, true},
          {"queued", "live", nil, true},
          {"draft", "live", nil, false},
          {"sent", "live", nil, false},
          {"unknown", "live", nil, false},
          {"ready", "private", nil, false},
          {"ready", "archived", nil, false},
          {"ready", "test", nil, false},
          {"ready", "live", "a", false},
          {"ready", "live", "b", false}
        ] do
      assert_agreement(
        Publication,
        %{"phase" => phase, "bucket" => bucket, "optional_code" => code},
        allowed?
      )
    end
  end

  defmodule Selection do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:labels, {:array, :string})
      field(:states, {:array, Ecto.Enum}, values: [pending: 0, ready: 1, done: 2])
      field(:amounts, {:array, :decimal})
      field(:numbers, {:array, :integer})
    end

    def changeset(source, attrs) do
      source
      |> cast(attrs, [:labels, :states, :amounts, :numbers])
      |> validate_required([:labels, :states, :amounts, :numbers])
      |> validate_subset(:labels, ["ready", "later", "hidden"])
      |> validate_subset(:labels, ["later", "ready"])
      |> validate_subset(:states, [:ready, :done])
      |> validate_subset(:amounts, [Decimal.new("0.1")])
      |> validate_subset(:numbers, 1..5)
    end
  end

  test "finite subset validators describe array items and preserve mapped enum values" do
    props = OutputSchema.json_schema(Selection).properties
    assert props["labels"].items == %{type: "string", enum: ["ready", "later"]}
    assert props["states"].items == %{type: "integer", enum: [1, 2]}
    assert props["amounts"].items == %{type: "number"}
    assert props["numbers"].items == %{type: "integer"}

    attrs = %{
      "labels" => ["ready", "ready"],
      "states" => [1],
      "amounts" => [0.1],
      "numbers" => [3]
    }

    assert_agreement(Selection, attrs, true)
    assert_agreement(Selection, %{attrs | "labels" => ["other"]}, false)
    assert_agreement(Selection, %{attrs | "states" => [0]}, false)
    assert {:error, _} = OutputSchema.validate(Selection, %{attrs | "amounts" => [0.2]})
  end

  defmodule AmountChoices do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:amount, :decimal)
      field(:rate, :decimal)
      field(:choice, :map)
      field(:pair, {:array, :integer})
    end

    def changeset(source, attrs) do
      source
      |> cast(attrs, [:amount, :rate, :choice, :pair])
      |> validate_required([:amount, :rate, :choice, :pair])
      |> validate_number(:amount, greater_than_or_equal_to: 0)
      |> validate_inclusion(:amount, [0, Decimal.new("0.10")])
      |> validate_exclusion(:rate, [Decimal.new("0.15")])
      |> validate_inclusion(:choice, [%{"id" => 1}])
      |> validate_inclusion(:pair, [[1, 2]])
    end
  end

  test "non-JSON choices stay in the changeset while JSON objects and arrays remain visible" do
    schema = OutputSchema.json_schema(AmountChoices)
    assert schema.properties["amount"] == %{type: "number", minimum: 0}
    assert schema.properties["rate"] == %{type: "number"}
    assert schema.properties["choice"].enum == [%{"id" => 1}]
    assert schema.properties["pair"].enum == [[1, 2]]
    assert {:ok, tool} = Tool.prepare(Tool.new(parameters_json_schema: schema))
    data = %{"amount" => 0.1, "rate" => 0.2, "choice" => %{"id" => 1}, "pair" => [1, 2]}
    assert {:ok, _} = Tool.validate_args(tool, data)
    assert {:ok, _} = OutputSchema.validate(AmountChoices, data)
    assert {:error, _} = OutputSchema.validate(AmountChoices, %{data | "rate" => 0.15})
  end

  defmodule IdentifierBatch do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:record_id, :id)
      field(:record_ids, {:array, :id})
      field(:groups, {:array, {:array, :id}})
      field(:tag, :binary_id)
      field(:tags, {:array, :binary_id})
      field(:chunk, :binary)
      field(:chunks, {:array, :binary})
    end
  end

  test "ID and binary fields publish the same scalar types at every array depth" do
    integer = %{type: "integer"}
    string = %{type: "string"}

    assert OutputSchema.json_schema(IdentifierBatch).properties == %{
             "record_id" => integer,
             "record_ids" => %{type: "array", items: integer},
             "groups" => %{type: "array", items: %{type: "array", items: integer}},
             "tag" => string,
             "tags" => %{type: "array", items: string},
             "chunk" => string,
             "chunks" => %{type: "array", items: string}
           }
  end

  test "identifier arrays enforce their wire types while direct Ecto casting accepts text IDs" do
    tool = Tool.new(parameters_json_schema: OutputSchema.json_schema(IdentifierBatch))

    attrs = %{
      "record_id" => 7,
      "record_ids" => [7],
      "groups" => [[7]],
      "tag" => "blue",
      "tags" => ["blue"],
      "chunk" => "ñ",
      "chunks" => ["ñ"]
    }

    assert {:ok, ^attrs} = Tool.validate_args(tool, attrs)

    for {field, invalid} <- [
          {"record_ids", [%{"id" => 7}]},
          {"record_ids", ["7"]},
          {"record_ids", [nil]},
          {"tags", [42]},
          {"chunks", [false]}
        ] do
      assert {:error, _} = Tool.validate_args(tool, Map.put(attrs, field, invalid))
    end

    assert {:ok, %IdentifierBatch{record_ids: [7]}} =
             OutputSchema.validate(IdentifierBatch, %{attrs | "record_ids" => ["7"]})
  end

  defmodule Measurements do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:labels, {:map, :string})
      field(:extra, {:map, :any})
      field(:samples, {:array, {:map, :integer}})
    end
  end

  test "typed maps publish their value schemas at the field and array-item levels" do
    assert OutputSchema.json_schema(Measurements).properties == %{
             "labels" => %{
               type: "object",
               additionalProperties: %{anyOf: [%{type: "string"}, %{type: "null"}]}
             },
             "extra" => %{type: "object"},
             "samples" => %{
               type: "array",
               items: %{
                 type: "object",
                 additionalProperties: %{anyOf: [%{type: "integer"}, %{type: "null"}]}
               }
             }
           }
  end

  test "typed maps validate dynamic keys and allow null values" do
    schema = OutputSchema.json_schema(Measurements)
    {:ok, tool} = Tool.prepare(Tool.new(parameters_json_schema: schema))

    valid = %{
      "labels" => %{"sensor/1" => "north", "sensor/2" => nil},
      "extra" => %{"flags" => [true, nil]},
      "samples" => [%{"sensor/1" => 7, "sensor/2" => nil}]
    }

    assert {:ok, ^valid} = Tool.validate_args(tool, valid)
    assert {:ok, %Measurements{}} = OutputSchema.validate(Measurements, valid)

    for {field, value} <- [
          {"labels", "north"},
          {"labels", %{"sensor/1" => true}},
          {"extra", []},
          {"samples", [3]},
          {"samples", [%{"sensor/1" => true}]}
        ] do
      attrs = Map.put(valid, field, value)
      assert {:error, _} = Tool.validate_args(tool, attrs)
      assert {:error, _} = OutputSchema.validate(Measurements, attrs)
    end

    numeric_text = %{valid | "samples" => [%{"sensor/1" => "7"}]}
    assert {:error, _} = Tool.validate_args(tool, numeric_text)

    assert {:ok, %Measurements{samples: [%{"sensor/1" => 7}]}} =
             OutputSchema.validate(Measurements, numeric_text)
  end

  defmodule UUIDBatch do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:ref, Ecto.UUID)
      field(:related, {:array, Ecto.UUID})
      field(:external, :binary_id)
    end
  end

  test "UUID fields and array items advertise the UUID format" do
    uuid = %{type: "string", format: "uuid"}

    assert OutputSchema.json_schema(UUIDBatch).properties == %{
             "ref" => uuid,
             "related" => %{type: "array", items: uuid},
             "external" => %{type: "string"}
           }
  end

  test "UUID output casting normalizes hexadecimal case and rejects invalid values" do
    uuid = "601d74e4-a8d3-4b6e-8365-eddb4c893327"
    attrs = %{"ref" => uuid, "related" => [uuid], "external" => "job-7"}

    for ref <- [uuid, String.upcase(uuid)] do
      assert {:ok, %UUIDBatch{ref: ^uuid, related: [^uuid]}} =
               OutputSchema.validate(UUIDBatch, %{attrs | "ref" => ref, "related" => [ref]})
    end

    for ref <- [42, "job-7"] do
      assert {:error, _} = OutputSchema.validate(UUIDBatch, %{attrs | "ref" => ref})
    end
  end

  defmodule Grid do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:rows, {:array, {:array, :integer}})
      field(:records, {:array, :map})
    end
  end

  test "nested arrays describe each level and arrays of maps require object elements" do
    schema = OutputSchema.json_schema(Grid)

    assert schema.properties == %{
             "rows" => %{type: "array", items: %{type: "array", items: %{type: "integer"}}},
             "records" => %{type: "array", items: %{type: "object"}}
           }

    for rows <- [[], [[]], [[1, 2]]], records <- [[], [%{}], [%{"labels" => ["a"]}]] do
      assert_agreement(Grid, %{"rows" => rows, "records" => records}, true)
    end

    for {rows, records} <- [{[1, 2], []}, {[["x"]], []}, {[[1]], [2]}] do
      assert_agreement(Grid, %{"rows" => rows, "records" => records}, false)
    end
  end

  test "the output tool offers enough structure to return a typed grid in one request" do
    model = %ExAgent.Models.Test{
      script: [
        fn _, params ->
          [tool] = params.output_tools

          %{
            "rows" => %{items: %{items: %{type: "integer"}}},
            "records" => %{items: %{type: "object"}}
          } =
            tool.parameters_json_schema.properties

          args = %{"rows" => [[1, 2], [3]], "records" => [%{"source" => "table"}]}
          {:tool_calls, [%ExAgent.Message.Part.ToolCall{tool_name: "final_result", args: args}]}
        end
      ]
    }

    assert {:ok,
            %{
              request_count: 1,
              output: %Grid{rows: [[1, 2], [3]], records: [%{"source" => "table"}]}
            }} =
             ExAgent.run(ExAgent.new(model: model, output: Grid), "Return the grid")
  end

  defmodule Schedule do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:day, :date)
      field(:starts_at, :utc_datetime)
      field(:recorded_at, :utc_datetime_usec)
      field(:local_start, :naive_datetime)
      field(:local_end, :naive_datetime_usec)
      field(:opens, :time)
      field(:closes, :time_usec)
      field(:holidays, {:array, :date})
    end
  end

  test "dates and UTC instants advertise standard formats and local times accept unzoned strings" do
    date = %{type: "string", format: "date"}
    instant = %{type: "string", format: "date-time"}
    local = %{type: "string"}

    assert OutputSchema.json_schema(Schedule).properties == %{
             "day" => date,
             "starts_at" => instant,
             "recorded_at" => instant,
             "local_start" => local,
             "local_end" => local,
             "opens" => local,
             "closes" => local,
             "holidays" => %{type: "array", items: date}
           }
  end

  test "a schedule returned through the output tool retains its temporal types and precision" do
    args = %{
      "day" => "2026-11-19",
      "starts_at" => "2026-11-19T09:00:00+01:00",
      "recorded_at" => "2026-11-19T08:00:00.123456Z",
      "local_start" => "2026-11-19T09:00:00",
      "local_end" => "2026-11-19T17:00:00.654321",
      "opens" => "09:00:00",
      "closes" => "17:00:00.654321",
      "holidays" => ["2026-12-25"]
    }

    call = %ExAgent.Message.Part.ToolCall{tool_name: "final_result", args: args}
    model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}]}
    agent = ExAgent.new(model: model, output: Schedule)

    assert {:ok, %{output: schedule, request_count: 1}} =
             ExAgent.run(agent, "Return the schedule")

    assert schedule == %Schedule{
             day: ~D[2026-11-19],
             starts_at: ~U[2026-11-19 08:00:00Z],
             recorded_at: ~U[2026-11-19 08:00:00.123456Z],
             local_start: ~N[2026-11-19 09:00:00],
             local_end: ~N[2026-11-19 17:00:00.654321],
             opens: ~T[09:00:00],
             closes: ~T[17:00:00.654321],
             holidays: [~D[2026-12-25]]
           }
  end

  defmodule NumberBounds do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:score, :integer)
      field(:reversed, :integer)
      field(:amount, :decimal)
    end

    def changeset(s, attrs) do
      s
      |> cast(attrs, [:score, :reversed, :amount])
      |> validate_required([:score, :reversed, :amount])
      |> validate_number(:score, greater_than_or_equal_to: 0)
      |> validate_number(:score, greater_than_or_equal_to: 80)
      |> validate_number(:score, greater_than: 0)
      |> validate_number(:reversed, greater_than_or_equal_to: 80)
      |> validate_number(:reversed, greater_than_or_equal_to: 0)
      |> validate_number(:amount, greater_than: Decimal.new("0.10"))
    end
  end

  test "chained numeric bounds retain the strictest value for each keyword" do
    properties = OutputSchema.json_schema(NumberBounds).properties
    assert properties["score"] == %{type: "integer", minimum: 80, exclusiveMinimum: 0}
    assert properties["reversed"] == %{type: "integer", minimum: 80}
  end

  defmodule Calibration do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:offset, :float)
    end

    def changeset(source, attrs) do
      source
      |> cast(attrs, [:offset])
      |> validate_number(:offset, not_equal_to: 0)
      |> validate_exclusion(:offset, [2.5])
    end
  end

  test "numeric inequality and excluded choices share one constraint on an optional field" do
    assert OutputSchema.json_schema(Calibration).properties["offset"] == %{
             anyOf: [%{type: "number", not: %{enum: [0, 2.5]}}, %{type: "null"}]
           }

    assert_agreement(Calibration, %{}, true)

    for {offset, allowed?} <- [
          {nil, true},
          {-1.5, true},
          {1.0, true},
          {0, false},
          {0.0, false},
          {2.5, false}
        ] do
      assert_agreement(Calibration, %{"offset" => offset}, allowed?)
    end
  end

  test "a decimal bound stays local to the changeset and the schema can be prepared" do
    schema = OutputSchema.json_schema(NumberBounds)
    assert schema.properties["amount"] == %{type: "number"}
    assert {:ok, _} = Tool.prepare(Tool.new(parameters_json_schema: schema))

    fields = %{"score" => 80, "reversed" => 80, "amount" => 0.05}

    assert {:error, [%{field: :amount, type: :number, message: "must be greater than 0.10"}]} =
             OutputSchema.validate(NumberBounds, fields)

    assert {:ok, %NumberBounds{}} =
             OutputSchema.validate(NumberBounds, %{fields | "amount" => 0.2})
  end

  defmodule ApprovedCode do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:code, :string)
    end

    def changeset(s, attrs) do
      s
      |> cast(attrs, [:code])
      |> validate_required([:code])
      |> validate_length(:code, min: 3, count: :codepoints)
      |> validate_change(:code, :approved_code, fn
        _, "BLUE" -> []
        field, _ -> [{field, "use BLUE"}]
      end)
      |> validate_change(:code, %{source: :local}, fn _, _ -> [] end)
      |> validate_change(:code, {:number, :custom}, fn _, _ -> [] end)
      |> validate_change(:code, {:length, ["custom"]}, fn _, _ -> [] end)
    end
  end

  test "opaque validator metadata coexists with reflected Ecto constraints" do
    assert OutputSchema.json_schema(ApprovedCode).properties ==
             %{"code" => %{type: "string", minLength: 3}}

    assert {:error, [%{field: :code, message: "use BLUE"}]} =
             OutputSchema.validate(ApprovedCode, %{"code" => "wrong"})

    assert {:ok, %ApprovedCode{code: "BLUE"}} =
             OutputSchema.validate(ApprovedCode, %{"code" => "BLUE"})
  end

  test "a custom validator can ask the model to correct its structured output" do
    reply = fn code ->
      {:tool_calls,
       [%ExAgent.Message.Part.ToolCall{tool_name: "final_result", args: %{"code" => code}}]}
    end

    model = %ExAgent.Models.Test{
      script: [
        reply.("wrong"),
        fn messages, _ ->
          assert [hint] =
                   for(
                     m <- messages,
                     %ExAgent.Message.Part.Retry{content: text} <- m.parts,
                     do: text
                   )

          assert %{"errors" => [%{"field" => "code", "message" => "use BLUE"}]} =
                   Jason.decode!(hint)

          reply.("BLUE")
        end
      ]
    }

    agent = ExAgent.new(model: model, output: ApprovedCode, output_retries: 1)

    assert {:ok, %{output: %ApprovedCode{code: "BLUE"}, request_count: 2}} =
             ExAgent.run(agent, "Return an approved code")
  end

  defmodule Inclusion do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:number, :integer)
      field(:fraction, :float)
      field(:flag, :boolean)
      field(:status, Ecto.Enum, values: [:ready, :waiting])
    end

    def changeset(s, a) do
      s
      |> cast(a, [:number, :fraction, :flag, :status])
      |> validate_required([:number, :fraction, :flag, :status])
      |> validate_inclusion(:number, [1, 2])
      |> validate_inclusion(:fraction, [0.5, 1.5])
      |> validate_inclusion(:flag, [true])
      |> validate_inclusion(:status, [:ready])
    end
  end

  defmodule Exclusion do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:number, :integer)
      field(:flag, :boolean)
      field(:status, Ecto.Enum, values: [:ready, :waiting])
    end

    def changeset(s, a) do
      s
      |> cast(a, [:number, :flag, :status])
      |> validate_required([:number, :flag, :status])
      |> validate_exclusion(:number, [1, 2])
      |> validate_exclusion(:flag, [false])
      |> validate_exclusion(:status, [:waiting])
    end
  end

  defmodule Length do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:text, :string)
      field(:code, :string)
      field(:items, {:array, :string})
      field(:pair, {:array, :string})
    end

    def changeset(s, a) do
      s
      |> cast(a, [:text, :code, :items, :pair])
      |> validate_required([:text, :code, :items, :pair])
      |> validate_length(:text, min: 2, max: 3, count: :codepoints)
      |> validate_length(:code, is: 2, count: :codepoints)
      |> validate_length(:items, min: 2, max: 3)
      |> validate_length(:pair, is: 2)
    end
  end

  defmodule CountModes do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:graphemes, :string)
      field(:bytes, :string)
    end

    def changeset(s, a) do
      s
      |> cast(a, [:graphemes, :bytes])
      |> validate_length(:graphemes, is: 1, count: :graphemes)
      |> validate_length(:bytes, is: 2, count: :bytes)
    end
  end

  defmodule BooleanEnumInclusion do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:status, Ecto.Enum, values: [true, false, :pending])
      field(:flag, :boolean)
    end

    def changeset(s, a) do
      s
      |> cast(a, [:status, :flag])
      |> validate_required([:status, :flag])
      |> validate_inclusion(:status, [true])
      |> validate_inclusion(:flag, [true])
    end
  end

  defmodule BooleanEnumExclusion do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:status, Ecto.Enum, values: [true, false, :pending])
      field(:flag, :boolean)
    end

    def changeset(s, a) do
      s
      |> cast(a, [:status, :flag])
      |> validate_required([:status, :flag])
      |> validate_exclusion(:status, [false])
      |> validate_exclusion(:flag, [false])
    end
  end

  defmodule MappedEnums do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:numeric, Ecto.Enum, values: [pending: 0, done: 1])
      field(:named, Ecto.Enum, values: [pending: "P", done: "D"])
    end

    def changeset(s, a),
      do: s |> cast(a, [:numeric, :named]) |> validate_required([:numeric, :named])
  end

  defmodule MappedEnumConstraints do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:numeric_inclusion, Ecto.Enum, values: [pending: 0, done: 1])
      field(:numeric_exclusion, Ecto.Enum, values: [pending: 0, done: 1])
      field(:named_inclusion, Ecto.Enum, values: [pending: "P", done: "D"])
      field(:named_exclusion, Ecto.Enum, values: [pending: "P", done: "D"])
    end

    def changeset(s, a) do
      fields = [:numeric_inclusion, :numeric_exclusion, :named_inclusion, :named_exclusion]

      s
      |> cast(a, fields)
      |> validate_required(fields)
      |> validate_inclusion(:numeric_inclusion, [:done])
      |> validate_inclusion(:named_inclusion, [:done])
      |> validate_exclusion(:numeric_exclusion, [:pending])
      |> validate_exclusion(:named_exclusion, [:pending])
    end
  end

  defmodule CrossedStringEnum do
    use Ecto.Schema
    import Ecto.Changeset
    @primary_key false
    embedded_schema do
      field(:status, Ecto.Enum, values: [foo: "bar", bar: "baz"])
      field(:included, Ecto.Enum, values: [foo: "bar", bar: "baz"])
      field(:excluded, Ecto.Enum, values: [foo: "bar", bar: "baz"])
    end

    def changeset(s, a) do
      s
      |> cast(a, [:status, :included, :excluded])
      |> validate_required([:status, :included, :excluded])
      |> validate_inclusion(:included, [:bar])
      |> validate_exclusion(:excluded, [:foo])
    end
  end

  # Fixed schemas vary keyword order and the order of chained validations.
  # No test-time option state or generated validator oracle.
  for {name, validations} <- [
        {"IsMinMax", [[is: 2, min: 1, max: 3]]},
        {"IsMaxMin", [[is: 2, max: 3, min: 1]]},
        {"MinIsMax", [[min: 1, is: 2, max: 3]]},
        {"MaxIsMin", [[max: 3, is: 2, min: 1]]},
        {"MinMaxIs", [[min: 1, max: 3, is: 2]]},
        {"MaxMinIs", [[max: 3, min: 1, is: 2]]},
        {"ConflictingMin", [[is: 2, min: 3, max: 4]]},
        {"ConflictingMax", [[min: 0, max: 1, is: 2]]},
        {"RangeThenExact", [[min: 1, max: 3], [is: 2]]},
        {"ExactThenRange", [[is: 2], [min: 1, max: 3]]},
        {"ConflictingCalls", [[is: 2], [min: 3]]}
      ] do
    defmodule Module.concat(__MODULE__, name) do
      use Ecto.Schema
      import Ecto.Changeset
      @primary_key false
      @length_validations validations
      embedded_schema do
        field(:text, :string)
        field(:items, {:array, :string})
      end

      def changeset(s, a) do
        changeset = s |> cast(a, [:text, :items]) |> validate_required([:text, :items])

        Enum.reduce(@length_validations, changeset, fn options, acc ->
          acc
          |> validate_length(:text, options ++ [count: :codepoints])
          |> validate_length(:items, options)
        end)
      end
    end
  end

  test "inclusion preserves native JSON types and existing atom enums" do
    schema = OutputSchema.json_schema(Inclusion)
    assert schema.properties["number"] == %{type: "integer", enum: [1, 2]}
    assert schema.properties["fraction"] == %{type: "number", enum: [0.5, 1.5]}
    assert schema.properties["flag"] == %{type: "boolean", enum: [true]}
    assert schema.properties["status"] == %{type: "string", enum: ["ready"]}
    data = %{"number" => 1, "fraction" => 0.5, "flag" => true, "status" => "ready"}
    assert_agreement(Inclusion, data, true)

    for {field, invalid} <- [
          {"number", 3},
          {"fraction", 2.5},
          {"flag", false},
          {"status", "waiting"}
        ] do
      assert_agreement(Inclusion, Map.put(data, field, invalid), false)
    end
  end

  test "exclusion rejects numeric, boolean and atom enum values in both contracts" do
    schema = OutputSchema.json_schema(Exclusion)
    assert schema.properties["number"].not == %{enum: [1, 2]}
    assert schema.properties["flag"].not == %{enum: [false]}
    assert schema.properties["status"].not == %{enum: ["waiting"]}
    data = %{"number" => 3, "flag" => true, "status" => "ready"}
    assert_agreement(Exclusion, data, true)

    for {field, invalid} <- [{"number", 1}, {"flag", false}, {"status", "waiting"}] do
      assert_agreement(Exclusion, Map.put(data, field, invalid), false)
    end
  end

  test "min max and exact lengths use array items and string codepoints" do
    schema = OutputSchema.json_schema(Length)

    assert schema.properties == %{
             "text" => %{type: "string", minLength: 2, maxLength: 3},
             "code" => %{type: "string", minLength: 2, maxLength: 2},
             "items" => %{type: "array", items: %{type: "string"}, minItems: 2, maxItems: 3},
             "pair" => %{type: "array", items: %{type: "string"}, minItems: 2, maxItems: 2}
           }

    data = %{"text" => "ab", "code" => "e\u0301", "items" => ["a", "b"], "pair" => ["x", "y"]}
    assert_agreement(Length, data, true)

    for {field, invalid} <- [
          {"text", "a"},
          {"text", "abcd"},
          {"code", "abc"},
          {"items", ["a"]},
          {"items", ["a", "b", "c", "d"]},
          {"pair", ["x", "y", "z"]}
        ] do
      assert_agreement(Length, Map.put(data, field, invalid), false)
    end
  end

  test "Ecto grapheme and byte counts remain authoritative beyond JSON's codepoint projection" do
    # JSON Schema has no grapheme/byte-length keyword. Keep that documented
    # approximation visible rather than pretending every count mode is exact.
    for attrs <- [%{"graphemes" => "e\u0301"}, %{"bytes" => "é"}] do
      assert {:ok, _} = OutputSchema.validate(CountModes, attrs)

      assert {:error, _} =
               Tool.validate_args(
                 Tool.new(parameters_json_schema: OutputSchema.json_schema(CountModes)),
                 attrs
               )
    end
  end

  test "boolean-named Ecto.Enum inclusion uses strings while primitive boolean stays boolean" do
    schema = OutputSchema.json_schema(BooleanEnumInclusion)

    assert schema.properties == %{
             "status" => %{type: "string", enum: ["true"]},
             "flag" => %{type: "boolean", enum: [true]}
           }

    data = %{"status" => "true", "flag" => true}
    assert_agreement(BooleanEnumInclusion, data, true)
    assert {:ok, %{status: true, flag: true}} = OutputSchema.validate(BooleanEnumInclusion, data)

    for {field, invalid} <- [{"status", "false"}, {"status", "pending"}, {"flag", false}] do
      assert_agreement(BooleanEnumInclusion, Map.put(data, field, invalid), false)
    end
  end

  test "boolean-named Ecto.Enum exclusion rejects its string without weakening native booleans" do
    schema = OutputSchema.json_schema(BooleanEnumExclusion)

    assert schema.properties == %{
             "status" => %{
               type: "string",
               enum: ["true", "false", "pending"],
               not: %{enum: ["false"]}
             },
             "flag" => %{type: "boolean", not: %{enum: [false]}}
           }

    for status <- ["true", "pending"] do
      assert_agreement(BooleanEnumExclusion, %{"status" => status, "flag" => true}, true)
    end

    assert_agreement(BooleanEnumExclusion, %{"status" => "false", "flag" => true}, false)
    assert_agreement(BooleanEnumExclusion, %{"status" => "pending", "flag" => false}, false)
  end

  test "integer and custom string enum mappings advertise castable typed values" do
    schema = OutputSchema.json_schema(MappedEnums)

    assert schema.properties == %{
             "numeric" => %{type: "integer", enum: [0, 1]},
             "named" => %{type: "string", enum: ["P", "D"]}
           }

    for numeric <- [0, 1], named <- ["P", "D"] do
      assert_agreement(MappedEnums, %{"numeric" => numeric, "named" => named}, true)
    end

    for numeric <- ["0", "1", "unknown"] do
      assert_agreement(MappedEnums, %{"numeric" => numeric, "named" => "D"}, false)
    end

    assert {:ok, %MappedEnums{numeric: :done, named: :done}} =
             OutputSchema.validate(MappedEnums, %{"numeric" => 1, "named" => "D"})

    # Changeset casting still accepts member names directly, even though
    # the model's advertised vocabulary uses the unambiguous storage values.
    assert {:ok, %MappedEnums{numeric: :done, named: :done}} =
             OutputSchema.validate(MappedEnums, %{"numeric" => "done", "named" => "done"})
  end

  test "mapped enum inclusion and exclusion use the same typed vocabulary" do
    schema = OutputSchema.json_schema(MappedEnumConstraints)

    assert schema.properties["numeric_inclusion"] == %{type: "integer", enum: [1]}
    assert schema.properties["named_inclusion"] == %{type: "string", enum: ["D"]}

    assert schema.properties["numeric_exclusion"] == %{
             type: "integer",
             enum: [0, 1],
             not: %{enum: [0]}
           }

    assert schema.properties["named_exclusion"] == %{
             type: "string",
             enum: ["P", "D"],
             not: %{enum: ["P"]}
           }

    data = %{
      "numeric_inclusion" => 1,
      "numeric_exclusion" => 1,
      "named_inclusion" => "D",
      "named_exclusion" => "D"
    }

    assert_agreement(MappedEnumConstraints, data, true)

    for {field, invalid} <- [
          {"numeric_inclusion", 0},
          {"numeric_exclusion", 0},
          {"named_inclusion", "P"},
          {"named_exclusion", "P"}
        ] do
      assert_agreement(MappedEnumConstraints, Map.put(data, field, invalid), false)
    end
  end

  test "crossed string mappings retain unambiguous outputs and constraints" do
    schema = OutputSchema.json_schema(CrossedStringEnum)
    assert schema.properties["status"] == %{type: "string", enum: ["bar", "baz"]}
    assert schema.properties["included"] == %{type: "string", enum: ["baz"]}

    assert schema.properties["excluded"] == %{
             type: "string",
             enum: ["bar", "baz"],
             not: %{enum: ["bar"]}
           }

    for {value, expected} <- [{"bar", :foo}, {"baz", :bar}] do
      data = %{"status" => value, "included" => "baz", "excluded" => "baz"}
      assert_agreement(CrossedStringEnum, data, true)

      assert {:ok, %{status: ^expected, included: :bar, excluded: :bar}} =
               OutputSchema.validate(CrossedStringEnum, data)
    end

    for field <- ["included", "excluded"] do
      data = Map.put(%{"status" => "baz", "included" => "baz", "excluded" => "baz"}, field, "bar")
      assert_agreement(CrossedStringEnum, data, false)
    end
  end

  test "all orderings of is min max preserve exact string and array acceptance" do
    for name <- ["IsMinMax", "IsMaxMin", "MinIsMax", "MaxIsMin", "MinMaxIs", "MaxMinIs"] do
      module = Module.concat(__MODULE__, name)

      assert OutputSchema.json_schema(module).properties == %{
               "text" => %{type: "string", minLength: 2, maxLength: 2},
               "items" => %{type: "array", items: %{type: "string"}, minItems: 2, maxItems: 2}
             }

      data = %{"text" => "e\u0301", "items" => ["a", "b"]}
      assert_agreement(module, data, true)

      for {field, invalid} <- [
            {"text", "a"},
            {"text", "abc"},
            {"items", ["a"]},
            {"items", ["a", "b", "c"]}
          ] do
        assert_agreement(module, Map.put(data, field, invalid), false)
      end
    end
  end

  test "matching is still enforces contradictory min or max just as Ecto does" do
    for {name, minimum, maximum, ecto_kind} <- [
          {"ConflictingMin", 3, 2, :min},
          {"ConflictingMax", 2, 1, :max},
          {"ConflictingCalls", 3, 2, :min}
        ] do
      module = Module.concat(__MODULE__, name)

      assert OutputSchema.json_schema(module).properties == %{
               "text" => %{type: "string", minLength: minimum, maxLength: maximum},
               "items" => %{
                 type: "array",
                 items: %{type: "string"},
                 minItems: minimum,
                 maxItems: maximum
               }
             }

      # At length two Ecto passes :is, then reports the incompatible bound.
      changeset = module.changeset(struct(module), %{"text" => "ab", "items" => ["a", "b"]})

      assert Enum.map(changeset.errors, fn {field, {_message, opts}} -> {field, opts[:kind]} end)
             |> Enum.sort() == [{:items, ecto_kind}, {:text, ecto_kind}]

      for size <- 1..4 do
        assert_agreement(
          module,
          %{"text" => String.duplicate("x", size), "items" => List.duplicate("x", size)},
          false
        )
      end
    end
  end

  test "chained length validations intersect in either call order for strings and arrays" do
    for name <- ["RangeThenExact", "ExactThenRange"] do
      module = Module.concat(__MODULE__, name)

      assert OutputSchema.json_schema(module).properties == %{
               "text" => %{type: "string", minLength: 2, maxLength: 2},
               "items" => %{type: "array", items: %{type: "string"}, minItems: 2, maxItems: 2}
             }

      data = %{"text" => "ab", "items" => ["a", "b"]}
      assert_agreement(module, data, true)

      for {field, invalid} <- [
            {"text", "a"},
            {"text", "abc"},
            {"items", ["a"]},
            {"items", ["a", "b", "c"]}
          ] do
        assert_agreement(module, Map.put(data, field, invalid), false)
      end
    end
  end

  defp assert_agreement(module, attrs, accepted?) do
    tool = Tool.new(parameters_json_schema: OutputSchema.json_schema(module))
    # Tool's JSV boundary includes the existing codepoint vocabulary correction;
    # neither expected acceptance nor field constraints come from that validator.
    assert match?({:ok, _}, OutputSchema.validate(module, attrs)) == accepted?
    assert match?({:ok, _}, Tool.validate_args(tool, attrs)) == accepted?
  end
end
