defmodule ExAgent.EvalJudgeTest do
  # F4 E5: grading usage, the shared-model warning and calibration.
  use ExUnit.Case, async: true

  alias ExAgent.Eval
  alias ExAgent.Eval.{Case, Report}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.Test

  # A grader with its own identity, so it does not share the target's model.
  defmodule Grader do
    @behaviour ExAgent.Model
    defstruct label: "VERDICT: PASS"

    @impl true
    def model_name(_), do: "grader"
    @impl true
    def system(_), do: "test"
    @impl true
    def profile(_), do: %ExAgent.ModelProfile{}
    @impl true
    def validate_resume(_, _, _, _), do: :ok

    @impl true
    def request(model, messages, settings, params) do
      with {:ok, response, _} <-
             Test.request(%Test{label: model.label}, messages, settings, params),
           do: {:ok, response, model}
    end
  end

  @complete %{input: :complete, output: :complete}
  @unknown %{input: :unknown, output: :unknown}

  defp target,
    do:
      ExAgent.new(
        model: %Test{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
          label: "answer"
        }
      )

  defp judge(model), do: Eval.judge(model: model, criteria: "correct")

  # One reply per review, without usage.
  defp unmetered(text),
    do: %Response{
      finish_reason: :stop,
      parts: [%Part.Text{content: text}],
      usage: %Usage{input_tokens: nil, output_tokens: nil}
    }

  test "a label-first grade retries a contradictory PASS and accounts for both reviews" do
    for reply <- [
          "PASS / FAIL",
          "PASS → FAIL",
          "PASS. Result：FAIL",
          ~s(PASS or "FAIL"),
          "PASS. Result: [FAIL]"
        ] do
      model = %Test{script: [reply, "FAIL: missing total"]}
      grader = Eval.judge(model: model, criteria: "Total", reasoning: false)
      report = Eval.run(target(), [Case.new("a", "go")], evaluators: [grader])

      assert [
               %{
                 passed: false,
                 grading: %{requests: 2},
                 scores: [%{passed: false, reason: "missing total"}]
               }
             ] = report.results
    end
  end

  test "a change of judge grammar is not attributed to the target" do
    for {reasoning, reply} <- [{true, "VERDICT: PASS"}, {false, "PASS"}] do
      model = %Test{label: reply}
      grader = Eval.judge(model: model, criteria: "Total", reasoning: reasoning)
      settings = ExAgent.new(model: model).model_settings

      previous =
        Eval.Provenance.evaluator_version(
          {:judge, 1},
          ["Total", settings, 16_000, nil, reasoning, model],
          nil,
          false
        )

      cases = [Case.new("a", "go")]
      before = Eval.run(target(), cases, evaluators: [%{grader | version: previous}])
      current = Eval.run(target(), cases, evaluators: [grader])

      assert %{changed_cases: ["a"], comparable_case_count: 0} =
               Report.compare(before, current)

      assert %{changed_cases: [], comparable_case_count: 1} = Report.compare(current, current)
    end
  end

  test "the judge's usage is the attempt's grading, apart from the target's" do
    # The second review answers the format reminder.
    reviewer = %Test{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: ["Looks right.", "Looks right.\nVERDICT: PASS"]
    }

    report =
      Eval.run(target(), [Case.new("a", "go")], evaluators: [judge(reviewer), Eval.contains()])

    assert [%{passed: true, input_tokens: 1, output_tokens: 1, grading: grading}] = report.results

    assert grading == %{
             input_tokens: 2,
             output_tokens: 2,
             token_coverage: @complete,
             requests: 2,
             request_coverage: :complete,
             cost_cents: nil,
             known_cost_cents: nil
           }

    assert report.summary.grading == grading
    assert report.summary.input_tokens == 1
    assert Report.format(report) =~ "Grading: 2 in / 2 out tokens, 2 requests"

    # Deterministic evaluators make no model requests.
    plain = Eval.run(target(), [Case.new("a", "go")], evaluators: [Eval.contains()])
    assert [%{grading: nil}] = plain.results
    assert plain.summary.grading == nil
    refute Report.format(plain) =~ "Grading"
  end

  test "unknown grading usage is never zero" do
    costed = Usage.normalized(%{input_tokens: 5, output_tokens: 2, total_cost: 0.01})

    evaluators = [
      # Reports a priced Usage without a request count.
      Eval.evaluator("priced", fn _ -> {true, nil, costed} end),
      # Grades with a model and reports nothing.
      Eval.evaluator("silent", fn _ -> true end, model: "test"),
      # A failed review without a partial result.
      Eval.evaluator("failed", fn _ ->
        {:error, "down", %ExAgent.RunError{reason: :boom, partial: nil}}
      end)
    ]

    report = Eval.run(target(), [Case.new("a", "go")], evaluators: evaluators)
    [%{grading: grading, scores: [_, _, failed]}] = report.results

    assert %{
             input_tokens: 5,
             output_tokens: 2,
             token_coverage: %{input: :partial, output: :partial},
             requests: 0,
             request_coverage: :unknown,
             cost_cents: nil,
             known_cost_cents: 1.0
           } = grading

    assert %{error: true, reason: "down"} = failed

    # A judge whose model reports no usage, and one whose scoring timed out.
    unmetered =
      Eval.run(target(), [Case.new("a", "go")],
        evaluators: [judge(%Test{script: [unmetered("VERDICT: PASS")]})]
      )

    assert [%{passed: true, grading: %{token_coverage: @unknown, request_coverage: :complete}}] =
             unmetered.results

    assert Report.format(unmetered) =~ "Grading: unknown in / unknown out tokens, 1 requests"

    slow = judge(%Test{script: [fn -> Process.sleep(1_000) && "VERDICT: PASS" end]})

    timed_out =
      Eval.run(target(), [Case.new("a", "go")], evaluators: [slow], evaluator_timeout: 20)

    assert [%{passed: false, grading: grading}] = timed_out.results
    assert grading == ExAgent.Eval.Accounting.unknown()

    # Usage that is not a result, an error or a Usage is a grading error.
    bad = Eval.evaluator("bad", fn _ -> {true, nil, %{input_tokens: 1}} end)

    assert [%{grading: nil, scores: [%{error: true, reason: "invalid evaluator usage" <> _}]}] =
             Eval.run(target(), [Case.new("a", "go")], evaluators: [bad]).results

    assert_raise ArgumentError, fn -> Eval.evaluator("x", & &1, model: 42) end
  end

  test "a judge on the target's model is reported and survives JSON" do
    cases = [Case.new("a", "go")]
    report = Eval.run(target(), cases, evaluators: [judge(%Test{label: "VERDICT: PASS"})])

    assert report.summary.warnings == [{:judge_same_model, "judge"}]
    assert Report.format(report) =~ ~s(Warning: evaluator "judge" grades with the target's model)

    {:ok, json} = Report.to_map(report, include_content: true)
    assert json["warnings"] == [%{"type" => "judge_same_model", "evaluator" => "judge"}]
    assert {:ok, loaded} = Report.from_map(json)
    assert loaded.summary == report.summary
    assert loaded.results == report.results

    for bad <- [
          put_in(json, ["warnings"], [%{"type" => "other", "evaluator" => "judge"}]),
          Map.delete(json, "warnings"),
          update_in(json, ["results", Access.at(0), "grading"], &Map.put(&1, "extra", 1))
        ],
        do: assert({:error, :invalid_report} = Report.from_map(bad))

    assert Eval.run(target(), cases, evaluators: [judge(%Grader{})]).summary.warnings == []

    fallback = ExAgent.Models.Fallback.new(models: [%Grader{}, %Test{}])
    shared = ExAgent.new(model: fallback)

    assert [_] =
             Eval.run(shared, cases, evaluators: [judge(%Test{label: "VERDICT: PASS"})]).summary.warnings

    function = fn input, opts -> ExAgent.run(target(), input, opts) end
    assert Eval.run(function, cases, evaluators: [judge(%Grader{})]).summary.warnings == []
  end

  test "calibration counts the confusion matrix of the labeled attempts" do
    verdicts = %{
      "a" => true,
      "b" => false,
      "c" => true,
      "d" => false,
      "e" => :skip,
      "f" => :error
    }

    grader =
      Eval.evaluator("grader", fn %{case: c} ->
        case verdicts[c.name] do
          :error -> {:error, "unreadable"}
          verdict -> {verdict, "said #{c.name}"}
        end
      end)

    target = fn
      "g", _ -> {:error, :boom}
      input, _ -> {:ok, %{output: input}}
    end

    cases = for name <- ~w(a b c d e f g), do: Case.new(name, name)
    report = Eval.run(target, cases, evaluators: [grader])

    labels = %{
      "a" => true,
      "b" => true,
      "c" => false,
      "d" => false,
      "e" => true,
      "f" => false,
      "g" => true
    }

    assert {:ok, calibration} = Eval.calibration(report, "grader", labels)

    assert %{
             n: 4,
             tp: 1,
             fn: 1,
             fp: 1,
             tn: 1,
             tpr: 0.5,
             tnr: 0.5,
             balanced_accuracy: 0.5,
             abstained: 1,
             grading_errors: 1,
             unscored: 1,
             method: "beta_uniform_v1",
             disagreements: [
               %{case: "b", attempt: 1, label: true, passed: false, reason: "said b"},
               %{case: "c", attempt: 1, label: false, passed: true, reason: "said c"}
             ]
           } = calibration

    # Beta(2, 2) has the CDF 3x^2 - 2x^3.
    {low, high} = calibration.tpr_interval
    assert_in_delta 3 * low ** 2 - 2 * low ** 3, 0.025, 1.0e-12
    assert_in_delta 3 * high ** 2 - 2 * high ** 3, 0.975, 1.0e-12
    assert calibration.tnr_interval == calibration.tpr_interval

    # Two hits and no miss: Beta(3, 1) has the CDF x^3.
    {:ok, lopsided} = Eval.calibration(report, "grader", %{"a" => true, "c" => true, "e" => true})

    assert %{tp: 2, fn: 0, tpr: 1.0, tnr: nil, balanced_accuracy: nil, tnr_interval: nil} =
             lopsided

    {low, high} = lopsided.tpr_interval
    assert_in_delta low, 0.025 ** (1 / 3), 1.0e-12
    assert_in_delta high, 0.975 ** (1 / 3), 1.0e-12
  end

  test "attempt labels override case labels, and bad labels are refused" do
    target = fn input, _ -> {:ok, %{output: input}} end
    grader = Eval.evaluator("grader", fn _ -> true end)
    report = Eval.run(target, [Case.new("a", "a")], evaluators: [grader], repeat: 2)

    assert {:ok, %{tp: 1, fp: 1, disagreements: [%{attempt: 2}]}} =
             Eval.calibration(report, "grader", %{"a" => true, {"a", 2} => false})

    assert {:error, {:unknown_evaluator, "judge"}} = Eval.calibration(report, "judge", %{})

    assert {:error, {:unknown_labels, [{"a", 3}, "z"]}} =
             Eval.calibration(report, "grader", %{"z" => true, {"a", 3} => true, "a" => true})

    for labels <- [%{"a" => :yes}, %{{"a", 0} => true}, %{a: true}] do
      assert_raise ArgumentError, fn -> Eval.calibration(report, "grader", labels) end
    end
  end
end
