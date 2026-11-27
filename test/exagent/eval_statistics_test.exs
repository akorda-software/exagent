defmodule ExAgent.EvalStatisticsTest do
  # F4 E4: paired comparison and pass^k.
  use ExUnit.Case, async: true

  alias ExAgent.Eval
  alias ExAgent.Eval.{Case, Report, Result, Scenario, Statistics}
  alias ExAgent.Models.Test

  # `spec` maps a case name to its attempts' outcomes.
  defp report(spec) do
    cases = Enum.map(spec, fn {name, _} -> Case.new(name, name) end)

    spec
    |> Enum.flat_map(fn {name, outcomes} ->
      outcomes
      |> Enum.with_index(1)
      |> Enum.map(fn {passed, attempt} ->
        %Result{
          case: name,
          attempt: attempt,
          passed: passed == :pass,
          token_coverage: %{input: :unknown, output: :unknown},
          error: error(passed),
          scores: score(passed)
        }
      end)
    end)
    |> Report.new()
    |> Report.describe(cases, [], run_opts: [])
  end

  defp error(:error), do: :timeout
  defp error(_), do: nil

  defp score(:pass), do: [%{name: "criterion", passed: true, score: 1.0, reason: nil}]
  defp score(:fail), do: [%{name: "criterion", passed: false, score: 0.0, reason: nil}]
  defp score(:error), do: []

  defp cases(n, outcomes), do: for(i <- 1..n, do: {"case-#{i}", outcomes})

  test "the regression probability is exact for integer parameters" do
    assert Statistics.regression_probability({1, 1}, {0, 1}) == {5, 6}
    assert Statistics.regression_probability({3, 3}, {0, 3}) == {69, 70}
    assert Statistics.regression_probability({0, 1}, {1, 1}) == {1, 6}
    refute Statistics.significant?({5, 6})
    assert Statistics.significant?({19, 20})
  end

  test "one pass that becomes a failure is a point change, not a regression" do
    comparison = Report.compare(report(%{"a" => [:pass]}), report(%{"a" => [:fail]}))

    assert %{
             regressed: [{"a", 1.0, +0.0}],
             verdict: :inconclusive,
             significant_regressions: [],
             method: "beta_paired_v1"
           } = comparison

    # Posterior means 2/3 and 1/3, each with variance 1/18.
    {low, high} = comparison.pass_rate_delta_interval
    assert_in_delta low, -1 / 3 - 1.959963984540054 / 3, 1.0e-12
    assert_in_delta high, -1 / 3 + 1.959963984540054 / 3, 1.0e-12
  end

  test "twenty cases from 5/5 to 0/5 regress, and the reverse improves" do
    good = report(cases(20, List.duplicate(:pass, 5)))
    bad = report(cases(20, List.duplicate(:fail, 4) ++ [:error]))

    assert %{verdict: :regressed, pass_rate_delta_interval: {low, high}} =
             comparison = Report.compare(good, bad)

    assert -1.0 <= low and high < 0
    assert length(comparison.significant_regressions) == 20

    assert {"case-1", 1.0, +0.0, probability} = hd(comparison.significant_regressions)
    assert probability > 0.99

    assert %{verdict: :improved, significant_regressions: []} = Report.compare(bad, good)

    assert %{verdict: :no_common_cases, pass_rate_delta_interval: nil} =
             Report.compare(good, report(%{"other" => [:pass]}))
  end

  test "one significant regression is named even when the mean is inconclusive" do
    base = report([{"x", [:pass, :pass, :pass]} | cases(30, [:pass, :pass, :pass])])
    candidate = report([{"x", [:fail, :fail, :fail]} | cases(30, [:pass, :pass, :pass])])

    assert %{verdict: :inconclusive, significant_regressions: [{"x", 1.0, +0.0, p}]} =
             Report.compare(base, candidate)

    assert p == 69 / 70
  end

  test "changing only the expected answer cannot produce a baseline regression" do
    baseline = evaluate(Case.new("answer", "task", expected: "answer"), Eval.equals())
    candidate = evaluate(Case.new("answer", "task", expected: "other"), Eval.equals())

    assert %{
             verdict: :no_comparable_cases,
             comparable_case_count: 0,
             common_case_count: 1,
             common_case_pass_rate_delta: -1.0,
             pass_rate_delta_interval: nil,
             changed_cases: ["answer"],
             unverified_cases: [],
             regressed: [],
             significant_regressions: []
           } = Report.compare(baseline, candidate)
  end

  test "a shared name and threshold need an evaluator version on both sides" do
    entry = Case.new("answer", "task")
    passing = fn _ -> true end
    failing = fn _ -> false end

    base = evaluate(entry, Eval.evaluator("criterion", passing, version: "rubric-1"))
    candidate = evaluate(entry, Eval.evaluator("criterion", failing, version: "rubric-2"))

    assert %{
             verdict: :no_comparable_cases,
             changed_cases: ["answer"],
             significant_regressions: [],
             unverified_cases: []
           } = Report.compare(base, candidate)

    old = evaluate(entry, Eval.evaluator("criterion", passing))
    unknown = evaluate(entry, Eval.evaluator("criterion", failing))

    for {left, right} <- [{old, unknown}, {old, candidate}, {base, unknown}] do
      assert %{
               verdict: :no_comparable_cases,
               pass_rate_delta_interval: nil,
               significant_regressions: [],
               changed_cases: [],
               unverified_cases: ["answer"]
             } = Report.compare(left, right)
    end
  end

  test "only comparable cases contribute to the paired statistics" do
    target = fn _, _ -> {:ok, %{output: "answer"}} end
    stable = Case.new("stable", "task", expected: "answer")
    uncertain = Case.new("uncertain", "task", expected: "answer", metadata: %{owner: self()})
    changed = Case.new("changed", "task", expected: "answer")
    opts = [evaluators: [Eval.equals()], repeat: 10]
    baseline = Eval.run(target, [stable, changed, uncertain], opts)

    candidate =
      Eval.run(
        target,
        [stable, %{changed | expected: "other"}, %{uncertain | expected: "other"}],
        opts
      )

    stable_only = Eval.run(target, [stable], opts)

    assert %{
             verdict: :inconclusive,
             comparable_case_count: 1,
             common_case_count: 3,
             pass_rate_delta_interval: interval,
             changed_cases: ["changed"],
             unverified_cases: ["uncertain"],
             regressed: [],
             significant_regressions: []
           } = Report.compare(baseline, candidate)

    assert interval == Report.compare(stable_only, stable_only).pass_rate_delta_interval

    regression = Eval.run(fn _, _ -> {:error, :failed} end, [stable], opts)

    assert %{
             verdict: :regressed,
             significant_regressions: [{"stable", 1.0, +0.0, _}]
           } = Report.compare(baseline, regression)
  end

  test "an abstention leaves no paired evidence and cannot add a pass" do
    entry = Case.new("answer", "task")
    criterion = Eval.evaluator("criterion", & &1.output, version: "rubric-1")

    eval = fn answer ->
      Eval.run(fn _, _ -> {:ok, %{output: answer}} end, [entry], evaluators: [criterion])
    end

    skipped = eval.(:skip)
    assert [%{passed: false}] = skipped.results

    assert %{passed: 0, pass_rate: +0.0, grading_coverage: %{scored: 0, total: 1}} =
             skipped.summary

    assert %{
             comparable_case_count: 0,
             ungraded_cases: ["answer"],
             verdict: :no_comparable_cases,
             pass_rate_delta_interval: nil,
             significant_regressions: []
           } = Report.compare(eval.(true), skipped)

    for version <- 1..4 do
      assert {:ok, doc} = Report.to_map(skipped, version: version)
      [row] = doc["results"]
      legacy = %{row | "passed" => true}

      assert {:ok, restored} = Report.from_map(%{doc | "results" => [legacy]})
      assert restored.summary == skipped.summary
      assert [%{passed: false}] = restored.results
    end
  end

  test "all supported report versions reject repeated case and attempt keys" do
    original = evaluate(Case.new("answer", "task", expected: "answer"), Eval.equals())

    for version <- 1..4 do
      assert {:ok, doc} = Report.to_map(original, version: version)
      [first | rest] = doc["results"]
      duplicate = %{first | "duration_ms" => 50}
      message = %{doc | "results" => [first | rest] ++ [duplicate]}

      assert {:error, {:duplicate_attempt, {"answer", 1}}} = Report.from_map(message)
    end
  end

  test "a grading error leaves no evidence, including after a JSON round-trip" do
    entry = Case.new("answer", "task")

    evaluator =
      Eval.evaluator("rubric", fn _ -> {:error, "grader unavailable"} end, version: "rubric-1")

    target = fn _, _ -> {:ok, %{output: "answer"}} end
    report = Eval.run(target, [entry], evaluators: [evaluator])

    assert [%{passed: false, scores: [%{score: +0.0, error: true}]}] = report.results

    reloaded = for version <- 1..4, do: {version, round_trip(report, version)}

    for {version, restored} <- [{3, report} | reloaded] do
      assert %{grading_error_runs: 1, grading_coverage: %{scored: 0, total: 1}} =
               restored.summary

      assert %{
               comparable_case_count: 0,
               verdict: :no_comparable_cases,
               pass_rate_delta_interval: nil
             } =
               comparison = Report.compare(report, restored)

      if version >= 3 do
        assert comparison.ungraded_cases == ["answer"]
      else
        assert comparison.unverified_cases == ["answer"]
      end
    end
  end

  test "a mixed grading error excludes the attempt and keeps emitted zeros and target errors" do
    entry = Case.new("answer", "task")
    criterion = Eval.evaluator("correct", &(&1.output != :wrong), version: "correct-1")

    grader =
      Eval.evaluator(
        "second",
        fn
          %{output: :grader_unavailable} -> {:error, "grader unavailable"}
          _ -> true
        end,
        version: "rubric-1"
      )

    eval = fn outputs ->
      attempts = :atomics.new(1, [])

      target = fn _, _ ->
        case Enum.at(outputs, :atomics.add_get(attempts, 1, 1) - 1) do
          :target_failure -> {:error, :target_unavailable}
          value -> {:ok, %{output: value}}
        end
      end

      Eval.run(target, [entry], evaluators: [criterion, grader], repeat: length(outputs))
    end

    baseline = eval.([:right, :wrong, :target_failure])
    candidate = round_trip(eval.([:right, :wrong, :target_failure, :grader_unavailable]), 3)
    passing = eval.([:right])

    assert %{errors: 1, grading_error_runs: 1, grading_coverage: %{scored: 3, total: 3}} =
             candidate.summary

    assert [%{passed: false, scores: [%{score: 1.0}, %{error: true, score: +0.0}]}] =
             Enum.filter(candidate.results, &(&1.attempt == 4))

    assert %{regressed: [{"answer", 1.0, candidate_rate}]} = Report.compare(passing, candidate)
    assert candidate_rate == 1 / 3

    assert %{
             comparable_case_count: 1,
             common_case_pass_rate_delta: delta,
             pass_rate_delta_interval: interval,
             regressed: [],
             improved: []
           } = Report.compare(baseline, candidate)

    assert delta == -1 / 12
    assert interval == Report.compare(baseline, baseline).pass_rate_delta_interval
  end

  defp round_trip(report, version) do
    assert {:ok, doc} = Report.to_map(report, version: version)
    assert {:ok, restored} = doc |> Jason.encode!() |> Jason.decode!() |> Report.from_map()
    restored
  end

  test "a partly graded case uses only eligible attempts for paired point changes" do
    entry = Case.new("answer", "task")
    criterion = Eval.evaluator("criterion", & &1.output, version: "rubric-1")

    eval = fn outputs ->
      attempts = :atomics.new(1, [])

      target = fn _, _ ->
        {:ok, %{output: Enum.at(outputs, :atomics.add_get(attempts, 1, 1) - 1)}}
      end

      Eval.run(target, [entry], evaluators: [criterion], repeat: length(outputs))
    end

    baseline = eval.([true])
    candidate = eval.([true, :skip])

    assert %{passed: 1, pass_rate: 0.5, grading_coverage: %{scored: 1, total: 2}} =
             candidate.summary

    assert %{
             comparable_case_count: 1,
             common_case_pass_rate_delta: -0.5,
             regressed: [],
             improved: [],
             pass_rate_delta_interval: interval
           } = Report.compare(baseline, candidate)

    assert interval == Report.compare(baseline, baseline).pass_rate_delta_interval
  end

  test "case fingerprints bind input, metadata, options and scenario scripts" do
    target = fn _, _ -> {:ok, %{output: "answer"}} end
    entry = Case.new("answer", "task", metadata: %{rule: :strict}, run_opts: [limit: 2])
    baseline = Eval.run(target, [entry], run_opts: [context: :first])

    for {changed, defaults} <- [
          {%{entry | input: "other"}, [context: :first]},
          {%{entry | metadata: %{"rule" => :strict}}, [context: :first]},
          {%{entry | run_opts: [limit: 3]}, [context: :first]},
          {entry, [context: :second]}
        ] do
      assert %{verdict: :no_comparable_cases, changed_cases: ["answer"]} =
               Report.compare(baseline, Eval.run(target, [changed], run_opts: defaults))
    end

    agent = ExAgent.new(model: %Test{label: "answer"})
    scenario = fn turns -> Eval.run(agent, [Case.new("script", Scenario.new(turns))]) end

    assert %{changed_cases: ["script"], comparable_case_count: 0} =
             Report.compare(scenario.(["task", "follow up"]), scenario.(["task", "replace"]))
  end

  test "host case versions cover opaque values, with portable expectations still checked" do
    entry = fn rule, opts ->
      opts = Keyword.merge([expected: "answer", metadata: %{ref: make_ref(), rule: rule}], opts)
      Case.new("answer", "task", opts)
    end

    evaluator = Eval.equals()
    unverified = evaluate(entry.(:strict, []), evaluator)
    baseline = evaluate(entry.(:strict, version: "setup-1"), evaluator)
    same = evaluate(entry.(:strict, version: "setup-1"), evaluator)
    changed = evaluate(entry.(:strict, version: "setup-2"), evaluator)

    assert %{unverified_cases: ["answer"], comparable_case_count: 0} =
             Report.compare(unverified, baseline)

    assert %{changed_cases: [], comparable_case_count: 1} = Report.compare(baseline, same)

    assert %{changed_cases: ["answer"], comparable_case_count: 0} =
             Report.compare(baseline, changed)

    assert %{changed_cases: ["answer"], comparable_case_count: 0} =
             Report.compare(
               baseline,
               evaluate(entry.(:strict, version: "setup-1", expected: "other"), evaluator)
             )

    assert %{changed_cases: ["answer"], comparable_case_count: 0} =
             Report.compare(baseline, evaluate(entry.(:relaxed, version: "setup-1"), evaluator))
  end

  test "configured built-ins carry versions that bind their scoring behavior" do
    test_model = %Test{label: "VERDICT: PASS"}

    judge = fn opts ->
      Eval.judge(Keyword.merge([model: test_model, criteria: "Correct"], opts))
    end

    for {left, right} <- [
          {Eval.equals(name: "match"), Eval.contains(name: "match")},
          {Eval.equals(), Eval.equals(trim: false)},
          {Eval.contains(), Eval.contains(case_sensitive: true)},
          {Eval.matches(~r/answer/), Eval.matches(~r/answer/i)},
          {Eval.tool_called("lookup"), Eval.tool_called("lookup", times: 2)},
          {judge.([]), judge.(criteria: "Only use the supplied evidence")},
          {judge.([]), judge.(model: %Test{label: "VERDICT: FAIL"})}
        ] do
      assert is_binary(left.version) and is_binary(right.version)
      refute left.version == right.version
    end

    assert Eval.equals().version == Eval.equals(trim: true, case_sensitive: true).version
    filter = fn args -> args != %{} end
    assert is_nil(Eval.tool_called("lookup", args: filter).version)
    assert is_binary(Eval.tool_called("lookup", args: filter, version: "filter-1").version)
    opaque_judge = judge.(model: %Test{script: [fn _, _ -> "VERDICT: PASS" end]})
    assert is_nil(opaque_judge.version)
  end

  test "legacy reports cannot establish provenance even with matching digests" do
    report = evaluate(Case.new("answer", "private task"), Eval.matches(~r/answer/))

    assert {:ok, %{"version" => 3, "cases" => [%{"verified" => true}]} = v3} =
             Report.to_map(report, version: 3)

    assert {:ok, current} = Report.from_map(v3)
    assert %{comparable_case_count: 1, verdict: :inconclusive} = Report.compare(current, report)
    refute Jason.encode!(v3) =~ "private task"

    for version <- [1, 2] do
      assert {:ok, doc} = Report.to_map(report, version: version)
      assert {:ok, old} = Report.from_map(doc)
      assert old.summary == report.summary
      assert hd(old.cases).digest == hd(report.cases).digest
      assert {:ok, reexport} = Report.to_map(old)
      assert {:ok, reloaded} = Report.from_map(reexport)

      for baseline <- [old, reloaded] do
        assert %{
                 comparable_case_count: 0,
                 verdict: :no_comparable_cases,
                 changed_cases: [],
                 unverified_cases: ["answer"]
               } = Report.compare(baseline, current)
      end
    end

    [row] = v3["cases"]

    assert {:error, :invalid_report} =
             Report.from_map(%{v3 | "cases" => [Map.delete(row, "verified")]})

    [evaluator] = v3["evaluators"]

    assert {:error, :invalid_report} =
             Report.from_map(%{v3 | "evaluators" => [%{evaluator | "version" => ""}]})
  end

  defp evaluate(entry, evaluator) do
    Eval.run(ExAgent.new(model: %Test{label: "answer"}), [entry],
      evaluators: [evaluator],
      repeat: 10
    )
  end

  test "pass@k and pass^k average the exact per-case values" do
    summary =
      report(%{"a" => [:pass, :fail, :pass, :error, :pass], "b" => List.duplicate(:pass, 5)}).summary

    # Case a: c = 3, n = 5; case b: c = 5, n = 5.
    expected = %{
      1 => {(3 / 5 + 1) / 2, (3 / 5 + 1) / 2},
      2 => {(1 - 1 / 10 + 1) / 2, (3 / 10 + 1) / 2},
      3 => {1.0, (1 / 10 + 1) / 2},
      4 => {1.0, 0.5},
      5 => {1.0, 0.5}
    }

    for {k, {at, hat}} <- expected do
      assert_in_delta summary.reliability[k].pass_at_k, at, 1.0e-12
      assert_in_delta summary.reliability[k].pass_all_k, hat, 1.0e-12
      assert_in_delta summary.reliability[k].pass_hat_k, hat, 1.0e-12
    end

    assert map_size(summary.reliability) == 5
    assert Report.new([]).summary.reliability == %{}

    assert Report.format(%{report(%{"a" => [:pass, :fail]}) | mode: nil}) =~
             "Reliability over 2 attempts: pass@2 100%, pass^2 0%"
  end

  test "case reliability keeps the full attempt range and v4 checks both metrics" do
    report = report(%{"short" => [:pass, :error], "long" => [:fail, :pass, :pass]})

    assert %{1 => _, 2 => _} = report.summary.reliability
    refute Map.has_key?(report.summary.reliability, 3)

    assert report.summary.case_reliability["short"][2] == %{pass_at_k: 1.0, pass_all_k: 0.0}
    assert report.summary.case_reliability["long"][3] == %{pass_at_k: 1.0, pass_all_k: 0.0}
    assert report.summary.reliability[2].pass_all_k == 1 / 6

    assert {:ok, %{"version" => 4} = doc} = Report.to_map(report)
    assert doc["case_reliability"]["long"]["3"] == %{"pass_at_k" => 1.0, "pass_all_k" => 0.0}
    refute Map.has_key?(doc["reliability"]["2"], "pass_hat_k")
    assert {:ok, restored} = Report.from_map(doc)
    assert restored.summary == report.summary

    for path <- [
          ["reliability", "2", "pass_all_k"],
          ["case_reliability", "long", "3", "pass_at_k"]
        ] do
      assert {:error, :invalid_report} = Report.from_map(put_in(doc, path, 0.5))
    end

    assert {:ok, legacy} = Report.to_map(report, version: 3)
    refute Map.has_key?(legacy, "reliability")
    assert {:ok, legacy} = Report.from_map(legacy)
    assert legacy.summary == report.summary
  end
end
