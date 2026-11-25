defmodule ExAgent.EvalStatisticsTest do
  # F4 E4: paired comparison and pass^k.
  use ExUnit.Case, async: true

  alias ExAgent.Eval
  alias ExAgent.Eval.{Case, Report, Result, Statistics}

  # `spec` maps a case name to its attempts' outcomes.
  defp report(spec) do
    spec
    |> Enum.flat_map(fn {name, outcomes} ->
      outcomes
      |> Enum.with_index(1)
      |> Enum.map(fn {passed, attempt} ->
        %Result{case: name, attempt: attempt, passed: passed == :pass, error: error(passed)}
      end)
    end)
    |> Report.new()
  end

  defp error(:error), do: :timeout
  defp error(_), do: nil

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

  test "changed cases are compared but named" do
    target = fn input, _ -> {:ok, %{output: input}} end
    base = Eval.run(target, [Case.new("a", "x", expected: "x"), Case.new("b", "y")])
    candidate = Eval.run(target, [Case.new("a", "x", expected: "other"), Case.new("b", "y")])

    assert %{changed_cases: ["a"], common_case_count: 2} = Report.compare(base, candidate)
    assert Report.compare(base, base).changed_cases == []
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
      assert_in_delta summary.reliability[k].pass_hat_k, hat, 1.0e-12
    end

    assert map_size(summary.reliability) == 5
    assert Report.new([]).summary.reliability == %{}

    assert Report.format(%{report(%{"a" => [:pass, :fail]}) | mode: nil}) =~
             "Reliability over 2 attempts: pass@2 100%, pass^2 0%"
  end
end
