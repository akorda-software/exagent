defmodule ExAgent.EvalMeasurementsTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Eval, Message, Output, Tool}
  alias ExAgent.Eval.{Case, Scenario}
  alias ExAgent.Message.Part.{Retry, ToolCall}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test, as: TestModel

  @output_schema %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "integer"}},
    "required" => ["value"]
  }

  test "output checks score live verdicts without copying their messages" do
    agent =
      ExAgent.new(
        model: %TestModel{script: ["accepted"]},
        output_checks: [
          passed: {:pure, fn _ -> :ok end},
          review: {:pure, fn _ -> {:fail, "private check text"} end},
          evidence: {:pure, fn _ -> raise "private exception" end}
        ]
      )

    evaluators = [
      Eval.output_checks(),
      Eval.output_checks(
        only: [:review, :passed, :missing, :missing],
        threshold: 0.5,
        name: "required"
      ),
      Eval.output_checks(
        only: [:review, :passed, :missing],
        require_present: false,
        threshold: 0.5,
        name: "optional"
      ),
      Eval.output_checks(only: [:passed, :passed], name: "passed only")
    ]

    assert %{results: [%{scores: [all, required, optional, selected]}]} =
             Eval.run(agent, [Case.new("verdicts", "classify")], evaluators: evaluators)

    assert %{score: score, passed: false, reason: reason} = all
    assert_in_delta score, 1 / 3, 1.0e-10
    assert reason =~ ":review"
    assert reason =~ ":evidence"
    refute reason =~ "private"

    assert %{
             score: score,
             passed: false,
             reason: "failed checks :review. missing checks :missing"
           } =
             required

    assert_in_delta score, 1 / 3, 1.0e-10
    assert %{score: 0.5, passed: true, reason: "failed checks :review"} = optional
    assert %{score: 1.0, passed: true, reason: nil} = selected
  end

  test "missing checks or empty selections are explicit and can be allowed" do
    evidence = %{review: %{status: :passed, message: nil}}

    for {checks, opts, reason} <- [
          {nil, [], "no output checks are present"},
          {%{}, [], "no output checks are present"},
          {evidence, [only: [:missing, :absent]], "missing checks :absent, :missing"}
        ] do
      result = %{output_checks: checks}

      assert %{score: score, passed: false, reason: ^reason} =
               grade(Eval.output_checks(opts), result)

      assert score == 0.0

      assert %{score: 1.0, passed: true} =
               grade(Eval.output_checks([require_present: false] ++ opts), result)
    end
  end

  test "sequence modes preserve response and intra-batch order, with repeated names" do
    past = Message.new_response([call("unused", "before")], finish_reason: :tool_calls)

    first =
      Message.new_response([call("write", "one"), call("read", "two")],
        finish_reason: :tool_calls
      )

    second = Message.new_response([call("write", "three")], finish_reason: :tool_calls)
    result = %{new_messages: [first, second], messages: [past, first, second]}

    assert %{passed: true} = grade(Eval.tool_sequence(~w(write read write)), result)

    assert %{passed: false, reason: reason} =
             grade(Eval.tool_sequence(~w(read write write)), result)

    assert reason =~ ~s(["write", "read", "write"])
    assert %{passed: true} = grade(Eval.tool_sequence(~w(read write), match: :in_order), result)

    assert %{passed: false} =
             grade(Eval.tool_sequence(~w(read write read), match: :in_order), result)

    assert %{passed: true} =
             grade(Eval.tool_sequence(~w(write write read), match: :any_order), result)

    assert %{passed: false} =
             grade(Eval.tool_sequence(~w(write read read), match: :any_order), result)

    assert %{passed: false} = grade(Eval.tool_sequence(~w(write read), match: :any_order), result)
    assert %{passed: true} = grade(Eval.tool_sequence([]), %{new_messages: []})

    {grade, nil} =
      Eval.score_observation(Eval.tool_sequence(~w(write read write)), %{
        result: %{new_messages: [second]},
        trajectory: [%{messages: [first]}, %{messages: [second]}]
      })

    assert grade.passed
  end

  test "sequence and budget count function calls through default and named output submissions" do
    tool = Tool.new(name: "lookup", call: fn _, _ -> "ok" end)
    lookup = {:tool_calls, [call("lookup", "one")]}

    union = [
      Output.tool(@output_schema, name: "table"),
      Output.tool(@output_schema, name: "note")
    ]

    for {output, attempts, name} <- [
          {@output_schema, [], "final_result"},
          {union, [], "table"},
          {union, [{:tool_calls, [call("table", "rejected"), call("lookup", "discarded")]}],
           "note"}
        ] do
      answer = {:tool_calls, [call(name, "answer", %{"value" => 1}), call("lookup", "skipped")]}
      script = [lookup] ++ attempts ++ [answer]
      agent = ExAgent.new(model: %TestModel{script: script}, tools: [tool], output: output)

      assert {:ok, %{output_mode: :tool, output_name: ^name, tool_calls: 1} = result} =
               ExAgent.run(agent, "find")

      assert result.request_count == length(script)

      retries =
        for %Message.Request{parts: parts} <- result.new_messages,
            %Retry{tool_name: retry_name} <- parts,
            do: retry_name

      assert retries == if(attempts == [], do: [], else: ["table"])

      for mode <- [:exact, :in_order, :any_order] do
        assert %{passed: true} = grade(Eval.tool_sequence(["lookup"], match: mode), result)
      end

      assert %{passed: true} = grade(Eval.budget(tool_calls: 1), result)
      assert %{passed: false} = grade(Eval.budget(tool_calls: 0), result)
    end
  end

  test "sequence uses each scenario turn's output receipt" do
    tools =
      for name <- ["lookup", "save"], do: Tool.new(name: name, call: fn _, _ -> "ok" end)

    script = [
      {:tool_calls, [call("lookup", "find")]},
      {:tool_calls, [call("table", "first", %{"value" => 1})]},
      {:tool_calls, [call("save", "record")]},
      {:tool_calls, [call("note", "second", %{"value" => 2})]}
    ]

    output = [
      Output.tool(@output_schema, name: "table"),
      Output.tool(@output_schema, name: "note")
    ]

    agent = ExAgent.new(model: %TestModel{script: script}, tools: tools, output: output)
    scenario = Case.new("structured turns", Scenario.new(["find", "record"]))

    assert %{results: [%{passed: true, scores: [%{passed: true}]}]} =
             Eval.run(agent, [scenario], evaluators: [Eval.tool_sequence(["lookup", "save"])])
  end

  test "sequence rejects workflow evidence with a single-run diagnostic" do
    assert %{
             passed: false,
             reason: "evaluator raised: tool_sequence requires a single agent run or scenario"
           } =
             grade(Eval.tool_sequence([]), %{steps: [], new_messages: []})
  end

  test "budget uses exact host counts and an evidenced zero cost" do
    tool = Tool.new(name: "lookup", call: fn _, _ -> "found" end)
    script = [{:tool_calls, [call("lookup", "one")]}, "done"]
    usage = %Usage{input_tokens: 1, output_tokens: 1}
    agent = ExAgent.new(model: %TestModel{script: script, usage: usage}, tools: [tool])

    assert {:ok, priced} = ExAgent.run(agent, "find", estimate_cost: fn _ -> 0 end)
    assert %{passed: true} = grade(Eval.budget(requests: 2, tool_calls: 1, cost_cents: 0), priced)

    assert %{passed: false, score: score, reason: reason} =
             grade(Eval.budget(requests: 1, tool_calls: 0), priced)

    assert score == 0.0
    assert reason =~ "requests 2 exceeds"
    assert reason =~ "tool_calls 1 exceeds"

    for unknown <- [nil, :unknown] do
      assert %{passed: false, score: score, reason: "cost_cents is unknown"} =
               grade(Eval.budget(cost_cents: 0, threshold: 0.0), %{priced | cost_cents: unknown})

      assert score == 0.0
    end

    assert {:ok, partial} = ExAgent.run(agent, "find", estimate_cost: fn _ -> {:partial, 2} end)

    assert %{passed: false, reason: "cost_cents is unknown"} =
             grade(Eval.budget(cost_cents: 10), partial)

    assert %{passed: true} = grade(Eval.budget(requests: 2, tool_calls: 1), partial)
  end

  test "measurement options validate names, values and defaults at construction" do
    for {build, options} <- [
          {&Eval.output_checks/1,
           [[only: []], [only: ["x"]], [only: [:x | :end]], [require_present: :yes]]},
          {&Eval.tool_sequence(["read"], &1),
           [[match: :superset], [match: :subset], [name: nil]]},
          {&Eval.budget/1,
           [
             [],
             [requests: -1],
             [requests: 1.0],
             [tool_calls: nil],
             [cost_cents: "1"],
             [cost_cents: 1, threshold: 2]
           ]}
        ],
        opts <- options do
      assert_raise ArgumentError, fn -> build.(opts) end
    end

    for names <- [:read, ["read" | "write"], [<<255>>], [:read]] do
      assert_raise ArgumentError, ~r/:names/, fn -> Eval.tool_sequence(names) end
    end

    assert_raise ArgumentError, ~r/duplicate/, fn ->
      Eval.output_checks(name: "one", name: "two")
    end

    assert Eval.tool_sequence([]).version != Eval.tool_sequence(["read"]).version
    assert Eval.budget(requests: 1).version != Eval.budget(requests: 2).version

    assert Eval.output_checks(only: [:a, :b]).version ==
             Eval.output_checks(only: [:b, :a]).version
  end

  defp grade(evaluator, result) do
    {score, nil} = Eval.score_observation(evaluator, %{result: result})
    score
  end

  defp call(name, id, args \\ %{}), do: %ToolCall{tool_name: name, tool_call_id: id, args: args}
end
