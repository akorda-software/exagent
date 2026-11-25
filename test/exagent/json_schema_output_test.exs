defmodule ExAgent.JSONSchemaOutputTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Eval, Guardrail, Judge, Output, OutputSchema}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test

  @schema %{
    type: "object",
    properties: %{items: %{type: "array", items: %{type: "integer"}}},
    required: ["items"],
    additionalProperties: false
  }

  test "construction validates each object schema, including union and function branches" do
    for invalid <- [
          %{},
          %{type: "array"},
          %{type: "object", properties: []},
          %{"type" => "object", type: "object"},
          Map.put(@schema, :description, String.duplicate("a", 65_536)),
          Map.put(@schema, "$ref", "https://example.invalid/missing"),
          Map.put(@schema, :properties, %{items: %{"x-jsv-cast" => "Elixir.File"}})
        ],
        opts <- [
          [output: invalid],
          [output: invalid, output_mode: :native],
          [output: invalid, output_mode: :prompted],
          [output: [:text, Output.tool(invalid)]],
          [output: Output.function("calculate", invalid, fn data, _ -> {:ok, data} end)]
        ] do
      assert_raise ArgumentError, ~r/:output/, fn -> ExAgent.new([model: %Test{}] ++ opts) end
    end

    assert_raise ArgumentError, ~r/distinct/, fn ->
      ExAgent.new(model: %Test{}, output: [@schema, @schema])
    end
  end

  test "JSV retries precede validators, map output functions and final guardrails" do
    call = fn args, id ->
      {:tool_calls, [%Part.ToolCall{tool_name: "total", tool_call_id: id, args: args}]}
    end

    model = %Test{script: [call.(%{items: ["2"]}, "bad"), call.(%{items: [2]}, "good")]}

    function =
      Output.function("total", @schema, fn %{"items" => items}, _ ->
        {:ok, %{"total" => Enum.sum(items)}}
      end)

    validator = fn %{"items" => [2]}, _ -> {:ok, %{"items" => [2, 3]}} end
    guard = Guardrail.output("five", fn %{"total" => 5} -> :ok end)

    agent =
      ExAgent.new(
        model: model,
        output: [:text, function],
        output_validators: [validator],
        capabilities: [guard]
      )

    assert {:ok, %{output: %{"total" => 5}, output_name: "total", messages: messages}} =
             ExAgent.run(agent, "add")

    assert [%Part.Retry{content: content}] =
             for(m <- messages, %Part.Retry{} = p <- m.parts, do: p)

    assert %{"errors" => [%{"path" => "/items/0", "keyword" => "type"} | _]} =
             Jason.decode!(content)
  end

  test "contains counts matching items in tools, previews and final output" do
    alias ExAgent.Tool
    alias ExAgent.Tool.Validator

    schema = %{
      type: "object",
      properties: %{
        items: %{
          type: "array",
          contains: %{type: "integer"},
          minContains: 0,
          maxContains: 1
        }
      }
    }

    for {min, values, expected} <- [
          {0, [], :ok},
          {0, [1, "2"], :ok},
          {0, [1, 2], :error},
          {1, [], :error},
          {2, [1], :error}
        ] do
      schema = put_in(schema, [:properties, :items, :minContains], min)
      data = %{"items" => values}
      assert {:ok, partial} = Validator.prepare_partial_output(schema)
      tool = Tool.new(name: "measure", parameters_json_schema: schema)

      agent =
        ExAgent.new(
          model: %Test{script: [Jason.encode!(data)]},
          output: schema,
          output_mode: :prompted,
          output_retries: 0
        )

      for result <- [
            OutputSchema.validate(schema, data),
            Validator.validate(data, partial),
            Tool.validate_args(tool, data),
            ExAgent.run(agent, "measure")
          ] do
        assert elem(result, 0) == expected
      end
    end

    # The bounds apply only to contains. Draft 7 does not define them.
    assert {:ok, _} =
             OutputSchema.validate(
               update_in(schema.properties.items, &Map.delete(&1, :contains)),
               %{items: [1, 2]}
             )

    draft7 = Map.put(schema, "$schema", "http://json-schema.org/draft-07/schema#")
    assert {:ok, _} = OutputSchema.validate(draft7, %{items: [1, 2]})

    tracked = put_in(schema, [:properties, :items, :unevaluatedItems], false)
    assert {:ok, _} = OutputSchema.validate(tracked, %{items: [1]})
    assert {:error, _} = OutputSchema.validate(tracked, %{items: [1, "other"]})
  end

  test "a draft 7 reference cannot turn a scalar into public object output" do
    schema = %{
      "$schema" => "http://json-schema.org/draft-07/schema#",
      "type" => "object",
      "$ref" => "#/definitions/count",
      "definitions" => %{"count" => %{"type" => "number"}}
    }

    assert {:error, [%{path: "", keyword: "type"}]} = OutputSchema.validate(schema, 5)
  end

  test "encoded schema budget counts escaping and stops before an invalid array tail" do
    base = %{type: "object", examples: [true, nil, 3.5, %{a: "π\n"}], description: ""}
    size = byte_size(Jason.encode!(base))
    exact = %{base | description: String.duplicate("x", 65_536 - size)}
    assert {:ok, %{}} = OutputSchema.validate(exact, %{})

    assert_raise ArgumentError, ~r/65536/, fn ->
      OutputSchema.json_schema(%{exact | description: exact.description <> "x"})
    end

    oversized = %{type: "object", examples: [String.duplicate(<<0>>, 12_000), self()]}
    assert {:error, [%{message: message}]} = OutputSchema.validate(oversized, %{})
    assert message =~ "65536"
  end

  test "textual numbers retain their decimal value before schema validation" do
    schema = %{type: "object", properties: %{count: %{type: "integer"}}}

    for token <- ["1.0000000000000001", "9007199254740993.0", "1e-400", "1.0000000000000001e17"] do
      text = ~s({"count":#{token}})

      agent =
        ExAgent.new(
          model: %Test{script: [text]},
          output: schema,
          output_mode: :prompted,
          output_retries: 0
        )

      assert {:error, %{reason: {:output_retries_exhausted, _}}} = ExAgent.run(agent, "count")

      assert {:error, _} =
               Part.ToolCall.args_as_map(%Part.ToolCall{tool_name: "count", args: text})
    end

    for {token, value} <- [
          {"1.2300e1", 12.3},
          {"9.0e+1", 90.0},
          {"5e-324", 5.0e-324},
          {"9007199254740993", 9_007_199_254_740_993}
        ] do
      assert {:ok, %{"n" => ^value}} = ExAgent.Tool.JSON.decode_unique(~s({"n":#{token}}))
    end
  end

  test "prompted maps feed Judge and Eval and standalone validation preserves JSON types" do
    owner = self()

    reviewer = %Test{
      script: [
        fn messages, _ ->
          send(owner, {:review, ExAgent.Message.Transcript.render(messages, 4096)})
          "PASS"
        end
      ]
    }

    check =
      Judge.output_validator(model: reviewer, criteria: "Inspect the items", on_error: :fail)

    answer = %{"items" => [1, 2]}

    agent =
      ExAgent.new(
        model: %Test{script: [Jason.encode!(answer)]},
        output: @schema,
        output_mode: :prompted,
        output_validators: [check]
      )

    cases = [Eval.Case.new("items", "list", expected: answer)]

    assert [%{output: ^answer, passed: true}] =
             Eval.run(agent, cases, evaluators: [Eval.equals()]).results

    assert_received {:review, transcript}
    assert transcript =~ "items"
    assert {:ok, ^answer} = OutputSchema.validate(@schema, %{items: [1, 2]})
    assert {:error, [%{path: "/items/0"} | _]} = OutputSchema.validate(@schema, %{items: ["1"]})
  end
end
