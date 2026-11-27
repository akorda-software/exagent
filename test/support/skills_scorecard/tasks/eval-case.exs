defmodule EvalCaseScoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Eval.Report, Models.Test}
  alias Example.OrderEval

  test "grades a correct answer and a mismatch without model or grader failure" do
    for {answer, passed} <- [{"pending", 1}, {"shipped", 0}] do
      pass_rate = passed / 1

      assert %Report{
               summary: %{
                 runs: 1,
                 passed: ^passed,
                 errors: 0,
                 grading_error_runs: 0,
                 cases: %{"pending-order" => ^pass_rate},
                 grading_coverage: %{scored: 1, total: 1}
               }
             } = OrderEval.evaluate(%Test{script: [answer]})
    end
  end
end
