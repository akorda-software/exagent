defmodule ExAgent.OutputSchemaTest do
  use ExUnit.Case, async: true

  alias ExAgent.OutputSchema
  alias ExAgent.Test.{Receipt, Ticket, WeatherReport}

  defmodule Invoice do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:supplier, :string)
      field(:amount, :integer)
    end

    def changeset(source, attrs) do
      source
      |> cast(attrs, [:supplier, :amount])
      |> validate_required(:supplier)
      |> validate_required([:supplier, :amount])
    end
  end

  defmodule DefaultEnvelope do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      embeds_one(:note, ExAgent.Test.DefaultOutput)
      embeds_many(:items, ExAgent.Test.DefaultOutput)
      embeds_many(:receipts, ExAgent.Test.ReceiptItem)
    end
  end

  defmodule CustomEnvelope do
    use Ecto.Schema

    @primary_key false
    embedded_schema do
      field(:count, :integer)
      embeds_one(:note, ExAgent.Test.ReceiptItem)
    end

    def changeset(source, attrs) do
      _ = Map.fetch!(attrs, "note")

      source
      |> Ecto.Changeset.cast(attrs, [:count])
      |> Ecto.Changeset.cast_embed(:note)
    end
  end

  describe "json_schema/1" do
    test "overlapping required validations publish each field once in changeset order" do
      schema = OutputSchema.json_schema(Invoice)
      assert schema.required == ["supplier", "amount"]
      assert {:ok, tool} = ExAgent.Tool.prepare(ExAgent.Tool.new(parameters_json_schema: schema))

      attrs = %{"supplier" => "ACME", "amount" => 12}
      assert {:ok, ^attrs} = ExAgent.Tool.validate_args(tool, attrs)

      for field <- schema.required do
        assert {:error, _} = ExAgent.Tool.validate_args(tool, Map.delete(attrs, field))
      end
    end

    test "a changeset exception with embeds retains the original error and scalar cast errors" do
      assert %{properties: %{"note" => _}} = OutputSchema.json_schema(CustomEnvelope)
      assert {:error, errors} = OutputSchema.validate(CustomEnvelope, %{"count" => "invalid"})
      assert Enum.any?(errors, &(&1.field == :__changeset__ and &1.message =~ "note"))
      assert Enum.any?(errors, &(&1.field == :count))
    end

    test "the default changeset recursively casts embeds and honors the child's changeset" do
      schema = OutputSchema.json_schema(DefaultEnvelope)
      assert schema.required == ["note"]
      child = OutputSchema.json_schema(ExAgent.Test.DefaultOutput)
      assert schema.properties["note"] == child
      assert schema.properties["items"] == %{type: "array", items: child}
      assert {:error, [%{field: :note}]} = OutputSchema.validate(DefaultEnvelope, %{})

      note = %{"name" => "First", "count" => 1}

      for attrs <- [%{"note" => note}, %{"note" => note, "items" => []}] do
        assert {:ok, %DefaultEnvelope{note: %ExAgent.Test.DefaultOutput{count: 1}, items: []}} =
                 OutputSchema.validate(DefaultEnvelope, attrs)
      end

      assert {:error, [%{path: ["items", 0, "name"]}]} =
               OutputSchema.validate(DefaultEnvelope, %{
                 "note" => note,
                 "items" => [%{"count" => 2}]
               })

      assert {:ok, %DefaultEnvelope{receipts: [%ExAgent.Test.ReceiptItem{name: "Milk"}]}} =
               OutputSchema.validate(DefaultEnvelope, %{
                 "note" => note,
                 "receipts" => [%{"name" => "Milk"}]
               })
    end

    test "schemas without changeset keep the existing all-required fallback" do
      schema = OutputSchema.json_schema(ExAgent.Test.DefaultOutput)
      assert schema.required == ["name", "count"]
      assert schema.properties == %{"name" => %{type: "string"}, "count" => %{type: "integer"}}
      assert {:error, _} = OutputSchema.validate(ExAgent.Test.DefaultOutput, %{})

      assert {:error, _} =
               OutputSchema.validate(ExAgent.Test.DefaultOutput, %{"name" => nil, "count" => 1})

      assert {:ok, _} =
               OutputSchema.validate(ExAgent.Test.DefaultOutput, %{"name" => "x", "count" => 1})
    end

    test "optional embeds_one allows null but embeds_many keeps Ecto array semantics" do
      schema = OutputSchema.json_schema(ExAgent.Test.OptionalOutput)
      assert %{anyOf: [detail, %{type: "null"}]} = schema.properties["detail"]
      assert detail.required == ["name"]
      assert detail.properties["name"] == %{type: "string"}
      assert detail.properties["quantity"] == %{anyOf: [%{type: "number"}, %{type: "null"}]}
      assert detail.properties["unit_price"] == %{anyOf: [%{type: "number"}, %{type: "null"}]}
      assert %{type: "array", items: ^detail} = schema.properties["items"]

      assert {:ok, _} =
               OutputSchema.validate(ExAgent.Test.OptionalOutput, %{
                 "detail" => nil,
                 "items" => []
               })

      assert {:error, _} = OutputSchema.validate(ExAgent.Test.OptionalOutput, %{"items" => nil})

      assert {:error, _} =
               OutputSchema.validate(ExAgent.Test.OptionalOutput, %{"detail" => %{"name" => nil}})

      assert {:ok, _} =
               OutputSchema.validate(ExAgent.Test.OptionalOutput, %{
                 "detail" => %{"name" => "x", "quantity" => nil}
               })
    end

    test "an all-optional changeset permits omission and null, retaining constraints" do
      schema = OutputSchema.json_schema(ExAgent.Test.OptionalOutput)
      assert schema.required == []

      assert schema.properties["status"] == %{
               anyOf: [%{type: "string", enum: ["ready", "waiting"]}, %{type: "null"}]
             }

      assert schema.properties["note"] == %{
               anyOf: [%{type: "string", enum: ["short", "long"]}, %{type: "null"}]
             }

      assert schema.properties["score"] == %{
               anyOf: [%{type: "integer", minimum: 0}, %{type: "null"}]
             }

      assert schema.properties["tags"] == %{
               anyOf: [%{type: "array", items: %{type: "string"}}, %{type: "null"}]
             }

      assert {:ok, _} = OutputSchema.validate(ExAgent.Test.OptionalOutput, %{})

      assert {:ok, _} =
               OutputSchema.validate(
                 ExAgent.Test.OptionalOutput,
                 %{"note" => nil, "status" => nil, "score" => nil, "tags" => nil}
               )

      assert {:error, _} = OutputSchema.validate(ExAgent.Test.OptionalOutput, %{"score" => -1})

      assert {:error, _} =
               OutputSchema.validate(ExAgent.Test.OptionalOutput, %{"status" => "bad"})
    end

    test "optional null does not relax required fields" do
      schema = OutputSchema.json_schema(WeatherReport)
      assert schema.properties["city"] == %{type: "string"}

      assert {:ok, _} =
               OutputSchema.validate(
                 WeatherReport,
                 %{"city" => "Madrid", "temp_c" => 20, "condition" => nil}
               )

      assert {:error, _} =
               OutputSchema.validate(
                 WeatherReport,
                 %{"city" => nil, "temp_c" => 20}
               )

      assert %{anyOf: [_, %{type: "null"}]} = schema.properties["condition"]
    end

    test "derives properties and required from an Ecto schema" do
      schema = OutputSchema.json_schema(WeatherReport)

      assert schema.type == "object"

      # temp_c carries the validate_number constraints now (greater/less than →
      # exclusiveMinimum / exclusiveMaximum), so the model can comply.
      assert schema.properties == %{
               "city" => %{type: "string"},
               "temp_c" => %{type: "number", exclusiveMinimum: -100, exclusiveMaximum: 100},
               "condition" => %{
                 anyOf: [%{type: "string", enum: ["sunny", "rainy", "cloudy"]}, %{type: "null"}]
               }
             }

      # validate_required([:city, :temp_c]) → only those two are required
      assert schema.required == ["city", "temp_c"]
    end

    test "reflects validate_inclusion as an enum and validate_number as min/max" do
      schema = OutputSchema.json_schema(Ticket)

      assert schema.properties["category"] == %{
               type: "string",
               enum: ["billing", "bug", "feature", "other"]
             }

      assert schema.properties["priority"] == %{
               type: "integer",
               minimum: 1,
               maximum: 5
             }
    end

    test "embeds_many derives an array of nested object schemas" do
      schema = OutputSchema.json_schema(Receipt)

      assert schema.properties["items"] == %{
               type: "array",
               items: %{
                 type: "object",
                 properties: %{
                   "name" => %{type: "string"},
                   "quantity" => %{anyOf: [%{type: "number"}, %{type: "null"}]},
                   "unit_price" => %{anyOf: [%{type: "number"}, %{type: "null"}]}
                 },
                 required: ["name"]
               }
             }

      assert "items" in schema.required
    end

    test "snapshot: an empty required list and nullable properties reflect the changeset" do
      detail = %{
        type: "object",
        properties: %{
          "name" => %{type: "string"},
          "quantity" => %{anyOf: [%{type: "number"}, %{type: "null"}]},
          "unit_price" => %{anyOf: [%{type: "number"}, %{type: "null"}]}
        },
        required: ["name"]
      }

      expected = %{
        type: "object",
        properties: %{
          "note" => %{anyOf: [%{type: "string", enum: ["short", "long"]}, %{type: "null"}]},
          "status" => %{anyOf: [%{type: "string", enum: ["ready", "waiting"]}, %{type: "null"}]},
          "score" => %{anyOf: [%{type: "integer", minimum: 0}, %{type: "null"}]},
          "tags" => %{anyOf: [%{type: "array", items: %{type: "string"}}, %{type: "null"}]},
          "detail" => %{anyOf: [detail, %{type: "null"}]},
          "items" => %{type: "array", items: detail}
        },
        required: []
      }

      assert OutputSchema.json_schema(ExAgent.Test.OptionalOutput) == expected
    end

    test "required embeds stay non-null while nested optional fields follow their changesets" do
      schema = OutputSchema.json_schema(ExAgent.Test.NestedOptionalOutput)
      child = OutputSchema.json_schema(ExAgent.Test.OptionalOutput)

      assert schema.required == ["items", "detail"]
      assert child.required == []

      assert schema.properties == %{
               "detail" => child,
               "items" => %{type: "array", items: child}
             }

      assert {:ok, _} =
               OutputSchema.validate(ExAgent.Test.NestedOptionalOutput, %{
                 "detail" => %{},
                 "items" => [%{}]
               })

      for attrs <- [
            %{},
            %{"detail" => nil, "items" => [%{}]},
            %{"detail" => %{}, "items" => nil},
            %{"detail" => %{}, "items" => []}
          ] do
        assert {:error, _} = OutputSchema.validate(ExAgent.Test.NestedOptionalOutput, attrs)
      end
    end
  end

  describe "validate/2" do
    test "mixed parameter keys yield a validation error without echoing input" do
      attrs = %{"name" => "private-input", count: 2}

      assert {:error, [%{field: :__changeset__, message: message}]} =
               OutputSchema.validate(ExAgent.Test.DefaultOutput, attrs)

      assert message =~ "field names and types"
      refute message =~ "private-input"
    end

    test "embedded errors identify the original array index and nested object field" do
      assert {:error, [item_error]} =
               OutputSchema.validate(Receipt, %{"items" => [%{"name" => "Pen"}, %{"name" => " "}]})

      assert item_error == %{
               field: :name,
               type: :required,
               message: "can't be blank",
               path: ["items", 1, "name"]
             }

      assert {:error, [root, child]} =
               OutputSchema.validate(ExAgent.Test.OptionalOutput, %{
                 "note" => "other",
                 "detail" => %{"name" => " "}
               })

      assert root == %{field: :note, type: :inclusion, message: "is invalid"}
      assert child == %{item_error | path: ["detail", "name"]}

      assert {:error, [nested]} =
               OutputSchema.validate(ExAgent.Test.NestedOptionalOutput, %{
                 "detail" => %{"detail" => %{"name" => " "}},
                 "items" => [%{}]
               })

      assert nested == %{item_error | path: ["detail", "detail", "name"]}
    end

    test "valid data → struct with cast atoms for enum" do
      assert {:ok, %WeatherReport{} = wr} =
               OutputSchema.validate(WeatherReport, %{
                 "city" => "Madrid",
                 "temp_c" => 22.0,
                 "condition" => "sunny"
               })

      assert wr.city == "Madrid"
      assert wr.temp_c == 22.0
      assert wr.condition == :sunny
    end

    test "out-of-range number fails validation" do
      assert {:error, errors} =
               OutputSchema.validate(WeatherReport, %{"city" => "X", "temp_c" => 200})

      assert Enum.any?(errors, &(&1.field == :temp_c))
    end

    test "missing required field fails" do
      assert {:error, errors} = OutputSchema.validate(WeatherReport, %{"temp_c" => 10.0})
      assert Enum.any?(errors, &(&1.field == :city))
    end

    test "unknown enum value fails" do
      assert {:error, errors} =
               OutputSchema.validate(WeatherReport, %{
                 "city" => "X",
                 "temp_c" => 1.0,
                 "condition" => "stormy"
               })

      assert Enum.any?(errors, &(&1.field == :condition))
    end
  end
end
