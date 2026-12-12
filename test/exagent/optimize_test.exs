defmodule ExAgent.OptimizeTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Eval, Message, Optimize, Skill, Skills, Tool, Toolset}
  alias ExAgent.Continuation.Frame
  alias ExAgent.Eval.{Case, Report}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Optimize.Result

  defmodule ToolCapability do
    @behaviour ExAgent.Capability

    @impl true
    def tools(_), do: [Tool.new(name: "capability_tool", call: &__MODULE__.invoke/2)]

    def invoke(_ctx, _args), do: "capability"
  end

  test "a seed repeats the decisions and leaves Eval reports and JSON v1 intact" do
    cases = [Case.new("a", "a"), Case.new("b", "b"), Case.new("c", "c")]

    table = %{
      "baseline" => %{"a" => 0.2, "b" => 0.4, "c" => 0.6},
      "better" => %{"a" => 0.7, "b" => 0.8, "c" => 0.9}
    }

    agent = scored_agent(table)
    evaluator = score_evaluator()

    opts = [
      evaluators: [evaluator],
      reflection_model: reflection(["better", "better"]),
      seed: -94,
      minibatch_size: 1,
      max_iterations: 2,
      eval_opts: [repeat: 2, concurrency: 2, deps: %{team: "host"}]
    ]

    :rand.seed(:exsss, {3, 42, 71})
    process_seed = :rand.export_seed()
    assert {:ok, %Result{} = first} = Optimize.reflect(agent, cases, opts)
    assert {:ok, %Result{} = second} = Optimize.reflect(agent, cases, opts)
    assert :rand.export_seed() == process_seed
    assert without_report_times(first) === without_report_times(second)
    assert first.stop_reason == :max_iterations
    assert first.iterations == 2
    assert first.diff == [%{param: :instructions, before: "baseline", after: "better"}]

    direct =
      Eval.run(agent, cases,
        evaluators: [evaluator],
        concurrency: 2,
        repeat: 2,
        run_opts: [deps: %{team: "host"}]
      )

    assert without_times(first.baseline_report) === without_times(direct)

    assert {:ok, from_optimize} =
             Report.to_map(without_times(first.baseline_report), include_content: true)

    assert {:ok, from_eval} = Report.to_map(without_times(direct), include_content: true)
    assert %{"format" => "exagent.eval_report", "version" => 1} = from_optimize
    assert Jason.encode!(from_optimize) == Jason.encode!(from_eval)
  end

  test "the Eval hook sees full failures before compaction and is outside the public options" do
    owner = self()
    agent = ExAgent.new(model: "test", output_validators: [fn _, _ -> {:error, :host_veto} end])
    entry = Case.new("veto", "go")
    evaluator = Eval.equals()
    trace = &send(owner, {:traced, &1})

    report = Eval.run_with_trace(agent, [entry], [evaluators: [evaluator]], trace)

    assert_received {:traced,
                     {^entry, 1, %{error: error, duration_ms: duration, result: full}, []}}

    assert error == {:output_validation_failed, :host_veto}
    assert %ExAgent.Result{new_messages: [_ | _]} = full
    assert [%Eval.Result{error: ^error, duration_ms: ^duration, scores: []}] = report.results

    direct = Eval.run(agent, [entry], evaluators: [evaluator])
    assert without_times(report) === without_times(direct)

    assert_raise ArgumentError, ~r/unknown.*trace/, fn ->
      Eval.run(agent, [entry], trace: trace)
    end
  end

  test "an instruction edit uses bounded repair and output check traces and keeps dynamic parts" do
    owner = self()
    dynamic = fn _ -> "Private dynamic instruction" end

    model = %Test{
      usage: priced(0),
      script: [
        fn messages, _ ->
          if instruction(messages) == "Answer with seven",
            do: ~s({"value":7}),
            else: ~s({"value":"3"})
        end
      ]
    }

    schema = %{
      "type" => "object",
      "properties" => %{"value" => %{"type" => "integer"}},
      "required" => ["value"]
    }

    agent =
      ExAgent.new(
        model: model,
        instructions: [dynamic, "Give a number"],
        output: schema,
        output_mode: :prompted,
        output_repair: :lenient,
        output_checks: [
          exact:
            {:pure, fn %{"value" => n} -> if n == 7, do: :ok, else: {:fail, "Need seven"} end},
          shape: {:pure, fn %{"value" => n} -> if n == 7, do: :ok, else: :invalid end}
        ]
      )

    cases = [
      Case.new("north", String.duplicate("π\t\n", 400)),
      Case.new("south", String.duplicate("🌱", 400))
    ]

    reader = fn prompt -> send(owner, {:reflection, prompt}) end

    assert {:ok, result} =
             Optimize.reflect(agent, cases,
               evaluators: [Eval.output_checks()],
               reflection_model: reflection(["Answer with seven"], reader),
               minibatch_size: 1
             )

    assert result.stop_reason == :perfect_score
    assert result.iterations == 1
    assert result.best.instructions == [dynamic, %Part.System{content: "Answer with seven"}]

    assert result.diff == [
             %{param: :instructions, before: "Give a number", after: "Answer with seven"}
           ]

    assert result.best_report.summary.pass_rate == 1.0
    assert result.baseline_report.summary.pass_rate == 0.0
    assert %Usage{input_tokens: 10} = result.usage.target
    assert %Usage{input_tokens: 2} = result.usage.reflection

    assert_received {:reflection,
                     %{"parameter" => %{"kind" => "instructions"}, "traces" => [trace]}}

    assert trace["case_id"] in ["north", "south"]
    assert byte_size(Jason.encode!(trace)) <= 4_096
    assert byte_size(trace["input"]) < 1_600
    assert Jason.decode!(trace["output"]) == %{"value" => 3}
    assert "string_to_integer" in trace["output_repair_kinds"]
    assert trace["failed_checks"] == ["exact"]
    assert trace["error_checks"] == ["shape"]

    assert [%{"evaluator" => "output_checks", "reason" => reason, "score" => score}] =
             trace["scores"]

    assert score == 0.0
    assert is_binary(reason)
    refute Map.has_key?(trace, "messages")
    refute inspect(trace) =~ "Private dynamic instruction"
  end

  test "an edited description guides a real tool call and preserves the user's callable" do
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "lookup-1", args: %{}}

    model = %Test{
      usage: priced(0),
      script: [
        fn _, params ->
          case params.function_tools do
            [%{name: "lookup", description: "Use this for order numbers"}] ->
              {:tool_calls, [call]}

            _ ->
              "I do not know the order"
          end
        end,
        fn messages, _ ->
          [%Part.ToolReturn{content: "order 7"}] =
            Enum.filter(Message.parts(messages), &is_struct(&1, Part.ToolReturn))

          "order 7 confirmed"
        end
      ]
    }

    agent =
      ExAgent.new(model: model, tools: [Tool.new(name: "lookup", call: fn _, _ -> "order 7" end)])

    [original] = agent.tools
    cases = [Case.new("lookup", "What is my order number?")]

    assert {:ok, result} =
             Optimize.reflect(agent, cases,
               params: [{:tool, "lookup"}],
               evaluators: [Eval.tool_called("lookup")],
               reflection_model: reflection(["Use this for order numbers"])
             )

    assert result.stop_reason == :perfect_score

    assert result.diff == [
             %{param: {:tool, "lookup"}, before: nil, after: "Use this for order numbers"}
           ]

    assert [%Tool{description: "Use this for order numbers"} = edited] = result.best.tools
    assert edited.call === original.call
    assert edited.parameters_json_schema === original.parameters_json_schema
    assert {:ok, old_hash} = Frame.fingerprint(original)
    assert {:ok, new_hash} = Frame.fingerprint(edited)
    assert old_hash != new_hash
    assert [%{output: "order 7 confirmed", passed: true}] = result.best_report.results
  end

  test "Pareto retains distinct tradeoffs and the holdout can select a lower training mean" do
    owner = self()

    table = %{
      "baseline" => %{"a" => 0.2, "b" => 0.2, "validation" => 0.62},
      "fit" => %{"a" => 1.0, "b" => 0.35, "validation" => 0.1},
      "general" => %{"a" => 0.5, "b" => 0.5, "validation" => 0.9}
    }

    train = [Case.new("a", "a"), Case.new("b", "b")]
    holdout = [Case.new("held-out", "validation")]
    agent = scored_agent(table)
    reflector = reflection(["fit", "general"], fn prompt -> send(owner, {:sample, prompt}) end)

    opts = [
      evaluators: [score_evaluator()],
      reflection_model: reflector,
      minibatch_size: 1,
      max_iterations: 2,
      validation_cases: holdout
    ]

    assert {:ok, result} = Optimize.reflect(agent, train, opts)
    assert result.stop_reason == :max_iterations

    assert [
             %{id: 1, parent_id: 0, validation_score: 0.1} = fit,
             %{id: 2, parent_id: 1, train_score: 0.5, validation_score: 0.9}
           ] = result.frontier

    assert fit.train_score > 0.5
    assert result.diff == [%{param: :instructions, before: "baseline", after: "general"}]
    assert [%{case: "held-out", output: "0.62"}] = result.baseline_report.results
    assert [%{case: "held-out", output: "0.9"}] = result.best_report.results
    assert result.comparison == Report.compare(result.baseline_report, result.best_report)

    assert_received {:sample,
                     %{"current_text" => "baseline", "traces" => [%{"case_id" => first}]}}

    assert first in ["a", "b"]
    assert_received {:sample, %{"current_text" => "fit", "traces" => [%{"case_id" => "b"}]}}

    assert {:ok, bounded} = Optimize.reflect(agent, train, opts ++ [max_frontier: 1])
    assert [^fit] = bounded.frontier
    assert bounded.diff == result.diff
  end

  test "a candidate that ties the holdout leaves the original agent selected" do
    matrix = %{
      "baseline" => %{"train" => 0.3, "held" => 0.6},
      "candidate" => %{"train" => 0.8, "held" => 0.6}
    }

    agent = scored_agent(matrix)

    assert {:ok, result} =
             Optimize.reflect(agent, [Case.new("train", "train")],
               evaluators: [score_evaluator()],
               reflection_model: reflection(["candidate"]),
               max_iterations: 1,
               validation_cases: [Case.new("held", "held")]
             )

    assert [%{id: 1, train_score: 0.8, validation_score: 0.6}] = result.frontier
    assert result.best === agent
    assert result.best_report === result.baseline_report
    assert result.diff == []
  end

  test "an exhausted request budget stops between reflection and the trial" do
    agent = scored_agent(%{"baseline" => %{"a" => 0.2}}, self())

    assert {:ok, result} =
             Optimize.reflect(agent, [Case.new("a", "a")],
               evaluators: [score_evaluator()],
               reflection_model: reflection(["better"]),
               budget: [requests: 2]
             )

    assert result.stop_reason == :budget_exhausted
    assert result.best === agent
    assert result.iterations == 0
    assert_received {:target, "baseline", "a"}
    refute_received {:target, _, _}
    assert %Usage{input_tokens: 2} = result.usage.target
    assert %Usage{input_tokens: 2} = result.usage.reflection
  end

  test "a perfect baseline checks the holdout and counts every turn at known zero cost" do
    owner = self()
    agent = ExAgent.new(model: %Test{label: "1.0", usage: priced(0)}, instructions: "baseline")
    training = Case.new("scripted", Eval.Scenario.new(["first", "second"]))
    holdout = Case.new("held-out", "validation")

    assert {:ok, result} =
             Optimize.reflect(agent, [training],
               evaluators: [score_evaluator()],
               reflection_model: reflection(["unused"], fn _ -> send(owner, :reflected) end),
               validation_cases: [holdout],
               budget: [requests: 3, cost_cents: 0]
             )

    assert result.stop_reason == :perfect_score
    assert result.iterations == 0
    assert result.best === agent
    assert [%{case: "held-out"}] = result.baseline_report.results
    assert result.usage.target.input_tokens == 6
    assert Usage.estimated_cost(result.usage.target) == 0
    assert result.usage.reflection == Usage.sum([])
    refute_received :reflected
  end

  test "a priced reflection can cross the cost limit by one phase and then stops" do
    agent = scored_agent(%{"baseline" => %{"a" => 0.2}}, self(), 1)
    reflector = %{reflection(["unused"]) | usage: priced(0.75)}

    assert {:ok, result} =
             Optimize.reflect(agent, [Case.new("a", "a")],
               evaluators: [score_evaluator()],
               reflection_model: reflector,
               budget: [cost_cents: 1.5]
             )

    assert result.stop_reason == :budget_exhausted
    assert result.best === agent
    assert Usage.estimated_cost(result.usage.target) == 1
    assert Usage.estimated_cost(result.usage.reflection) == 0.75
    assert_received {:target, "baseline", "a"}
    refute_received {:target, _, _}
  end

  test "an unknown reflection cost stops the cost budget and preserves the known subtotal" do
    agent = scored_agent(%{"baseline" => %{"a" => 0.2}}, self(), 1)
    reflector = %{reflection(["better"]) | usage: :unknown}

    assert {:ok, result} =
             Optimize.reflect(agent, [Case.new("a", "a")],
               evaluators: [score_evaluator()],
               reflection_model: reflector,
               budget: [cost_cents: 10]
             )

    assert result.stop_reason == :unknown_cost
    assert result.best === agent
    assert Usage.estimated_cost(result.usage.target) == 1
    assert Usage.estimated_cost(result.usage.reflection) == nil
    assert result.usage.reflection.input_tokens == nil
    assert_received {:target, "baseline", "a"}
    refute_received {:target, _, _}
  end

  test "an unpriced grading run prevents a holdout or reflection from starting" do
    agent = scored_agent(%{"baseline" => %{"a" => 0.2, "held" => 0.2}}, self(), 1)
    owner = self()

    grader =
      Eval.evaluator("grader", fn _ -> {1.0, "graded", Usage.qualify(nil)} end, model: %Test{})

    assert {:ok, result} =
             Optimize.reflect(agent, [Case.new("a", "a")],
               evaluators: [grader],
               reflection_model: reflection(["unused"], fn _ -> send(owner, :reflected) end),
               validation_cases: [Case.new("held", "held")],
               budget: [cost_cents: 1]
             )

    assert result.stop_reason == :unknown_cost
    assert [%{case: "a", passed: true}] = result.baseline_report.results
    assert result.best === agent
    assert Usage.estimated_cost(result.usage.target) == nil
    assert ExAgent.UsageCoverage.subtotal(result.usage.target) == 1
    assert_received {:target, "baseline", "a"}
    refute_received {:target, _, _}
    refute_received :reflected
  end

  test "a failed later reflection retains the already evaluated improvement" do
    agent = scored_agent(%{"baseline" => %{"a" => 0.2}, "better" => %{"a" => 0.7}})

    model = %Test{
      script: [proposal("better"), fn _, _ -> raise "reflection failed" end],
      usage: priced(0)
    }

    assert {:ok, result} =
             Optimize.reflect(agent, [Case.new("a", "a")],
               evaluators: [score_evaluator()],
               reflection_model: model
             )

    assert result.stop_reason == :reflection_failed
    assert result.iterations == 1
    assert result.diff == [%{param: :instructions, before: "baseline", after: "better"}]
    assert [%{output: "0.7"}] = result.best_report.results
    assert [%{output: "0.2"}] = result.baseline_report.results
  end

  test "oversized, blank and unchanged proposed text skip trial evaluation" do
    agent = scored_agent(%{"baseline" => %{"a" => 0.2}}, self())
    oversized = String.duplicate("λ", 33)
    assert byte_size(oversized) == 66

    assert {:ok, result} =
             Optimize.reflect(agent, [Case.new("a", "a")],
               evaluators: [score_evaluator()],
               reflection_model: reflection([oversized, "\n  ", "baseline"]),
               max_candidate_bytes: 64,
               max_iterations: 3
             )

    assert result.stop_reason == :max_iterations
    assert result.iterations == 3
    assert result.diff == []
    assert result.best === agent
    assert %Usage{input_tokens: 6} = result.usage.reflection
    assert_received {:target, "baseline", "a"}
    refute_received {:target, _, _}
  end

  test "oversized editable baseline text is rejected before any run" do
    owner = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(owner, :started)
          "0.2"
        end
      ]
    }

    text = String.duplicate("λ", 33)
    tool = Tool.new(name: "host_tool", description: text, call: fn _, _ -> "host" end)
    agent = ExAgent.new(model: model, instructions: text, tools: [tool])
    cases = [Case.new("a", "a")]

    for param <- [:instructions, {:tool, "host_tool"}] do
      assert_raise ArgumentError, ~r/Optimize.reflect option :max_candidate_bytes/, fn ->
        Optimize.reflect(agent, cases,
          evaluators: [score_evaluator()],
          reflection_model: model,
          max_candidate_bytes: 64,
          params: [param]
        )
      end
    end

    refute_received :started
  end

  test "reflection sees the full current text at the configured byte limit" do
    owner = self()
    text = String.duplicate("quote \"\n", 8)
    assert byte_size(text) == 64
    agent = ExAgent.new(model: %Test{script: ["0.2"]}, instructions: text)

    assert {:ok, _} =
             Optimize.reflect(agent, [Case.new("a", "a")],
               evaluators: [score_evaluator()],
               reflection_model: reflection([text], &send(owner, {:reflection, &1})),
               max_candidate_bytes: 64,
               max_iterations: 1
             )

    assert_received {:reflection, %{"current_text" => ^text}}
  end

  test "overlapping training and validation case names are rejected before any run" do
    owner = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(owner, :started)
          "0.2"
        end
      ]
    }

    agent = ExAgent.new(model: model, instructions: "baseline")

    assert_raise ArgumentError, ~r/Optimize.reflect option :validation_cases.*distinct/, fn ->
      Optimize.reflect(agent, [Case.new("a", "training")],
        evaluators: [score_evaluator()],
        reflection_model: model,
        validation_cases: [Case.new("a", "held out")]
      )
    end

    refute_received :started
  end

  test "all options and both splits are validated before any run" do
    owner = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(owner, :started)
          "0.2"
        end
      ]
    }

    agent = ExAgent.new(model: model, instructions: "baseline")
    cases = [Case.new("a", "a")]
    opts = [evaluators: [score_evaluator()], reflection_model: model]

    for invalid <- [
          [params: [{:skill, "foo"}]],
          [params: [{:tool, "missing"}]],
          [params: [:instructions, :instructions]],
          [params: []],
          [evaluators: []],
          [evaluators: [%Eval.Evaluator{name: "x", fun: fn _ -> 2 end, threshold: 4}]],
          [budget: []],
          [budget: [requests: 0]],
          [budget: [cost_cents: -1]],
          [budget: [requests: 1, requests: 10]],
          [budget: [tool_calls: 2]],
          [max_candidate_bytes: 63],
          [max_frontier: 0],
          [max_iterations: 0],
          [minibatch_size: -2],
          [seed: :random],
          [reflection_model: %URI{}],
          [eval_opts: [concurrency: 0]],
          [validation_cases: []],
          [validation_cases: [Case.new("x", "x", run_opts: [imaginary: 1])]],
          [validation_cases: [Case.new("x", "x", run_opts: [continuation: %{}])]]
        ] do
      assert_raise ArgumentError, fn ->
        Optimize.reflect(agent, cases, Keyword.merge(opts, invalid))
      end
    end

    for instructions <- [[], [fn _ -> "dynamic" end], ["one", "two"]] do
      definition = ExAgent.new(model: model, instructions: instructions)

      assert_raise ArgumentError, ~r/exactly one static/, fn ->
        Optimize.reflect(definition, cases, opts)
      end
    end

    refute_received :started
  end

  test "tools contributed by a capability, skill, Toolset or MCP are refused before any run" do
    owner = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(owner, :started)
          "0.2"
        end
      ]
    }

    cases = [Case.new("a", "a")]
    tool = Tool.new(name: "host_tool", call: fn _, _ -> "host" end)

    skill =
      Skill.new(name: "local", description: "Read this", content: "In memory", tools: [tool])

    [selected] = Toolset.filter([tool], ["host_tool"])
    assert Tool.definition(selected) === Tool.definition(tool)
    assert Frame.fingerprint(selected) === Frame.fingerprint(tool)

    variants = [
      {ExAgent.new(model: model, capabilities: [ToolCapability]), "capability_tool"},
      {ExAgent.new(model: model, skills: [skill], tools: [tool]), "load_skill"},
      {ExAgent.new(model: model, skills: [skill], tools: [tool]), "host_tool"},
      {ExAgent.new(model: model, tools: Skills.tools([skill])), "host_tool"},
      {ExAgent.new(model: model, tools: [selected]), "host_tool"},
      {ExAgent.new(
         model: model,
         tools: [ExAgent.MCP.Protocol.to_tool(%{"name" => "imported"}, fn _, _ -> "mcp" end)]
       ), "imported"},
      {ExAgent.new(
         model: model,
         tools: [ExAgent.MCP.Server.agent_tool(ExAgent.new(model: model), name: "exported")]
       ), "exported"}
    ]

    for {agent, name} <- variants do
      assert_raise ArgumentError, ~r/editable user-owned/, fn ->
        Optimize.reflect(agent, cases,
          params: [{:tool, name}],
          evaluators: [score_evaluator()],
          reflection_model: model
        )
      end
    end

    refute_received :started
  end

  defp scored_agent(table, owner \\ nil, cost \\ 0) do
    target = %Test{
      usage: priced(cost),
      script: [
        fn messages, _ ->
          text = instruction(messages)
          input = prompt(messages)
          if owner, do: send(owner, {:target, text, input})
          table |> Map.fetch!(text) |> Map.fetch!(input) |> Float.to_string()
        end
      ]
    }

    ExAgent.new(model: target, instructions: "baseline")
  end

  defp score_evaluator() do
    Eval.evaluator("numeric score", fn %{output: output} -> String.to_float(output) end,
      version: "1"
    )
  end

  defp instruction(messages) do
    %Part.System{content: content} =
      Enum.find(Message.parts(messages), &is_struct(&1, Part.System))

    content
  end

  defp prompt(messages) do
    %Part.User{content: content} = Enum.find(Message.parts(messages), &is_struct(&1, Part.User))
    content
  end

  defp reflection(texts, observe \\ fn _ -> :ok end) do
    script =
      for text <- texts,
          do: fn messages, _ ->
            observe.(Jason.decode!(prompt(messages)))
            proposal(text)
          end

    %Test{script: script, usage: priced(0)}
  end

  defp proposal(text), do: Jason.encode!(%{proposed_text: text, rationale: "Improve evaluation"})

  defp priced(cost),
    do: Usage.with_cost(%Usage{input_tokens: 2, output_tokens: 1}, cost, "req_llm")

  defp without_report_times(result) do
    %{
      result
      | baseline_report: without_times(result.baseline_report),
        best_report: without_times(result.best_report)
    }
  end

  defp without_times(report) do
    %{
      report
      | created_at: nil,
        results: Enum.map(report.results, &%{&1 | duration_ms: nil}),
        summary: Map.put(report.summary, :duration_ms, %{max: nil, p50: nil, p95: nil})
    }
  end
end
