defmodule ExAgent.EvalTest do
  use ExUnit.Case, async: true

  alias ExAgent.Eval
  alias ExAgent.Eval.{Case, Report}
  alias ExAgent.Message
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Test.DocumentationSnippet
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog, only: [with_log: 1]

  # Answers from the user's text: "capital of X" -> fixed answers.
  defp echo_model do
    %TestModel{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script:
        List.duplicate(
          fn messages, _ ->
            text =
              for %ExAgent.Message.Request{parts: parts} <- messages,
                  %Part.User{content: c} <- parts,
                  is_binary(c),
                  reduce: "",
                  do: (_ -> c)

            cond do
              text =~ "France" -> "The capital is Paris."
              text =~ "Spain" -> "The capital is Madrid."
              true -> "I don't know."
            end
          end,
          50
        )
    }
  end

  defp cases do
    [
      Case.new("france", "Capital of France?", expected: "Paris"),
      Case.new("spain", "Capital of Spain?", expected: "Madrid"),
      Case.new("peru", "Capital of Peru?", expected: "Lima")
    ]
  end

  test "scores each case and summarizes" do
    agent = ExAgent.new(model: echo_model())
    report = Eval.run(agent, cases(), evaluators: [Eval.contains(), Eval.matches(~r/capital/i)])

    assert %Report{results: [france, spain, peru], summary: summary} = report
    assert france.passed and spain.passed
    refute peru.passed

    assert [
             %{name: "contains", score: +0.0, passed: false, reason: "missing: Lima"},
             %{name: "matches", passed: false}
           ] = peru.scores

    assert summary.runs == 3
    assert summary.passed == 2
    assert_in_delta summary.pass_rate, 2 / 3, 1.0e-9
    assert summary.cases == %{"france" => 1.0, "spain" => 1.0, "peru" => 0.0}
    assert summary.evaluators["contains"].pass_rate == 2 / 3
    assert summary.input_tokens == 3
    assert summary.requests == 3
    assert summary.errors == 0
    assert is_integer(summary.duration_ms.p95)

    text = Report.format(report)
    assert text =~ "Eval: 2/3 passed (67%)"
    assert text =~ "FAIL peru #1: contains; matches"
    refute text =~ "Lima"
    assert Report.format(report, include_content: false) == text

    assert Report.format(report, include_content: true) =~
             "FAIL peru #1: contains (missing: Lima); matches"
  end

  test "the case scoring guide omits reviewer text unless the report opts in" do
    snippet = DocumentationSnippet.block("docs/guides/testing.md", "### Score a set of cases")
    marker = "QA_PRIVATE_REVIEW_TEXT"
    agent = ExAgent.new(model: %TestModel{label: "fixture answer"})
    reviewer = %TestModel{label: marker <> "\nVERDICT: FAIL"}

    text =
      capture_io(fn ->
        assert {_, bindings} =
                 DocumentationSnippet.eval(snippet, agent: agent, reviewer_model: reviewer)

        assert Report.format(bindings[:report], include_content: true) =~ marker
      end)

    assert text =~ "FAIL total #1"
    refute text =~ marker
  end

  test "format keeps later failures readable after a non-UTF-8 evaluator reason" do
    stderr = <<"read ", 255, " receipt">>

    target = fn
      "unavailable", _ -> {:error, stderr}
      input, _ -> {:ok, %{output: input}}
    end

    check =
      Eval.evaluator("receipt", fn
        %{output: "unreadable"} -> {false, stderr}
        %{output: "incomplete"} -> {false, "missing total"}
      end)

    cases = for input <- ~w(unavailable unreadable incomplete), do: Case.new(input, input)
    report = Eval.run(target, cases, evaluators: [check])
    assert [%{error: ^stderr}, %{scores: [%{reason: ^stderr}]}, _] = report.results

    text = Report.format(report)
    assert String.valid?(text)
    assert text =~ "operation_failed"
    refute text =~ "receipt ("
    refute text =~ "missing total"

    text = Report.format(report, include_content: true)
    assert String.valid?(text)

    assert text =~
             "FAIL unreadable #1: receipt (read � receipt)\n  FAIL incomplete #1: receipt (missing total)"
  end

  test "formatted pass rates distinguish near-perfect and near-zero suites" do
    target = fn input, _ -> {:ok, %{output: input}} end

    for {passed, percentage} <- [{399, ">99%"}, {1, "<1%"}] do
      cases =
        for i <- 1..400,
            do: Case.new("case-#{i}", if(i <= passed, do: "yes", else: "no"), expected: "yes")

      report = Eval.run(target, cases, evaluators: [Eval.equals()])
      text = Report.format(report)

      assert text =~ "#{passed}/400 passed (#{percentage})"
      assert text =~ "equals: pass #{percentage},"
    end
  end

  test "repeated evaluator names are rejected before the target runs" do
    checks = [Eval.matches(~r/yes/), Eval.matches(~r/no/), Eval.contains(), Eval.contains()]
    target = fn _input, _opts -> flunk("target ran with ambiguous evaluator names") end

    error =
      assert_raise ArgumentError, fn ->
        Eval.run(target, [Case.new("answer", "yes", expected: "yes")], evaluators: checks)
      end

    assert error.message =~ ~s(["contains", "matches"])
    assert error.message =~ "distinct :name"
  end

  test "distinct names keep independent rates for two criteria of the same type" do
    checks = [Eval.matches(~r/yes/, name: "affirmative"), Eval.matches(~r/no/, name: "negative")]

    {report, log} =
      with_log(fn ->
        Eval.run(fn input, _ -> {:ok, %{output: input}} end, [Case.new("answer", "yes")],
          evaluators: checks
        )
      end)

    refute log =~ "ExAgent.Eval groups scores"

    assert %{"affirmative" => %{pass_rate: 1.0}, "negative" => %{pass_rate: +0.0}} =
             report.summary.evaluators
  end

  test "reports distinguish a grading error from a negative score with the same reason" do
    reason = "reviewer unavailable"
    grade = Eval.evaluator("criterion", fn %{output: outcome} -> {outcome, reason} end)
    cases = [Case.new("rejected", false), Case.new("ungraded", :error)]
    report = Eval.run(fn input, _ -> {:ok, %{output: input}} end, cases, evaluators: [grade])

    assert [%{passed: false, scores: [rejected]}, %{passed: false, scores: [ungraded]}] =
             report.results

    assert %{reason: ^reason, score: +0.0} = rejected
    refute Map.has_key?(rejected, :error)
    assert ungraded == Map.put(rejected, :error, true)
    assert report.summary.errors == 0
    assert report.summary.grading_error_runs == 1

    assert %{scored: 2, errors: 1, mean: +0.0, pass_rate: +0.0} =
             report.summary.evaluators["criterion"]

    assert Report.format(report) =~ "grading errors 1"
    assert Report.format(report) =~ "runs with grading errors: 1"
  end

  test "an evaluator that wraps an explained score again records a grading error" do
    target = fn input, _opts -> {:ok, %{output: input}} end

    cases =
      for {name, value} <- [
            {"pass", {{true, "inner"}, "outer"}},
            {"skip", {{:skip, "inner"}, "outer"}},
            {"zero", {{false, "inner"}, nil}},
            {"error", {{:error, "inner"}, "outer"}}
          ],
          do: Case.new(name, value)

    controls = [
      Case.new("flat skip", {:skip, "missing reference"}),
      Case.new("flat pass", {1, nil})
    ]

    for threshold <- [0, 1] do
      check = Eval.evaluator("grade", & &1.output, threshold: threshold)
      report = Eval.run(target, cases ++ controls, evaluators: [check])

      assert %{passed: 1, errors: 0, all_skipped_runs: 1} = report.summary
      assert %{scored: 5, errors: 4} = report.summary.evaluators["grade"]
      assert Report.format(report) =~ "grading errors 4"

      {invalid, [skip, pass]} = Enum.split(report.results, length(cases))
      refute skip.passed
      assert [%{passed: nil, score: nil, reason: "missing reference"}] = skip.scores
      assert [%{passed: true, score: 1.0, reason: nil}] = pass.scores

      for result <- invalid do
        assert [%{passed: false, error: true, score: +0.0, reason: reason}] = result.scores
        assert "invalid evaluator result: " <> _ = reason
      end
    end
  end

  test "a judge at threshold zero requires a verdict" do
    for {script, passed, errors} <- [
          {["PASS"], true, 0},
          {["FAIL: wrong"], true, 0},
          {["undecided", "still undecided"], false, 1}
        ] do
      judge =
        Eval.judge(
          reasoning: false,
          model: %TestModel{script: script},
          criteria: "Check the answer"
        )

      report =
        Eval.run(fn _, _ -> {:ok, %{output: "answer"}} end, [Case.new("one", "task")],
          evaluators: [%{judge | threshold: 0}]
        )

      assert [%{passed: ^passed, scores: [score]}] = report.results
      assert Map.get(score, :error) == true == (errors == 1)
      assert report.summary.evaluators["judge"].errors == errors
    end
  end

  test "a missing expectation exposes all-skipped attempts alongside the pass rate" do
    target = fn _, _ -> {:ok, %{output: "B"}} end
    options = [evaluators: [Eval.equals(), Eval.contains()], repeat: 2]
    base = Eval.run(target, [Case.new("answer", "A?", expected: "A")], options)
    candidate = Eval.run(target, [Case.new("answer", "A?")], options)

    assert base.summary.all_skipped_runs == 0
    assert candidate.summary.pass_rate == 0.0
    assert candidate.summary.all_skipped_runs == 2

    assert %{common_case_pass_rate_delta: +0.0, changed_cases: ["answer"], improved: []} =
             Report.compare(base, candidate)

    assert Report.format(candidate) =~ "Runs where every evaluator skipped: 2"
  end

  test "CI can require a named criterion to score every attempt" do
    target = fn _, _ -> {:ok, %{output: "Berlin"}} end
    capital = Eval.equals(name: "capital")
    nonempty = Eval.matches(~r/\S/, name: "nonempty")
    paris = Case.new("france", "France?", expected: "Paris")
    berlin = Case.new("germany", "Germany?", expected: "Berlin")
    missing = Case.new("france", "France?")

    for {cases, evaluators, scored, complete?, pass_rate} <- [
          {[paris, berlin], [capital, nonempty], 4, true, 0.5},
          {[missing, berlin], [capital, nonempty], 2, false, 1.0},
          {[missing], [capital, nonempty], nil, false, 1.0},
          {[berlin], [nonempty], nil, false, 1.0}
        ] do
      report = Eval.run(target, cases, evaluators: evaluators, repeat: 2)
      observed = report.summary.evaluators["capital"][:scored]
      every_attempt_scored? = observed == report.summary.runs
      assert observed == scored
      assert every_attempt_scored? == complete?
      assert report.summary.pass_rate == pass_rate
      assert report.summary.all_skipped_runs == 0
    end
  end

  test "format counts skipped evaluations by name, including criteria that never scored" do
    target = fn
      "offline", _ -> {:error, :unavailable}
      input, _ -> {:ok, %{output: input}}
    end

    checks = [Eval.contains(name: "terms"), Eval.equals(name: "capital"), Eval.matches(~r/Paris/)]
    known = Case.new("known", "Paris", expected: "Paris")
    missing = Case.new("missing", "Paris")
    blank = Case.new("blank", "Paris", expected: "")
    offline = Case.new("offline", "offline")

    for {cases, lines} <- [
          {[known, missing, blank], ["Skipped evaluations: capital (2), terms (4)"]},
          {[missing], ["Skipped evaluations: capital (2), terms (2)"]},
          {[offline], []},
          {[known], []}
        ] do
      report = Eval.run(target, cases, evaluators: checks, repeat: 2)
      text = Report.format(report)

      assert Enum.filter(
               String.split(text, "\n"),
               &String.starts_with?(&1, "Skipped evaluations")
             ) == lines
    end
  end

  test "judge rejects ambiguous reviewer settings before building the reviewer" do
    reviewer = echo_model()
    required = [model: reviewer, criteria: "Check the answer"]

    for {extra, key} <- [
          {[max_transcript_byte: 1_024], :max_transcript_byte},
          {[max_transcript_bytes: 16_000, max_transcript_bytes: 1_024], :max_transcript_bytes},
          {[step: "left", step: "right"], :step},
          {[model: reviewer], :model}
        ] do
      assert_raise ArgumentError,
                   "unknown or duplicate Eval.judge options: #{inspect([key])}",
                   fn ->
                     Eval.judge(required ++ extra)
                   end
    end

    assert_raise ArgumentError,
                 "Eval.judge :step must be a UTF-8 step ID of 1 to 512 bytes",
                 fn ->
                   Eval.judge(required ++ [step: nil])
                 end
  end

  test "matches rejects unknown and duplicate metric names at construction" do
    for {opts, key} <- [{[nmae: "required"], :nmae}, {[name: "control", name: "required"], :name}] do
      assert_raise ArgumentError,
                   "unknown or duplicate Eval.matches options: #{inspect([key])}",
                   fn ->
                     Eval.matches(~r/yes/, opts)
                   end
    end
  end

  test "text evaluators reject ambiguous options when constructed" do
    for {name, build} <- [{"Eval.equals", &Eval.equals/1}, {"Eval.contains", &Eval.contains/1}],
        {opts, message} <- [
          {[trimm: false], "unknown or duplicate #{name} options: [:trimm]"},
          {[case_sensitve: true], "unknown or duplicate #{name} options: [:case_sensitve]"},
          {[trim: true, trim: false], "unknown or duplicate #{name} options: [:trim]"},
          {[trim: "false"], "#{name} :trim must be a boolean"},
          {[case_sensitive: nil], "#{name} :case_sensitive must be a boolean"},
          {[{"trim", false}], "#{name} options must be a keyword list"}
        ] do
      assert_raise ArgumentError, message, fn -> build.(opts) end
    end

    assert_raise ArgumentError, "unknown or duplicate Eval.contains options: [:threshold]", fn ->
      Eval.contains(threshold: 0.5, threshold: 1.0)
    end
  end

  test "case-insensitive text grades use Unicode case folding" do
    target = fn answer, _ -> {:ok, %{output: answer}} end

    for {answer, expected, evaluator, score, reason} <- [
          {"STRASSE", "Straße", Eval.equals(case_sensitive: false), 1.0, nil},
          {"ΟΣ", "ος", Eval.equals(case_sensitive: false), 1.0, nil},
          {"Auf der Straße.", ["STRASSE", "Baum"], Eval.contains(), 0.5, "missing: Baum"},
          {"ß", "s", Eval.contains(), 1.0, nil},
          {"Straße", "STRASSE", Eval.equals(), 0.0, nil},
          {"É", "e\u0301", Eval.equals(case_sensitive: false), 0.0, nil},
          {<<"Straße", 255>>, "Straße", Eval.contains(), 1.0, nil}
        ] do
      report =
        Eval.run(target, [Case.new("answer", answer, expected: expected)],
          evaluators: [evaluator]
        )

      assert [%{output: ^answer, scores: [%{score: ^score, reason: ^reason}]}] = report.results
    end
  end

  test "contains scores only nonempty search terms after normalization" do
    target = fn answer, _ -> {:ok, %{output: answer}} end

    for {answer, expected, opts, score, passed, reason, skipped} <- [
          {"Berlin", "", [], nil, nil, nil, 1},
          {"Berlin", "   ", [], nil, nil, nil, 1},
          {%{"city" => "Berlin"}, ["  ", ""], [], nil, nil, nil, 1},
          {nil, [], [], nil, nil, nil, 1},
          {%{"city" => "Berlin"}, ["Paris"], [], 0.0, false, "output is not text", 0},
          {%{"city" => "Berlin"}, [" "], [trim: false], 0.0, false, "output is not text", 0},
          {"Berlin", [" ", "Paris"], [threshold: 0.5], 0.0, false, "missing: Paris", 0},
          {"France", [" ", "  Paris", "FRANCE"], [], 0.5, false, "missing:   Paris", 0},
          {"New York", " ", [trim: false], 1.0, true, nil, 0},
          {"Berlin", " ", [trim: false], 0.0, false, "missing:  ", 0}
        ] do
      report =
        Eval.run(target, [Case.new("capital", answer, expected: expected)],
          evaluators: [Eval.contains(opts)]
        )

      assert [%{scores: [%{score: ^score, passed: ^passed, reason: ^reason}]}] = report.results
      assert report.summary.all_skipped_runs == skipped
    end
  end

  test "contains distinguishes an invalid reference from a non-text answer" do
    cases = [
      Case.new("bad reference", "Paris", expected: %{}),
      Case.new("wrong answer", 42, expected: "Paris")
    ]

    target = fn input, _ -> {:ok, %{output: input}} end
    report = Eval.run(target, cases, evaluators: [Eval.contains(threshold: 0)])

    assert [%{passed: false, scores: [%{error: true}]}, %{passed: true, scores: [wrong]}] =
             report.results

    assert wrong.reason == "output is not text"
    refute Map.has_key?(wrong, :error)
    assert report.summary.evaluators["contains"].errors == 1
  end

  test "target errors, absent evaluators and partially scored attempts do not count as all skipped" do
    target = fn
      "error", _ -> {:error, :unavailable}
      input, _ -> {:ok, %{output: input}}
    end

    cases = [Case.new("error", "error"), Case.new("answer", "A")]

    for options <- [[], [evaluators: [Eval.equals(), Eval.matches(~r/A/)]]] do
      report = Eval.run(target, cases, options)
      assert report.summary.errors == 1
      assert report.summary.all_skipped_runs == 0
      refute Report.format(report) =~ "every evaluator skipped"
    end
  end

  test "a function target can report workflow success, and :completed is not a status" do
    target = fn status, _ -> {:ok, %{output: "ok", status: status}} end
    cases = [Case.new("workflow", :succeeded), Case.new("custom status", :completed)]

    assert [%{run_status: :succeeded}, %{run_status: nil}] = Eval.run(target, cases).results
  end

  test "report rows release larger target and reviewer buffers without changing the grade" do
    text = :binary.copy("a", 160)
    padding = :binary.copy(" ", 140_000)
    padded = padding <> text <> padding
    slice = String.trim(padded)
    assert :binary.referenced_byte_size(slice) > byte_size(text)

    graders = [
      Eval.judge(
        model: %TestModel{script: ["PASS: " <> padded]},
        criteria: "Check the answer",
        reasoning: false
      ),
      Eval.judge(
        model: %TestModel{script: [padded <> "\nVERDICT: FAIL"]},
        name: "second",
        criteria: "Check the answer"
      ),
      Eval.evaluator(slice, fn _ -> {:skip, slice} end, version: slice),
      Eval.evaluator("error", fn _ -> {:error, slice} end)
    ]

    target = fn
      :ok, _ -> {:ok, %{output: %{value: [slice]}}}
      :error, _ -> {:error, {:target, slice}}
    end

    cases = [Case.new(slice, :ok), Case.new("error", :error)]

    for {evaluators, grades} <- [{[], []}, {graders, [true, false, nil, false]}] do
      report = Eval.run(target, cases, evaluators: evaluators)

      assert [%{output: %{value: [value]}, scores: scores}, %{error: {:target, cause}}] =
               report.results

      assert Enum.map(scores, & &1.passed) == grades
      assert [%{name: name}, _] = report.cases
      assert :binary.referenced_byte_size(name) == byte_size(text)

      for %{name: ^text, version: version} = evaluator <- report.evaluators do
        assert :binary.referenced_byte_size(evaluator.name) == byte_size(text)
        assert :binary.referenced_byte_size(version) == byte_size(text)
      end

      for retained <- [value, cause | Enum.map(scores, & &1.reason)] do
        assert retained == text
        assert :binary.referenced_byte_size(retained) == byte_size(text)
      end
    end
  end

  test "content previews do not keep an encoded report or its enclosing buffer alive" do
    text = :binary.copy("b", 160)
    evaluator = Eval.evaluator("grade", fn _ -> {true, text} end)
    target = fn _, _ -> {:ok, %{output: text}} end
    report = Eval.run(target, [Case.new("ok", "?")], evaluators: [evaluator])
    assert {:ok, doc} = Report.to_map(report, include_content: true)
    [row] = doc["results"]
    [grade] = row["scores"]

    json = Jason.encode!(doc)
    buffer = json <> :binary.copy(" ", 140_000)
    imported = Jason.decode!(binary_part(buffer, 0, byte_size(json)))

    assert {:ok, %{results: [%{output: output, scores: [%{reason: reason}]}]} = restored} =
             Report.from_map(imported)

    assert {:ok, ^doc} = Report.to_map(restored, include_content: true)

    for retained <- [row["output_preview"], grade["reason"], output, reason] do
      assert retained == text
      assert :binary.referenced_byte_size(retained) == byte_size(text)
    end
  end

  test "a failed grading batch preserves only the paused target's logical ID in the report" do
    id = :binary.copy("a", 512)
    slice = binary_part(id <> :binary.copy("x", 4096), 0, 512)
    target = fn _, _ -> {:ok, %{output: nil, status: :paused, continuation: %{id: slice}}} end
    grader = Eval.evaluator("interrupted", fn _ -> Process.exit(self(), :kill) end)
    report = Eval.run(target, [Case.new("approval", "?")], evaluators: [grader])

    assert [%{passed: false, continuation_id: ^id, scores: [%{error: true}]} = row] =
             report.results

    assert :binary.referenced_byte_size(row.continuation_id) == byte_size(id)
    refute Report.format(report) =~ id
  end

  test "only a successful pause with a valid continuation ID contributes a locator" do
    for {status, reference} <- [
          {:paused, nil},
          {:paused, %{}},
          {:paused, %{id: ""}},
          {:paused, %{id: <<255>>}},
          {:paused, %{id: :binary.copy("a", 513)}},
          {:succeeded, %{id: "previous"}}
        ] do
      target = fn _, _ -> {:ok, %{output: nil, status: status, continuation: reference}} end
      assert [%{continuation_id: nil}] = Eval.run(target, [Case.new("case", "?")]).results
    end

    target = fn _, _ ->
      {:error,
       %ExAgent.RunError{reason: :failed, partial: %{status: :paused, continuation: %{id: "old"}}}}
    end

    assert [%{error: :failed, continuation_id: nil}] =
             Eval.run(target, [Case.new("case", "?")]).results
  end

  test "repeat, concurrency, custom evaluators, thresholds and skip" do
    counter = :counters.new(1, [])

    target = fn input, opts ->
      :counters.add(counter, 1, 1)
      assert opts[:deps] == %{tenant: "t1"}
      ExAgent.run(ExAgent.new(model: echo_model()), input, opts)
    end

    length_score =
      Eval.evaluator("short", fn %{output: o} -> {min(1.0, 20 / String.length(o)), "len"} end,
        threshold: 0.9
      )

    skipper = Eval.evaluator("skips", fn _ -> :skip end)

    report =
      Eval.run(target, cases(),
        evaluators: [length_score, skipper],
        repeat: 2,
        concurrency: 3,
        run_opts: [deps: %{tenant: "t1"}]
      )

    assert :counters.get(counter, 1) == 6
    assert length(report.results) == 6

    assert Enum.map(report.results, &{&1.case, &1.attempt}) |> Enum.take(2) == [
             {"france", 1},
             {"france", 2}
           ]

    # "The capital is Paris." is 21 characters: 20/21 >= 0.9.
    assert Enum.all?(report.results, & &1.passed)
    assert %{name: "skips", score: nil, passed: nil} = Enum.at(hd(report.results).scores, 1)
    refute Map.has_key?(report.summary.evaluators, "skips")
  end

  test "an unscored suite releases completed histories before the final target finishes" do
    owner = self()
    bytes = 1_048_589
    suite = for i <- 1..14, do: Case.new("case-#{i}", Integer.to_string(i))

    target = fn
      "14", _ ->
        send(owner, {:last_case, self()})
        receive do: (:finish -> {:ok, %{output: "done"}})

      "13", _ ->
        {:ok, %{output: "ok"}}

      input, _ ->
        history = :binary.copy(<<String.to_integer(input)>>, bytes)
        {:ok, %{output: "ok", messages: [history]}}
    end

    runner = Task.async(fn -> Eval.run(target, suite, concurrency: 1) end)
    assert_receive {:last_case, worker}, 5_000
    :erlang.garbage_collect(runner.pid)
    {:binary, refs} = Process.info(runner.pid, :binary)
    send(worker, :finish)

    assert %{runs: 14, errors: 0, grading_coverage: %{scored: 0, total: 14}} =
             Task.await(runner).summary

    refute Enum.any?(refs, fn {_, size, _} -> size == bytes end)
  end

  test "unscored attempts waiting behind a slow first case keep only report data" do
    owner = self()
    bytes = 1_000_231
    suite = for i <- 1..24, do: Case.new("case-#{i}", Integer.to_string(i))

    target = fn input, _ ->
      if input in ["1", "24"] do
        send(owner, {:waiting, input, self()})
        receive do: (:finish -> :ok)
      end

      history = :binary.copy(<<String.to_integer(input)>>, bytes)

      {:ok,
       %{
         output: input,
         status: :succeeded,
         usage: %{input_tokens: 5, output_tokens: 3},
         usage_status: :partial,
         request_count: 2,
         tool_calls: 1,
         cost_cents: 0.25,
         messages: [history],
         new_messages: [history]
       }}
    end

    runner = Task.async(fn -> Eval.run(target, suite, concurrency: 2) end)
    assert_receive {:waiting, "1", first}, 5_000
    assert_receive {:waiting, "24", last}, 5_000
    :erlang.garbage_collect(runner.pid)
    {:binary, refs} = Process.info(runner.pid, :binary)
    send(first, :finish)
    send(last, :finish)
    report = Task.await(runner)

    refute Enum.any?(refs, fn {_, size, _} -> size == bytes end)
    assert %{runs: 24, errors: 0, grading_coverage: %{scored: 0, total: 24}} = report.summary
    assert Enum.map(report.results, & &1.output) == Enum.map(suite, & &1.input)

    assert Enum.all?(report.results, fn r ->
             r.scores == [] and r.run_status == :succeeded and r.requests == 2 and
               r.input_tokens == 5 and r.output_tokens == 3 and r.tool_calls == 1 and
               r.cost_cents == 0.25 and r.token_coverage == %{input: :partial, output: :partial}
           end)
  end

  test "a scored suite releases failed histories and preserves their metrics" do
    owner = self()
    bytes = 262_147
    failures = for i <- 1..8, do: Case.new("failure-#{i}", i)

    target = fn
      :ok, _ ->
        {:ok, %{output: "done", private: "for the evaluator"}}

      i, _ ->
        partial = %{
          status: :failed,
          messages: [:binary.copy(<<i>>, bytes)],
          request_count: 1,
          usage: %{input_tokens: 3, output_tokens: 1},
          cost_cents: 2
        }

        {:error, %ExAgent.RunError{reason: :unavailable, partial: partial}}
    end

    evaluator =
      Eval.evaluator("check", fn %{result: result} ->
        send(owner, {:scoring, self(), result.private})
        receive do: (:finish -> true)
      end)

    runner =
      Task.async(fn ->
        Eval.run(target, [Case.new("success", :ok) | failures],
          evaluators: [evaluator],
          concurrency: 1
        )
      end)

    assert_receive {:scoring, worker, "for the evaluator"}, 5_000
    :erlang.garbage_collect(runner.pid)
    {:binary, refs} = Process.info(runner.pid, :binary)
    send(worker, :finish)
    report = Task.await(runner)

    refute Enum.any?(refs, fn {_, size, _} -> size == bytes end)

    assert %{
             passed: 1,
             errors: 8,
             requests: 8,
             input_tokens: 24,
             output_tokens: 8,
             known_cost_cents: 16
           } = report.summary

    assert Enum.all?(
             tl(report.results),
             &(&1.scores == [] and &1.error == :unavailable and &1.run_status == :failed)
           )
  end

  test "scoring the last case releases the private histories of previously graded cases" do
    owner = self()
    bytes = 262_147
    cases = for i <- 1..8, do: Case.new("case #{i}", i)

    target = fn i, _ ->
      {:ok, %{output: i, history: :binary.copy(<<i>>, bytes)}}
    end

    grader =
      Eval.evaluator("read history", fn %{output: i, result: %{history: history}} ->
        if i == 8 do
          send(owner, {:last_grader, self()})
          receive do: (:finish -> :ok)
        end

        byte_size(history) == bytes and :binary.first(history) == i
      end)

    runner = Task.async(fn -> Eval.run(target, cases, evaluators: [grader], concurrency: 1) end)
    assert_receive {:last_grader, grader_pid}, 5000
    :erlang.garbage_collect(runner.pid)
    {:binary, refs} = Process.info(runner.pid, :binary)
    send(grader_pid, :finish)
    report = Task.await(runner)

    assert Enum.count(refs, fn {_, size, _} -> size == bytes end) <= 1
    assert Enum.map(report.results, & &1.output) == Enum.to_list(1..8)
    assert %{passed: 8, evaluators: %{"read history" => %{scored: 8, errors: 0}}} = report.summary
  end

  test "unscored suites preserve ordered repeats and partial usage across target failures" do
    target = fn
      "ok", _ ->
        {:ok, %{output: "ok", usage: %{input_tokens: 5}}}

      "error", _ ->
        {:error, :bad}

      "partial", _ ->
        {:error, %ExAgent.RunError{reason: :budget, partial: %{usage: %{input_tokens: 3}}}}

      "raise", _ ->
        raise "oops"

      "throw", _ ->
        throw(:oops)

      "exit", _ ->
        exit(:oops)

      "timeout", _ ->
        Process.sleep(:infinity)
    end

    errors = [nil, :bad, :budget, {:raised, "oops"}, {:throw, :oops}, {:exit, :oops}, :timeout]
    names = ~w(ok error partial raise throw exit timeout)
    report = Eval.run(target, Enum.map(names, &Case.new(&1, &1)), repeat: 2, timeout: 100)

    assert Enum.map(report.results, &{&1.case, &1.attempt, &1.error}) ==
             for(
               {name, error} <- Enum.zip(names, errors),
               attempt <- 1..2,
               do: {name, attempt, error}
             )

    assert Enum.all?(report.results, &(&1.scores == []))
    assert %{passed: 0, grading_coverage: %{scored: 0, total: 2}} = report.summary
    assert report.summary.errors == 12
    assert report.summary.input_tokens == 16
  end

  test "failed, raising and slow runs fail without stopping the eval" do
    target = fn
      "boom", _ -> raise "exploded"
      "slow", _ -> Process.sleep(1_000)
      "error", _ -> {:error, :nope}
      "odd", _ -> :what
      input, opts -> ExAgent.run(ExAgent.new(model: echo_model()), input, opts)
    end

    bad_evaluator = Eval.evaluator("raises", fn _ -> raise "eval bug" end)

    report =
      Eval.run(
        target,
        [
          Case.new("boom", "boom"),
          Case.new("slow", "slow"),
          Case.new("error", "error"),
          Case.new("odd", "odd"),
          Case.new("ok", "Capital of France?")
        ],
        evaluators: [bad_evaluator],
        timeout: 200
      )

    assert [boom, slow, error, odd, ok] = report.results
    assert {:raised, "exploded"} = boom.error
    assert slow.error == :timeout
    assert error.error == :nope
    assert :invalid_target_result = odd.error

    assert [%{name: "raises", score: +0.0, passed: false, reason: "evaluator raised: eval bug"}] =
             ok.scores

    refute Enum.any?(report.results, & &1.passed)
    assert report.summary.errors == 4
    assert report.summary.cost_cents == nil
  end

  test "equals and tool_called" do
    lookup = ExAgent.Tool.new(name: "lookup", call: fn _ctx, _args -> "found" end)

    script = [
      {:tool_calls,
       [%Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: %{"id" => "7"}}]},
      "  ok  "
    ]

    agent = ExAgent.new(model: %TestModel{script: script}, tools: [lookup])

    report =
      Eval.run(agent, [Case.new("one", "go", expected: "OK")],
        evaluators: [
          Eval.equals(case_sensitive: false),
          Eval.tool_called("lookup", args: &(&1["id"] == "7"), times: 1),
          Eval.tool_called("delete")
        ]
      )

    assert [%{passed: true}, %{passed: true}, %{passed: false, reason: "called 0 times"}] =
             hd(report.results).scores
  end

  test "the console report preserves small estimated costs and exact integer totals" do
    response = %Message.Response{
      finish_reason: :stop,
      parts: [%Part.Text{content: "ok"}],
      usage: %Message.Usage{input_tokens: 2, output_tokens: 0}
    }

    agent = ExAgent.new(model: %TestModel{script: [response]})
    price = ExAgent.CostGuard.estimator(%{input_per_1k_cents: 1})
    cases = [Case.new("read", "read")]

    for {repeat, cents} <- [{1, 0.002}, {2, 0.004}] do
      report = Eval.run(agent, cases, repeat: repeat, run_opts: [estimate_cost: price])
      assert report.summary.cost_cents == cents
      [header | _] = String.split(Report.format(report), "\n")
      assert String.ends_with?(header, ", #{cents} cents")
    end

    for {cost, display} <- [{9_007_199_254_740_993, "9007199254740993"}, {12.345, "12.35"}] do
      report = Eval.run(fn _, _ -> {:ok, %{output: "ok", cost_cents: cost}} end, cases)
      assert String.ends_with?(Report.format(report), ", #{display} cents")
    end
  end

  test "mixed cost coverage keeps one known subtotal per run" do
    partial = fn cents ->
      %{
        usage: %{
          accounting: %{"cost" => %{"availability" => "partial", "subtotal_cents" => cents}}
        }
      }
    end

    costs = %{
      "priced" => Map.put(partial.(2), :cost_cents, 2),
      "partial" => partial.(12),
      "missing" => %{},
      "zero" => partial.(0)
    }

    target = fn input, _ -> {:ok, Map.put(Map.fetch!(costs, input), :output, "done")} end
    run = fn names -> Eval.run(target, Enum.map(names, &Case.new(&1, &1))) end

    report = run.(["priced", "partial", "missing"])
    assert Enum.map(report.results, & &1.known_cost_cents) == [2, 12, nil]
    assert report.summary.cost_cents == nil
    assert report.summary.known_cost_cents == 14
    assert Report.format(report) =~ "known subtotal 14 cents (partial)"

    assert %{cost_cents: nil, known_cost_cents: 0} = run.(["zero"]).summary
    assert %{cost_cents: nil, known_cost_cents: nil} = run.(["missing"]).summary
  end

  test "tool_called rejects malformed call-count criteria at construction" do
    count_error = "Eval.tool_called :times must be nil or a non-negative integer"
    filter_error = "Eval.tool_called :args must be a function of arity 1"
    step_error = "Eval.tool_called :step must be a UTF-8 step ID of 1 to 512 bytes"

    for {opts, message} <- [
          {[{"times", 0}], "Eval.tool_called options must be a keyword list"},
          {[time: 0], "unknown or duplicate Eval.tool_called options: [:time]"},
          {[arg: fn _ -> true end], "unknown or duplicate Eval.tool_called options: [:arg]"},
          {[times: 1, times: 0], "unknown or duplicate Eval.tool_called options: [:times]"},
          {[times: false], count_error},
          {[times: -1], count_error},
          {[times: 1.0], count_error},
          {[step: nil], step_error},
          {[step: :A], step_error},
          {[step: ""], step_error},
          {[step: <<255>>], step_error},
          {[step: String.duplicate("x", 513)], step_error},
          {[status: :ok], "Eval.tool_called :status must be a ToolReturn status"},
          {[status: nil], "Eval.tool_called :status must be a ToolReturn status"},
          {[args: "private filter"], filter_error},
          {[args: fn _, _ -> true end], filter_error},
          {[args: nil], filter_error}
        ] do
      assert_raise ArgumentError, message, fn -> Eval.tool_called("publish", opts) end
    end

    assert %Eval.Evaluator{} = Eval.tool_called("publish", times: nil)
  end

  test "tool_called counts absent arguments as the empty map received by the tool" do
    owner = self()

    clock =
      ExAgent.Tool.new(
        name: "clock",
        takes_ctx: false,
        call: fn args ->
          send(owner, {:executed, args})
          "noon"
        end
      )

    call = %Part.ToolCall{tool_name: "clock", tool_call_id: "1", args: nil}
    model = %TestModel{script: [{:tool_calls, [call]}, "done"]}
    check = Eval.tool_called("clock", times: 1, args: &(&1 === %{}))

    report =
      Eval.run(ExAgent.new(model: model, tools: [clock]), [Case.new("clock", "go")],
        evaluators: [check]
      )

    assert_receive {:executed, args}
    assert args == %{}
    assert [%{passed: true, scores: [%{passed: true, reason: "called 1 times"}]}] = report.results
  end

  test "tool_called counts emitted calls with malformed arguments unless a filter is supplied" do
    executions = :atomics.new(1, [])

    lookup =
      ExAgent.Tool.new(name: "lookup", call: fn _, _ -> :atomics.add_get(executions, 1, 1) end)

    target = fn input, opts ->
      script =
        case input do
          "no call" ->
            ["done"]

          args ->
            [
              {:tool_calls, [%Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: args}]},
              "done"
            ]
        end

      ExAgent.run(ExAgent.new(model: %TestModel{script: script}, tools: [lookup]), "go", opts)
    end

    cases = Enum.map(["no call", "{", "[]"], &Case.new(&1, &1))

    report =
      Eval.run(target, cases,
        evaluators: [
          Eval.tool_called("lookup", times: 0, name: "none"),
          Eval.tool_called("lookup", times: 1, name: "one"),
          Eval.tool_called("lookup", args: fn _ -> true end, times: 0, name: "no decoded calls")
        ]
      )

    assert Enum.map(report.results, fn row -> {row.case, Enum.map(row.scores, & &1.passed)} end) ==
             [
               {"no call", [true, false, true]},
               {"{", [false, true, true]},
               {"[]", [false, true, true]}
             ]

    assert :atomics.get(executions, 1) == 0
  end

  test "tool_called skips a non-object argument without applying the argument filter" do
    call = %Part.ToolCall{tool_name: "clock", tool_call_id: "1", args: "[]"}
    response = ExAgent.Message.new_response([call])

    check =
      Eval.tool_called("clock", times: 0, args: fn _ -> raise "invalid args reached filter" end)

    target = fn _, _ -> {:ok, %{output: "done", new_messages: [response]}} end
    report = Eval.run(target, [Case.new("clock", "go")], evaluators: [check])
    assert [%{passed: true, scores: [%{reason: "called 0 times"}]}] = report.results
  end

  test "tool_called matches each recorded return to its call in the same response batch" do
    call = fn id, args -> %Part.ToolCall{tool_name: "lookup", tool_call_id: id, args: args} end

    reply = fn id, status ->
      %Part.ToolReturn{tool_name: "lookup", tool_call_id: id, status: status, content: "receipt"}
    end

    history = [
      Message.new_response([
        call.("a", %{"id" => 1}),
        call.("b", %{"id" => 2}),
        call.("old", %{})
      ]),
      Message.new_request([%{reply.("b", :failed) | tool_name: "other"}, reply.("b", :denied)]),
      Message.new_request([
        reply.("a", :succeeded),
        reply.("a", :denied),
        %Part.User{content: "new lookup"},
        reply.("old", :succeeded)
      ]),
      Message.new_response([call.("a", %{"id" => 3}), call.("b", "{")]),
      Message.new_request([
        reply.("old", :succeeded),
        %Part.Retry{tool_name: "lookup", tool_call_id: "a", content: "try again"},
        reply.("a", :succeeded),
        reply.("b", :validation_error)
      ])
    ]

    assert {:ok, restored} = history |> Message.to_json() |> Message.from_json()
    target = fn _, _ -> {:ok, %{output: "done", new_messages: restored}} end

    checks = [
      Eval.tool_called("lookup", times: 5, name: "requests"),
      Eval.tool_called("lookup", status: :succeeded, times: 1, name: "successes"),
      Eval.tool_called("lookup",
        status: :succeeded,
        times: 1,
        args: &(&1["id"] == 1),
        name: "first order"
      ),
      Eval.tool_called("lookup",
        status: :denied,
        times: 1,
        args: &(&1["id"] == 2),
        name: "second order"
      ),
      Eval.tool_called("lookup", status: :validation_error, times: 1, name: "invalid arguments"),
      Eval.tool_called("lookup",
        status: :validation_error,
        times: 0,
        args: fn _ -> true end,
        name: "decoded arguments"
      )
    ]

    assert [result] =
             Eval.run(target, [Case.new("batches", "go")], evaluators: checks).results

    assert Enum.reject(result.scores, & &1.passed) == []
  end

  test "tool_called cannot establish zero returns from ambiguous call IDs" do
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "same", args: %{}}
    check = Eval.tool_called("lookup", status: :succeeded, times: 0)

    for {calls, reason} <- [
          {[%{call | tool_call_id: ""}], :invalid_tool_call_id},
          {[call, %{call | tool_name: "other"}], :duplicate_tool_call_id}
        ] do
      target = fn _, _ ->
        {:ok, %{output: "done", new_messages: [Message.new_response(calls)]}}
      end

      assert [%{scores: [%{error: true, passed: false, reason: text}]}] =
               Eval.run(target, [Case.new("ambiguous", "go")], evaluators: [check]).results

      assert text == "evaluator raised: tool_called cannot match returns: #{reason}"
    end
  end

  test "tool_called needs one matching step with usable history to establish absence" do
    call = Message.new_response([%Part.ToolCall{tool_name: "clock", tool_call_id: "one"}])
    omitted = ExAgent.Retention.omit_response(call, 1)
    check = %{Eval.tool_called("clock", step: "A", times: 0) | threshold: 0}
    target = fn steps, _ -> {:ok, %{output: "ok", steps: steps, new_messages: []}} end

    for {steps, diagnostic} <- [
          {[], ~s(step "A")},
          {[%{id: "A", messages: []}, %{id: "A"}], ~s(step "A")},
          {[%{id: "A"}], ~s(:messages for step "A")},
          {[%{id: "A", messages: ["private-fixture"]}], ~s(:messages for step "A")},
          {[%{id: "A", messages: [omitted]}], "response parts were omitted"}
        ] do
      report = Eval.run(target, [Case.new("step trace", steps)], evaluators: [check])
      assert [%{scores: [%{passed: false, error: true, reason: reason}]}] = report.results
      assert reason =~ diagnostic
      refute reason =~ "private-fixture"
    end
  end

  test "tool_called treats counts from omitted responses as lower bounds" do
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "one", args: %{}}
    visible = Message.new_response([call])
    omitted = ExAgent.Retention.omit_response(visible, 1)
    {:ok, [omitted]} = Message.from_json(Message.to_json([omitted]))

    usage_only = %{visible | payload_omitted: ExAgent.Retention.marker(:usage, 5000, 4096)}

    receipt = %Part.ToolReturn{
      tool_name: "lookup",
      tool_call_id: "one",
      content: nil,
      status: :succeeded,
      payload_omitted: ExAgent.Retention.marker(:tool_return, 300, 256)
    }

    replies = %Message.Request{parts: [receipt]}
    history = [visible, replies]
    target = fn messages, _ -> {:ok, %{output: "done", new_messages: messages}} end

    for {messages, opts, expected} <- [
          {[omitted], [times: 0], :unknown},
          {[omitted | history], [status: :succeeded, times: 1], :unknown},
          {[omitted | history], [args: &(&1 == %{})], true},
          {[omitted | history], [times: 0], false},
          {[usage_only, replies], [status: :succeeded, times: 1], true},
          {[], [times: 0], true}
        ] do
      check = Eval.tool_called("lookup", opts)
      check = if expected == :unknown, do: %{check | threshold: 0}, else: check
      report = Eval.run(target, [Case.new("trace", messages)], evaluators: [check])
      assert [%{scores: [score]}] = report.results

      if expected == :unknown do
        assert %{error: true, passed: false, score: +0.0, reason: reason} = score
        assert reason =~ "response parts were omitted"
      else
        assert score.passed == expected
        refute Map.has_key?(score, :error)
      end
    end
  end

  test "judge reviews an output-only target and rejects a malformed transcript before review" do
    owner = self()

    reviewer = %TestModel{
      script: [
        fn messages, _ ->
          send(owner, {:review, ExAgent.Message.parts(messages)})
          "VERDICT: PASS"
        end
      ]
    }

    judge = Eval.judge(model: reviewer, criteria: "Check the city")

    json_history =
      [Message.new_request([%Part.User{content: "private-fixture"}])]
      |> Message.to_json()
      |> Jason.decode!()

    target = fn input, _ ->
      result = %{output: "Paris", metadata: "private-fixture"}

      {:ok,
       case input do
         "malformed" -> Map.put(result, :messages, "private-fixture")
         "json" -> Map.put(result, :messages, json_history)
         _ -> result
       end}
    end

    cases = [
      Case.new("city", "Capital of France?", expected: "Paris"),
      Case.new("invalid", "malformed"),
      Case.new("persisted", "json")
    ]

    report = Eval.run(target, cases, evaluators: [%{judge | threshold: 0}])

    assert [
             %{passed: true},
             %{
               passed: false,
               scores: [
                 %{
                   reason: "evaluator raised: judge requires :messages to be a list when supplied"
                 }
               ]
             },
             %{passed: false, scores: [%{reason: invalid_history}]}
           ] = report.results

    assert invalid_history =~ ":messages"
    assert invalid_history =~ "ExAgent.Message.from_json/1"
    refute invalid_history =~ "private-fixture"
    assert_receive {:review, parts}

    prompt =
      Enum.find_value(parts, fn
        %Part.User{content: text} -> text
        _ -> nil
      end)

    assert prompt =~ "<transcript>\n[The target did not provide a transcript.]\n</transcript>"
    assert prompt =~ "<answer>\nParis\n</answer>"
    refute prompt =~ "private-fixture"
    refute_received {:review, _}
  end

  test "judge grades the overall answer with only the selected step's retained evidence" do
    owner = self()

    reviewer = %TestModel{
      script: [
        fn messages, _ ->
          [%Part.User{content: prompt}] =
            Enum.filter(Message.parts(messages), &is_struct(&1, Part.User))

          send(owner, {:review, prompt})
          "VERDICT: PASS"
        end
      ]
    }

    check = Eval.judge(model: reviewer, criteria: "Verify the receipt", step: "lookup")
    task = Case.new("order", "Check this order", expected: "confirmed")

    run = fn steps ->
      target = fn _, _ -> {:ok, %{output: "Order confirmed", messages: :unused, steps: steps}} end
      [row] = Eval.run(target, [task], evaluators: [check]).results
      hd(row.scores)
    end

    reply = %Part.ToolReturn{tool_name: "lookup", tool_call_id: "1", content: "receipt 913"}

    history = [
      Message.new_response([%Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: %{}}]),
      Message.new_request([reply])
    ]

    step = %{id: "lookup", messages: history}

    other = %{
      id: "other",
      messages: [Message.new_response([%Part.Text{content: "other receipt"}])]
    }

    assert %{passed: true} = run.([other, step])
    assert_received {:review, prompt}
    assert prompt =~ "Transcript of one workflow step only"
    assert prompt =~ "Tool lookup #1 returned: receipt 913"
    assert prompt =~ "<task>\nCheck this order\n</task>"
    assert prompt =~ "<key_content>\nconfirmed\n</key_content>"
    assert prompt =~ "<answer>\nOrder confirmed\n</answer>"
    refute prompt =~ "other receipt"

    assert %{passed: true} = run.([other, %{step | messages: []}])
    assert_received {:review, empty}
    assert empty =~ "<transcript>\n[The selected step has no retained messages.]\n</transcript>"

    for {steps, diagnostic} <- [
          {[other], ~s(judge requires exactly one entry for step "lookup")},
          {[step, step], ~s(judge requires exactly one entry for step "lookup")},
          {[%{step | messages: [:broken]}], ~s(:messages for step "lookup")}
        ] do
      assert %{passed: false, error: true, reason: reason} = run.(steps)
      assert reason =~ diagnostic
      refute_received {:review, _}
    end
  end

  test "judge sees the same multimodal task with atom and string types on an output-only target" do
    owner = self()
    expected = "Check the receipt [file receipt.pdf] [image]"
    encoded = Base.encode64("fixture file contents")
    url = "https://example.com/fixture-image.png"

    reviewer = %TestModel{
      script: [
        fn messages, _ ->
          prompt =
            Enum.find_value(ExAgent.Message.parts(messages), fn
              %Part.User{content: text} -> text
              _ -> nil
            end)

          send(owner, {:review, prompt})

          if prompt =~ "<task>\n#{expected}\n</task>",
            do: "VERDICT: PASS",
            else: "wrong task\nVERDICT: FAIL"
        end
      ]
    }

    input = [
      %{type: :text, text: "Check the receipt"},
      %{type: :file, filename: "receipt.pdf", media_type: "application/pdf", data: encoded},
      %{type: :image_url, url: url}
    ]

    {:ok, canonical} = Part.User.normalize_content(input)
    cases = [Case.new("atoms", input), Case.new("strings", canonical)]
    target = fn _, _ -> {:ok, %{output: "Reviewed"}} end

    report =
      Eval.run(target, cases,
        evaluators: [Eval.judge(model: reviewer, criteria: "Check the receipt")]
      )

    assert report.summary.passed == 2
    assert_receive {:review, prompt}
    assert_receive {:review, ^prompt}
    refute prompt =~ encoded
    refute prompt =~ url
  end

  test "workflow roots require an explicit step before counting tools or calling a reviewer" do
    owner = self()

    reviewer = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          send(owner, :reviewed)
          "VERDICT: PASS"
        end
      ]
    }

    target = fn _, _ -> {:ok, %{output: "done", steps: [], messages: [], new_messages: []}} end

    checks = [
      Eval.tool_called("lookup", times: 0),
      Eval.judge(model: reviewer, criteria: "Check the result")
    ]

    assert [%{passed: false, scores: scores}] =
             Eval.run(target, [Case.new("root", "input")], evaluators: checks).results

    assert length(scores) == 2

    for score <- scores do
      assert score.error and not score.passed
      assert score.reason =~ "requires :step"
    end

    refute_received :reviewed
  end

  test "tool_called requires evidence even when expecting zero calls" do
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "one", args: %{}}
    json = Message.to_json([Message.new_response([call])])
    {:ok, restored} = Message.from_json(json)

    target = fn input, _ ->
      result = %{output: "done", messages: [], metadata: "private-fixture"}

      {:ok,
       case input do
         "missing" -> result
         "malformed" -> Map.put(result, :new_messages, "private-fixture")
         "empty" -> Map.put(result, :new_messages, [])
         "json" -> Map.put(result, :new_messages, Jason.decode!(json))
         "wrong-role" -> Map.put(result, :new_messages, [%Message.Request{parts: [call]}])
         "restored" -> Map.put(result, :new_messages, restored)
       end}
    end

    cases = Enum.map(~w(missing malformed empty), &Case.new(&1, &1))
    check = Eval.tool_called("lookup", times: 0)
    report = Eval.run(target, cases, evaluators: [%{check | threshold: 0}])

    assert [
             %{scores: [first]},
             %{scores: [second]},
             %{passed: true, scores: [%{reason: "called 0 times"}]}
           ] = report.results

    for score <- [first, second] do
      assert %{
               passed: false,
               score: +0.0,
               reason: "evaluator raised: tool_called requires :new_messages to be a list"
             } = score
    end

    cases = Enum.map(~w(json wrong-role restored), &Case.new(&1, &1))
    report = Eval.run(target, cases, evaluators: [check])

    assert [
             %{passed: false, scores: [%{reason: malformed}]},
             %{passed: false, scores: [%{reason: malformed}]},
             %{passed: false, scores: [%{reason: "called 1 times"}]}
           ] = report.results

    assert malformed ==
             "evaluator raised: :new_messages must contain ExAgent.Message structs with parts for their role. Decode persisted history with ExAgent.Message.from_json/1."
  end

  test "judge grades with a reviewer model" do
    owner = self()
    long_reason = "Supported " <> String.duplicate("é", 2_000) <> " by the answer"

    reviewer = %TestModel{
      script:
        List.duplicate(
          fn messages, _ ->
            [%{parts: parts} | _] = messages

            prompt =
              Enum.find_value(parts, fn
                %Part.User{content: c} -> c
                _ -> nil
              end)

            send(owner, {:judged, prompt})

            if prompt =~ "Paris",
              do: long_reason <> "\nVERDICT: PASS",
              else: "wrong capital\nVERDICT: FAIL"
          end,
          10
        )
    }

    report =
      Eval.run(
        ExAgent.new(model: echo_model()),
        Enum.take(cases(), 2) ++ [Case.new("x", "Capital of Peru?")],
        evaluators: [Eval.judge(model: reviewer, criteria: "Names the right capital.")]
      )

    assert [%{passed: true}, %{passed: false}, %{passed: false}] = report.results
    assert [%{reason: reason}] = hd(report.results).scores
    assert String.valid?(reason) and byte_size(reason) <= 2_048
    assert String.starts_with?(reason, "Supported ")
    assert String.ends_with?(reason, " by the answer")
    assert reason =~ ~r/bytes omitted \.\.\.\]/
    refute reason =~ "tool result"
    assert [%{reason: "wrong capital"}] = Enum.at(report.results, 1).scores

    prompts =
      for _ <- 1..3 do
        assert_receive {:judged, prompt}
        prompt
      end

    prompt = Enum.find(prompts, &(&1 =~ "France"))
    assert prompt =~ "Criteria:\nNames the right capital."
    assert prompt =~ "<task>\nCapital of France?\n</task>"
    assert prompt =~ "<key_content>\nParis\n</key_content>"
    assert prompt =~ "<transcript>\nUser: Capital of France?"
    assert prompt =~ "<answer>\nThe capital is Paris.\n</answer>"
  end

  test "the judge sees tool results, so looked-up facts count as supported" do
    owner = self()

    lookup =
      ExAgent.Tool.new(name: "lookup", call: fn _ctx, _args -> "order 7: 3 items, 120 EUR" end)

    script = [
      {:tool_calls, [%Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: %{}}]},
      "Order 7 has 3 items and costs 120 EUR."
    ]

    reviewer = %TestModel{
      script: [
        fn [%{parts: parts} | _], _ ->
          send(
            owner,
            {:judged, Enum.find_value(parts, &(match?(%Part.User{}, &1) && &1.content))}
          )

          "VERDICT: PASS"
        end
      ]
    }

    agent = ExAgent.new(model: %TestModel{script: script}, tools: [lookup])

    Eval.run(agent, [Case.new("t", "Total of order 7?", expected: "120 EUR")],
      evaluators: [Eval.judge(model: reviewer, criteria: "Accurate.")]
    )

    assert_receive {:judged, prompt}
    assert prompt =~ "Tool lookup #1 returned"
    assert prompt =~ "order 7: 3 items, 120 EUR"
  end

  test "judge can attribute out-of-order results and retries to parallel calls to the same tool" do
    owner = self()

    calls =
      for query <- ["A", "B"] do
        %Part.ToolCall{
          tool_name: "retrieve",
          tool_call_id: "provider-" <> query,
          args: %{"query" => query}
        }
      end

    reviewer = %TestModel{
      script: [
        fn messages, _ ->
          [%Part.User{content: prompt}] =
            for %Part.User{} = p <- ExAgent.Message.parts(messages), do: p

          send(owner, {:review, prompt})
          "VERDICT: PASS"
        end
      ]
    }

    judge = Eval.judge(model: reviewer, criteria: "Check the receipt for each query")

    for {ids, first_number, second_number} <- [{["A", "B"], 1, 2}, {["B", "A"], 2, 1}],
        {kind, contents} <- [
          {Part.ToolReturn, [12, 24]},
          {Part.Retry, ["currency required", "units required"]}
        ] do
      replies =
        for {id, content} <- Enum.zip(ids, contents) do
          part =
            struct!(kind,
              tool_name: "retrieve",
              tool_call_id: "provider-" <> id,
              content: content
            )

          ExAgent.Message.new_request([part])
        end

      consumed = %Part.Retry{
        tool_name: "retrieve",
        tool_call_id: "provider-A",
        content: "check again"
      }

      history =
        [ExAgent.Message.new_response(calls) | replies] ++
          [ExAgent.Message.new_request([consumed])]

      target = fn _, _ -> {:ok, %{output: "A=12 B=24", messages: history}} end
      Eval.run(target, [Case.new("receipts", "Find A and B")], evaluators: [judge])
      assert_receive {:review, prompt}
      assert prompt =~ ~s(Assistant called retrieve #1 with {"query":"A"})
      assert prompt =~ ~s(Assistant called retrieve #2 with {"query":"B"})

      if kind == Part.ToolReturn do
        assert prompt =~ "Tool retrieve ##{first_number} returned: 12"
        assert prompt =~ "Tool retrieve ##{second_number} returned: 24"
      else
        assert prompt =~ "Runtime retry for retrieve ##{first_number}: currency required"
        assert prompt =~ "Runtime retry for retrieve ##{second_number}: units required"
      end

      assert prompt =~ "Runtime retry: check again"
      refute prompt =~ "provider-"
    end
  end

  test "judge distinguishes omitted tool results from JSON null in imported diagnostic histories" do
    owner = self()

    reviewer = %TestModel{
      script: [
        fn messages, _ ->
          for %Part.User{content: prompt} <- ExAgent.Message.parts(messages),
              do: send(owner, {:review, prompt})

          "VERDICT: PASS"
        end
      ]
    }

    judge = Eval.judge(model: reviewer, criteria: "Review the lookup evidence")
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "r", args: %{}}

    for {boundary, status, content, expected} <- [
          {nil, :succeeded, nil, "returned: null"},
          {:tool_return, :succeeded, nil, "returned [result omitted by the runtime]"},
          {:checkpoint, :failed, nil, "returned (failed) [result omitted by the runtime]"},
          {:usage, :succeeded, "receipt 42", "returned: receipt 42"}
        ] do
      result = %Part.ToolReturn{
        tool_name: "lookup",
        tool_call_id: "r",
        status: status,
        content: content,
        payload_omitted: if(boundary, do: ExAgent.Retention.marker(boundary, 20_000, 8_192))
      }

      messages = [ExAgent.Message.new_response([call]), ExAgent.Message.new_request([result])]
      assert {:ok, history} = ExAgent.Message.from_json(ExAgent.Message.to_json(messages))
      target = fn _, _ -> {:ok, %{output: "audit", messages: history}} end
      Eval.run(target, [Case.new("receipt", "Audit the receipt")], evaluators: [judge])
      assert_receive {:review, prompt}
      assert prompt =~ "Tool lookup #1 #{expected}\n</transcript>"
    end
  end

  test "judge shows where model response parts were omitted in an imported history" do
    owner = self()

    reviewer = %TestModel{
      script: [
        fn messages, _ ->
          for %Part.User{content: prompt} <- Message.parts(messages),
              do: send(owner, {:review, prompt})

          "VERDICT: PASS"
        end
      ]
    }

    judge =
      Eval.judge(model: reviewer, criteria: "Review the evidence", max_transcript_bytes: 1024)

    visible = Message.new_response([%Part.Text{content: "available"}])
    missing = ExAgent.Retention.omit_response(visible, 1)
    usage_only = %{visible | payload_omitted: ExAgent.Retention.marker(:usage, 5000, 4096)}
    notice = "[Model response parts omitted by the runtime]"
    text = String.duplicate("v", 99)
    recent = List.duplicate(Message.new_response([%Part.Text{content: text}]), 10)
    tail = Enum.join(List.duplicate("Assistant: " <> text, 8), "\n\n")

    for {messages, expected} <- [
          {[], ""},
          {[missing], notice},
          {[usage_only], "Assistant: available"},
          {[%{missing | parts: visible.parts}], notice <> "\n\nAssistant: available"},
          {[missing | recent], "[3 entries omitted]\n\n" <> tail}
        ] do
      assert {:ok, history} = Message.from_json(Message.to_json(messages))
      target = fn _, _ -> {:ok, %{output: "audit", messages: history}} end
      Eval.run(target, [Case.new("trace", "Review")], evaluators: [judge])
      assert_receive {:review, prompt}
      assert prompt =~ "<transcript>\n#{expected}\n</transcript>"
    end
  end

  test "compare lists regressions and improvements" do
    base = Eval.run(ExAgent.new(model: echo_model()), cases(), evaluators: [Eval.contains()])

    worse = %TestModel{script: List.duplicate("The capital is Paris. Also Lima.", 10)}
    candidate = Eval.run(ExAgent.new(model: worse), cases(), evaluators: [Eval.contains()])

    assert %{
             regressed: [{"spain", 1.0, +0.0}],
             improved: [{"peru", +0.0, 1.0}],
             pass_rate_delta: delta
           } =
             Report.compare(base, candidate)

    assert delta == 0.0
  end

  describe "review regressions" do
    test "tool-call subtotals include denied reservations and counts from failed attempts" do
      owner = self()

      tool =
        ExAgent.Tool.new(
          name: "lookup",
          takes_ctx: false,
          call: fn _ -> send(owner, :executed) end
        )

      call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: %{}}

      agent =
        ExAgent.new(model: %TestModel{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])

      target = fn
        "denied", _ ->
          ExAgent.run(agent, "go", permissions: ExAgent.Permissions.new!(default: :deny))

        "failed", _ ->
          {:error, %ExAgent.RunError{reason: :stopped, partial: %{tool_calls: 2}}}

        "missing", _ ->
          {:error, :unavailable}
      end

      cases = Enum.map(~w(denied failed missing), &Case.new(&1, &1))
      report = Eval.run(target, cases)
      assert Enum.map(report.results, & &1.tool_calls) == [1, 2, nil]
      assert %{tool_calls: 3, tool_call_coverage: :partial, requests: 2} = report.summary
      refute_received :executed
    end

    test "tool-call coverage distinguishes zero from missing or invalid counts" do
      target = fn input, _ -> {:ok, %{output: "done", request_count: 1, tool_calls: input}} end

      for {inputs, expected} <- [
            {[], :unknown},
            {[nil, -1, "3", 1.5], :unknown},
            {[0], :complete},
            {[0, nil], :partial}
          ] do
        cases = Enum.map(inputs, &Case.new(inspect(&1), &1))
        report = Eval.run(target, cases)
        assert %{tool_calls: 0, tool_call_coverage: ^expected} = report.summary
        if inputs != [], do: assert(report.summary.request_coverage == :complete)
      end
    end

    test "older report rows can omit tool counts or carry an unnormalized value" do
      target = fn _, _ -> {:ok, %{output: "done", tool_calls: 2}} end
      report = Eval.run(target, [Case.new("case", "go")])
      [row] = report.results
      historical_rows = [Map.delete(row, :tool_calls), %{row | tool_calls: "unknown"}, row]
      assert %{tool_calls: 2, tool_call_coverage: :partial} = Report.new(historical_rows).summary

      old = %{report | summary: Map.drop(report.summary, [:tool_calls, :tool_call_coverage])}
      assert Report.format(old) == Report.format(report)
      assert Report.compare(old, report) == Report.compare(report, report)
    end

    test "request coverage distinguishes a reported zero, missing counts and an empty suite" do
      target = fn
        "zero", _ ->
          {:ok, %{output: "done", request_count: 0}}

        "partial result", _ ->
          {:error, %ExAgent.RunError{reason: :stopped, partial: %{request_count: 2}}}

        "missing", _ ->
          {:error, :unavailable}
      end

      for {inputs, subtotal, coverage} <- [
            {[], 0, :unknown},
            {["zero"], 0, :complete},
            {["missing"], 0, :unknown},
            {["partial result", "zero"], 2, :complete},
            {["missing", "partial result"], 2, :partial}
          ] do
        cases = Enum.map(inputs, &Case.new(&1, &1))

        assert %{requests: ^subtotal, request_coverage: ^coverage} =
                 Eval.run(target, cases).summary
      end
    end

    test "irregular optional metrics leave case scores and known subtotals intact" do
      metrics = %{
        "valid" => %{
          usage: %{input_tokens: 5, output_tokens: 7},
          request_count: 2,
          tool_calls: 1,
          cost_cents: 0.25
        },
        "missing" => %{usage: :unknown},
        "invalid" => %{
          usage: %{input_tokens: -5, output_tokens: "3"},
          request_count: "2",
          tool_calls: 1.5,
          cost_cents: -1
        }
      }

      cases = for name <- ~w(valid missing invalid), do: Case.new(name, name)
      target = fn input, _ -> {:ok, Map.put(metrics[input], :output, "ok")} end

      original =
        Eval.evaluator("original metrics", fn outcome ->
          outcome.result == Map.put(metrics[outcome.case.name], :output, "ok")
        end)

      for evaluators <- [[], [original]] do
        report = Eval.run(target, cases, evaluators: evaluators)
        passed = if evaluators == [], do: 0, else: 3

        assert %{
                 passed: ^passed,
                 errors: 0,
                 input_tokens: 5,
                 output_tokens: 7,
                 requests: 2,
                 cost_cents: nil
               } = report.summary

        assert Report.format(report) =~ "5 (partial) in / 7 (partial) out tokens"
        assert [valid, missing, invalid] = report.results
        assert %{cost_cents: 0.25, tool_calls: 1} = valid

        for result <- [missing, invalid] do
          assert %{
                   input_tokens: nil,
                   output_tokens: nil,
                   requests: nil,
                   tool_calls: nil,
                   cost_cents: nil
                 } = result

          assert result.token_coverage == %{input: :unknown, output: :unknown}
        end

        assert Enum.all?(report.results, &(length(&1.scores) == length(evaluators)))
      end
    end

    test "failed custom targets preserve explicit zero metrics in partial results" do
      zero = %{
        usage: %{input_tokens: 0, output_tokens: 0},
        request_count: 0,
        tool_calls: 0,
        cost_cents: 0
      }

      target = fn input, _ ->
        {:error, %ExAgent.RunError{reason: :stopped, partial: if(input == "zero", do: zero)}}
      end

      report = Eval.run(target, [Case.new("missing", "missing"), Case.new("zero", "zero")])
      assert report.summary.errors == 2
      assert [missing, known] = report.results

      assert %{
               input_tokens: nil,
               output_tokens: nil,
               requests: nil,
               tool_calls: nil,
               cost_cents: nil
             } = missing

      assert %{input_tokens: 0, output_tokens: 0, requests: 0, tool_calls: 0, cost_cents: 0} =
               known

      assert known.token_coverage == %{input: :complete, output: :complete}
    end

    test "missing usage and explicit zero remain distinct in the report and CI output" do
      response = %ExAgent.Message.Response{
        finish_reason: :stop,
        parts: [%Part.Text{content: "ok"}],
        usage: nil
      }

      agent = ExAgent.new(model: %TestModel{script: [response]})
      native = Eval.run(agent, [Case.new("no provider usage", "go")])
      assert native.summary.token_coverage == %{input: :unknown, output: :unknown}
      assert Report.format(native) =~ "unknown in / unknown out tokens"

      target = fn
        "missing", _ -> {:ok, %{output: "ok"}}
        "zero", _ -> {:ok, %{output: "ok", usage: %{input_tokens: 0, output_tokens: 0}}}
      end

      missing = Case.new("missing", "missing")
      zero = Case.new("zero", "zero")

      for cases <- [[], [missing]] do
        report = Eval.run(target, cases)
        assert report.summary.token_coverage == %{input: :unknown, output: :unknown}
        assert Report.format(report) =~ "unknown in / unknown out tokens"
      end

      report = Eval.run(target, [zero])
      assert report.summary.token_coverage == %{input: :complete, output: :complete}
      assert Report.format(report) =~ "0 in / 0 out tokens"
      mixed = Eval.run(target, [missing, zero])
      assert mixed.summary.input_tokens == 0 and mixed.summary.output_tokens == 0
      assert Report.format(mixed) =~ "0 (partial) in / 0 (partial) out tokens"
    end

    test "token coverage retains per-dimension and incomplete-run evidence" do
      alias ExAgent.Message.Usage

      usage =
        Usage.add(
          Usage.normalized(%{input_tokens: 1}),
          Usage.normalized(%{input_tokens: 2, output_tokens: 5})
        )

      target = fn input, _ ->
        case input do
          "dimensions" ->
            {:ok, %{output: "ok", usage: usage}}

          "interrupted" ->
            {:error,
             %ExAgent.RunError{
               reason: :interrupted,
               partial: %{usage_status: :partial, usage: %{input_tokens: 2, output_tokens: 0}}
             }}

          "slow" ->
            Process.sleep(:infinity)
        end
      end

      dimensions = Case.new("dimensions", "dimensions")
      report = Eval.run(target, [dimensions])
      assert report.summary.token_coverage == %{input: :complete, output: :partial}
      assert Report.format(report) =~ "3 in / 5 (partial) out tokens"

      mixed =
        Eval.run(
          target,
          [dimensions, Case.new("interrupted", "interrupted"), Case.new("slow", "slow")],
          timeout: 100
        )

      assert [_, partial, timeout] = mixed.results
      assert partial.token_coverage == %{input: :partial, output: :partial}

      assert timeout.error == :timeout and
               timeout.token_coverage == %{input: :unknown, output: :unknown}

      assert Report.format(mixed) =~ "5 (partial) in / 5 (partial) out tokens"

      both = Usage.qualify(%Usage{input_tokens: 3, output_tokens: 5})

      for {status, sample} <- [{:paused, usage}, {:failed, usage}, {:succeeded, both}] do
        result = %{output: nil, status: status, usage: sample, usage_status: :partial}

        reply =
          if status == :failed,
            do: {:error, %ExAgent.RunError{reason: :lost, partial: result}},
            else: {:ok, result}

        report = Eval.run(fn _, _ -> reply end, [dimensions])
        assert report.summary.token_coverage == %{input: :partial, output: :partial}
      end
    end

    test "a successful run keeps the coverage of each reported token direction" do
      alias ExAgent.Message.Usage

      tool = ExAgent.Tool.new(name: "read", takes_ctx: false, call: fn _ -> "ok" end)
      call = %Part.ToolCall{tool_name: "read", tool_call_id: "one", args: %{}}

      last =
        Message.new_response([%Part.Text{content: "done"}],
          usage: %Usage{input_tokens: 0, output_tokens: 2},
          finish_reason: :stop
        )

      for {first_usage, expected} <- [
            {%Usage{input_tokens: 0, output_tokens: nil}, %{input: :complete, output: :partial}},
            {%Usage{input_tokens: nil, output_tokens: 1}, %{input: :partial, output: :complete}},
            {nil, %{input: :partial, output: :partial}}
          ] do
        first = Message.new_response([call], usage: first_usage, finish_reason: :tool_calls)
        agent = ExAgent.new(model: %TestModel{script: [first, last]}, tools: [tool])

        report =
          Eval.run(agent, [Case.new("two requests", "go", expected: "done")],
            evaluators: [Eval.equals()]
          )

        assert [%{passed: true, requests: 2, token_coverage: ^expected}] = report.results
        assert report.summary.token_coverage == expected
      end
    end

    test "only token dimensions with known coverage contribute to the suite subtotal" do
      alias ExAgent.Message.Usage

      measured = %Usage{input_tokens: 8, output_tokens: 2}
      old = Usage.from_map!(%{"input_tokens" => 400, "output_tokens" => 90})
      mixed = Usage.qualify(%Usage{input_tokens: 400, output_tokens: 90})
      mixed = put_in(mixed.accounting["availability"]["input"], "unavailable")

      target = fn
        "live", _ -> {:ok, %{output: "ok", usage: measured}}
        "mixed", _ -> {:error, %ExAgent.RunError{reason: :stopped, partial: %{usage: mixed}}}
        "old", _ -> {:ok, %{output: "ok", usage: old}}
      end

      run = fn names -> Eval.run(target, Enum.map(names, &Case.new(&1, &1))) end
      report = run.(["live", "mixed"])
      assert report.summary.input_tokens == 8
      assert report.summary.output_tokens == 92
      assert Report.format(report) =~ "8 (partial) in / 92 out tokens"
      assert [_, %{input_tokens: 400, token_coverage: %{input: :unknown}}] = report.results

      unknown = run.(["old"])

      assert %{
               input_tokens: 0,
               output_tokens: 0,
               token_coverage: %{input: :unknown, output: :unknown}
             } =
               unknown.summary

      assert Report.format(unknown) =~ "unknown in / unknown out tokens"
    end

    test "removing a failed case changes the suite rate while the shared case stays flat" do
      target = fn input, _ -> {:ok, %{output: input}} end
      stable = Case.new("stable", "ok", expected: "ok")
      difficult = Case.new("difficult", "wrong", expected: "ok")
      opts = [evaluators: [Eval.equals()]]
      base = Eval.run(target, [stable, difficult], Keyword.put(opts, :repeat, 4))
      candidate = Eval.run(target, [stable], opts)

      assert %{
               pass_rate_delta: 0.5,
               common_case_count: 1,
               common_case_pass_rate_delta: +0.0,
               removed: ["difficult"],
               regressed: [],
               improved: []
             } = Report.compare(base, candidate)

      for other <- [Eval.run(target, [], opts), Eval.run(target, [difficult], opts)] do
        assert %{common_case_count: 0, common_case_pass_rate_delta: nil} =
                 Report.compare(candidate, other)
      end
    end

    test "all shared cases count, including unchanged cases and failed attempts" do
      target = fn input, _ -> {:ok, %{output: input}} end
      cases = [Case.new("variable", "sometimes"), Case.new("stable", "always")]
      evaluators = [Eval.matches(~r/\S/)]
      base = Eval.run(target, cases, evaluators: evaluators)
      attempts = :atomics.new(1, [])

      candidate =
        Eval.run(
          fn
            "sometimes", _ ->
              if :atomics.add_get(attempts, 1, 1) == 1,
                do: {:error, :unavailable},
                else: {:ok, %{output: "ok"}}

            input, opts ->
              target.(input, opts)
          end,
          cases,
          evaluators: evaluators,
          repeat: 2
        )

      assert %{
               common_case_count: 2,
               common_case_pass_rate_delta: -0.25,
               regressed: [{"variable", 1.0, 0.5}]
             } = Report.compare(base, candidate)
    end

    test "equal common-case pass rates give an exact tie with different repeat counts" do
      shared = for name <- ~w(a b c), do: Case.new(name, name)
      ok = {:ok, %{output: "ok"}}
      miss = {:error, :miss}
      evaluators = [Eval.matches(~r/ok/)]

      base =
        Eval.run(
          fn input, _ -> if input == "a", do: ok, else: miss end,
          [Case.new("old", "old") | shared],
          evaluators: evaluators
        )

      attempts = :atomics.new(1, [])

      candidate =
        Eval.run(
          fn
            "new", _ -> ok
            _, _ -> if rem(:atomics.add_get(attempts, 1, 1), 3) == 1, do: ok, else: miss
          end,
          shared ++ [Case.new("new", "new")],
          evaluators: evaluators,
          repeat: 3,
          concurrency: 1
        )

      assert %{
               common_case_count: 3,
               common_case_pass_rate_delta: +0.0,
               pass_rate_delta: 0.25,
               added: ["new"],
               removed: ["old"]
             } = Report.compare(base, candidate)

      assert Report.compare(candidate, base).common_case_pass_rate_delta == 0.0
    end

    test "function targets with minimal results, exits and throws" do
      bad = Eval.evaluator("exits", fn _ -> exit(:eval_exit) end, threshold: 0)

      target = fn
        "minimal", _ -> {:ok, %{output: "x"}}
        "exit", _ -> exit(:boom)
        "throw", _ -> throw(:boom)
        "nil error", _ -> {:error, nil}
      end

      report =
        Eval.run(
          target,
          [
            Case.new("minimal", "minimal"),
            Case.new("exit", "exit"),
            Case.new("throw", "throw"),
            Case.new("nil error", "nil error")
          ],
          evaluators: [bad]
        )

      assert [minimal, exited, thrown, nil_error] = report.results
      assert minimal.output == "x" and is_nil(minimal.input_tokens)

      assert [%{passed: false, score: +0.0, reason: "evaluator exit: :eval_exit"}] =
               minimal.scores

      refute minimal.passed
      assert exited.error == {:exit, :boom}
      assert thrown.error == {:throw, :boom}
      assert nil_error.error == :error and not nil_error.passed
    end

    @tag :capture_log
    test "a crash linked to the target fails that run, not the caller" do
      target = fn
        "linked", _ ->
          spawn_link(fn -> exit(:boom) end)
          Process.sleep(200)
          {:ok, %{output: "never"}}

        input, opts ->
          ExAgent.run(ExAgent.new(model: echo_model()), input, opts)
      end

      report =
        Eval.run(target, [Case.new("linked", "linked"), Case.new("ok", "Capital of France?")],
          evaluators: [Eval.matches(~r/Paris/)]
        )

      assert [%{error: {:exit, :boom}, passed: false}, %{error: nil, passed: true}] =
               report.results
    end

    test "a slow evaluator never discards a finished run" do
      slow = Eval.evaluator("slow", fn _ -> Process.sleep(300) && true end)
      agent = ExAgent.new(model: echo_model())
      [c | _] = cases()

      ok = Eval.run(agent, [c], evaluators: [slow], timeout: 100)
      assert [%{passed: true, error: nil, input_tokens: 1}] = ok.results

      early = Eval.evaluator("early", fn _ -> true end)
      late = Eval.run(agent, [c], evaluators: [early, slow], evaluator_timeout: 50)

      assert [%{passed: false, error: nil, output: "The capital is Paris.", input_tokens: 1} = r] =
               late.results

      assert Enum.map(r.scores, & &1.name) == ["early", "slow"]

      assert Enum.all?(
               r.scores,
               &match?(%{error: true, passed: false, reason: "evaluators timed out"}, &1)
             )

      assert Enum.all?(late.summary.evaluators, fn {_, entry} -> entry.errors == 1 end)
      assert late.summary.grading_error_runs == 1
      assert late.summary.all_skipped_runs == 0
    end

    test "grading errors count affected attempts separately from target errors and negative grades" do
      target = fn
        "target", _ -> {:error, :unavailable}
        name, _ -> {:ok, %{output: name}}
      end

      checks =
        for name <- ~w(first second) do
          Eval.evaluator(name, fn %{output: output} ->
            case output do
              "ungraded" -> {:error, "grader unavailable"}
              "wrong" -> false
              "skip" -> :skip
              "ok" -> true
            end
          end)
        end

      cases = for name <- ~w(target ungraded wrong skip ok), do: Case.new(name, name)
      report = Eval.run(target, cases, evaluators: checks, repeat: 2)

      assert %{
               runs: 10,
               errors: 2,
               passed: 2,
               grading_error_runs: 2,
               grading_coverage: %{scored: 4, total: 8}
             } = report.summary

      assert Report.format(report) =~ "target errors: 2, runs with grading errors: 2"
    end

    test "failed runs keep the usage they spent" do
      failing = ExAgent.Tool.new(name: "fails", call: fn _ctx, _args -> {:error, "down"} end)
      script = [{:tool_calls, [%Part.ToolCall{tool_name: "fails", tool_call_id: "1", args: %{}}]}]

      agent =
        ExAgent.new(
          model: %TestModel{
            usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
            script: script
          },
          tools: [failing]
        )

      report = Eval.run(agent, [Case.new("f", "go")])

      assert [%{error: {:tool_execution_failed, "fails", "down"}, input_tokens: 1, requests: 1}] =
               report.results

      assert report.summary.input_tokens == 1 and report.summary.requests == 1
    end

    test "contains handles empty and numeric expectations; tool args may be JSON text" do
      lookup = ExAgent.Tool.new(name: "lookup", call: fn _ctx, _args -> "120" end)

      script = [
        {:tool_calls,
         [%Part.ToolCall{tool_name: "lookup", tool_call_id: "1", args: ~s({"id":"7"})}]},
        "Total: 120"
      ]

      agent = ExAgent.new(model: %TestModel{script: script}, tools: [lookup])
      only = Eval.evaluator("ok tuple", fn _ -> {true, nil} end)

      report =
        Eval.run(agent, [Case.new("n", "go", expected: 120)],
          evaluators: [
            Eval.contains(),
            Eval.tool_called("lookup", args: &(&1["id"] == "7")),
            only
          ]
        )

      assert [
               %{
                 passed: true,
                 scores: [%{score: 1.0}, %{passed: true}, %{passed: true, reason: nil}]
               }
             ] =
               report.results

      empty = Eval.run(agent, [Case.new("e", "go", expected: [])], evaluators: [Eval.contains()])
      assert [%{scores: [%{name: "contains", score: nil, passed: nil}]}] = empty.results
    end

    test "duplicate names, bad options and compare with added and removed cases" do
      agent = ExAgent.new(model: echo_model())

      assert_raise ArgumentError, ~r/unique/, fn ->
        Eval.run(agent, [Case.new("a", "x"), Case.new("a", "y")])
      end

      assert_raise ArgumentError, fn -> Eval.run(agent, cases(), run_opts: :bad) end
      assert_raise ArgumentError, fn -> Eval.run(agent, cases(), evaluators: Eval.contains()) end

      base = Eval.run(agent, Enum.take(cases(), 2), evaluators: [Eval.contains()])
      candidate = Eval.run(agent, Enum.drop(cases(), 1), evaluators: [Eval.contains()])

      assert %{added: ["peru"], removed: ["france"], regressed: [], improved: []} =
               Report.compare(base, candidate)
    end

    test "a small judge transcript keeps the edges of the receipt supporting the answer" do
      owner = self()

      reviewer = %TestModel{
        script: [
          fn messages, _ ->
            for %{parts: parts} <- messages,
                %Part.User{content: prompt} <- parts,
                do: send(owner, {:judged, prompt})

            "VERDICT: PASS"
          end
        ]
      }

      receipt = "START_RECEIPT " <> String.duplicate("x", 3000) <> " TOTAL_120"
      lookup = ExAgent.Tool.new(name: "lookup", call: fn _, _ -> receipt end)
      call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "receipt", args: %{}}

      agent =
        ExAgent.new(model: %TestModel{script: [{:tool_calls, [call]}, "120"]}, tools: [lookup])

      judge =
        Eval.judge(
          model: reviewer,
          criteria: "Verify the total against the receipt",
          max_transcript_bytes: 1024
        )

      assert %{summary: %{passed: 1}} =
               Eval.run(agent, [Case.new("receipt", "What is the total?")], evaluators: [judge])

      assert_receive {:judged, prompt}
      assert [_, transcript] = Regex.run(~r/<transcript>\n(.*?)\n<\/transcript>/s, prompt)
      assert byte_size(transcript) <= 1024

      assert transcript =~
               ~r/User: What is the total\?.*?\[1 entries omitted\].*?Tool lookup #1 returned: START_RECEIPT.*?bytes omitted.*?TOTAL_120.*?Assistant: 120/s
    end

    test "the judge prompt bounds each field and shows images as placeholders" do
      owner = self()

      reviewer = %TestModel{
        script: [
          fn [%{parts: parts} | _], _ ->
            send(
              owner,
              {:judged, Enum.find_value(parts, &(match?(%Part.User{}, &1) && &1.content))}
            )

            "VERDICT: PASS"
          end
        ]
      }

      big = "BEGIN" <> String.duplicate("🌍", 12_500) <> "END"
      agent = ExAgent.new(model: %TestModel{script: [big]})

      input = [
        %{"type" => "text", "text" => "Describe " <> big},
        %{"type" => "image", "data" => String.duplicate("Q", 40_000), "media_type" => "image/png"}
      ]

      Eval.run(agent, [Case.new("img", input, expected: big)],
        evaluators: [Eval.judge(model: reviewer, criteria: "c", max_transcript_bytes: 4_000)]
      )

      assert_receive {:judged, prompt}

      for {tag, first, last, limit} <- [
            {"task", "Describe BEGIN", "END [image]", 1_000},
            {"key_content", "BEGIN", "END", 1_000},
            {"answer", "BEGIN", "END", 2_000}
          ] do
        [_, field] = Regex.run(~r/<#{tag}>\n(.*?)\n<\/#{tag}>/s, prompt)
        assert String.valid?(field) and byte_size(field) <= limit
        assert String.starts_with?(field, first) and String.ends_with?(field, last)
        assert field =~ ~r/bytes omitted \.\.\.\]/
      end

      refute prompt =~ "tool result"
      refute prompt =~ "QQQQ"
      assert byte_size(prompt) < 4 * 4_000
    end
  end

  test "case construction rejects unknown, duplicate and non-keyword options" do
    for {options, message} <- [
          {[expectd: "Paris"], "unknown or duplicate Eval.Case options: [:expectd]"},
          {[expected: nil, expected: "Paris"],
           "unknown or duplicate Eval.Case options: [:expected]"},
          {[{"expected", "Paris"}], "Eval.Case options must be a keyword list"}
        ] do
      assert_raise ArgumentError, message, fn -> Case.new("capital", "Berlin", options) end
    end
  end

  test "case construction preserves a false reference, metadata and target options" do
    assert %Case{expected: false, metadata: %{language: "es"}, run_opts: [deps: :local]} =
             Case.new("closed", "Is the shop open?",
               expected: false,
               metadata: %{language: "es"},
               run_opts: [deps: :local]
             )
  end

  test "invalid suite options are rejected before the target or evaluators run" do
    owner = self()

    target = fn input, opts ->
      send(owner, {:target, opts})
      {:ok, %{output: input}}
    end

    criterion =
      Eval.evaluator("private criterion", fn _ ->
        send(owner, :evaluated)
        true
      end)

    cases = [Case.new("answer", "ok")]

    max_timeout = 4_294_967_295

    for {options, diagnostic} <- [
          {[evaluator: [criterion]], ":evaluator"},
          {[evaluators: [], evaluators: [criterion]], ":evaluators"},
          {%{"evaluators" => [criterion]}, "keyword list"},
          {[timeout: max_timeout + 1, evaluators: [criterion]], ":timeout"},
          {[timeout: Integer.pow(10, 24), evaluators: [criterion]], ":timeout"},
          {[evaluator_timeout: Integer.pow(10, 24), evaluators: [criterion]],
           ":evaluator_timeout"}
        ] do
      error = assert_raise ArgumentError, fn -> Eval.run(target, cases, options) end
      assert Exception.message(error) =~ diagnostic
      refute Exception.message(error) =~ criterion.name
      refute_received {:target, _}
      refute_received :evaluated
    end

    report =
      Eval.run(target, cases,
        timeout: max_timeout,
        evaluator_timeout: max_timeout,
        evaluators: [criterion],
        run_opts: [host_option: 7]
      )

    assert_received {:target, [host_option: 7]}
    assert_received :evaluated
    assert report.summary.evaluators[criterion.name].scored == 1
  end

  test "every case is checked before any target or grader runs" do
    owner = self()
    first = Case.new("first", "one")
    second = Case.new("second", "two")

    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn _, _ ->
              send(owner, :request)
              "ok"
            end
          ]
        }
      )

    target = fn input, opts ->
      send(owner, {:target, input, opts})
      {:ok, %{output: input}}
    end

    grade =
      Eval.evaluator("checked", fn _ ->
        send(owner, :graded)
        true
      end)

    options = [repeat: 2, evaluators: [grade]]

    for run <- [agent, target],
        {rows, error} <- [
          {[first, %{second | name: {:external, 2}}], "name of Eval case #2 must be a binary"},
          {[first, %{second | metadata: []}], ~s(metadata for case "second" must be a map)},
          {[first, %{second | run_opts: %{}}],
           ~s(invalid run options for case "second": run_opts must be a keyword list)},
          {[first, %{second | run_opts: [{"host", 1}]}],
           ~s(invalid run options for case "second": run_opts must be a keyword list)},
          {[first | :tail], "cases must be a list of ExAgent.Eval.Case structs"}
        ] do
      assert_raise ArgumentError, error, fn -> Eval.run(run, rows, options) end
      refute_received :request
      refute_received {:target, _, _}
      refute_received :graded
    end

    valid = Case.new("custom", {:input, 2}, run_opts: [tag: :one, tag: :two])
    assert %{summary: %{passed: 1}} = Eval.run(target, [valid], evaluators: [grade])
    assert_received {:target, {:input, 2}, [tag: :one, tag: :two]}
    assert_received :graded
  end

  test "agent targets validate every case's effective run options before dispatch" do
    owner = self()

    respond = fn _, _ ->
      send(owner, :model_request)
      "done"
    end

    agent = ExAgent.new(model: %TestModel{script: [respond]})

    grader =
      Eval.evaluator("grade", fn _ ->
        send(owner, :graded)
        true
      end)

    first = Case.new("first", "one")
    second = Case.new("second", "two")
    opts = [repeat: 2, evaluators: [grader]]

    for invalid <- [[deadine: :unused], [deps: 1, deps: 2], [message_history: ["raw"]], %{}] do
      assert_raise ArgumentError, ~r/invalid run options for case "second"/, fn ->
        Eval.run(agent, [first, %{second | run_opts: invalid}], opts)
      end

      refute_received :model_request
      refute_received :graded
    end

    fixed = Case.new("override", "ok", run_opts: [message_history: []])

    report =
      Eval.run(agent, [fixed],
        run_opts: [message_history: ["overridden"]],
        evaluators: [grader]
      )

    assert report.summary.passed == 1
    assert_received :model_request
  end

  test "invalid evaluator fields are rejected before targets or graders run" do
    owner = self()

    target = fn _, _ ->
      send(owner, :ran_target)
      {:ok, %{output: "same answer"}}
    end

    check =
      Eval.evaluator("criterion", fn _ ->
        send(owner, :graded)
        false
      end)

    for invalid <- [
          %{check | threshold: -1},
          %{check | threshold: 1.5},
          %{check | threshold: "0.5"},
          %{check | name: {:criterion, 1}},
          %{check | fun: fn -> true end}
        ] do
      assert_raise ArgumentError, fn ->
        Eval.run(target, [Case.new("one", "task")], evaluators: [check, invalid], repeat: 2)
      end

      refute_received :ran_target
      refute_received :graded
    end
  end

  test "a custom evaluator accepts one unambiguous threshold" do
    score = fn _ -> 0.75 end

    for {opts, message} <- [
          {[threshhold: 0.5], "unknown or duplicate Eval.evaluator options: [:threshhold]"},
          {[threshold: 0.5, threshold: 0.9],
           "unknown or duplicate Eval.evaluator options: [:threshold]"},
          {[{"threshold", 0.5}], "Eval.evaluator options must be a keyword list"}
        ] do
      assert_raise ArgumentError, message, fn -> Eval.evaluator("coverage", score, opts) end
    end

    checks = [
      Eval.evaluator("lenient", score, threshold: 0.5),
      Eval.evaluator("strict", score, threshold: 0.9)
    ]

    target = fn input, _opts -> {:ok, %{output: input}} end
    report = Eval.run(target, [Case.new("sample", "answer")], evaluators: checks)

    assert [%{scores: [%{score: 0.75, passed: true}, %{score: 0.75, passed: false}]}] =
             report.results
  end

  test "invalid arguments raise" do
    model = echo_model()
    agent = ExAgent.new(model: model)
    assert_raise ArgumentError, fn -> Eval.run(agent, [:nope]) end
    assert_raise ArgumentError, fn -> Eval.run(agent, cases(), concurrency: 0) end
    assert_raise ArgumentError, fn -> Eval.run(agent, cases(), evaluators: [fn _ -> true end]) end

    assert_raise ArgumentError, ~r/target must be an agent.*ExAgent\.new\(model: model\)/, fn ->
      Eval.run(model, cases())
    end

    assert_raise ArgumentError, fn -> Eval.evaluator("x", fn _ -> true end, threshold: 2) end
    assert_raise ArgumentError, fn -> Eval.judge(model: "test", criteria: "") end

    assert_raise ArgumentError, fn ->
      Eval.judge(model: "test", criteria: "c", max_transcript_bytes: 10)
    end

    assert_raise ArgumentError, fn -> Case.new("x", "y", run_opts: :bad) end
  end
end
