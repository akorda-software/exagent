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
