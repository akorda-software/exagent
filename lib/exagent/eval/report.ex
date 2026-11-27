defmodule ExAgent.Eval.Report do
  @moduledoc stability: :candidate
  @moduledoc """
  The results of `ExAgent.Eval.run/3` and their summary.

  **Stability — Candidate.**

  `summary` holds `runs`, `passed`, `pass_rate`, `errors`, per-evaluator
  `evaluators` (mean, pass rate and number of scores per name), per-case
  `cases` (`%{name => pass_rate}`), latency `duration_ms` (`p50`, `p95`, `max`),
  token, request and tool-call subtotals (failed runs included), and `cost_cents` (`nil`
  unless every run reported a cost). `known_cost_cents` sums the available
  costs and partial subtotals, including those of failed runs. It is `nil`
  when no run supplied a monetary amount.

  `summary.request_coverage` and `summary.tool_call_coverage` describe the
  counts received for `summary.requests` and `summary.tool_calls` independently.
  Each is `:complete` when every attempt supplied a count (zero included),
  `:partial` when only some did and `:unknown` when none did or the suite
  was empty. Counts from partial results of failed attempts contribute on
  the same basis. When a scenario turn is interrupted, counts from earlier
  turns have partial coverage. ExAgent counts tool calls reserved in admitted batches.

  Each evaluator has one entry in `summary.evaluators` (`ExAgent.Eval.run/3`
  rejects repeated names). Each run's `scores` retains the individual results.
  The `scored` count is the denominator for both the mean and pass rate.
  Skips contribute nothing. A name with no scores has no summary entry.
  Each evaluator entry has an `errors` count. It counts
  grading errors included as zeros in `scored`. When a scoring batch times
  out or exits, each discarded score counts once for its evaluator.
  `summary.grading_error_runs` counts each target attempt with one or more
  grading errors once. `summary.errors` counts failed target runs.

  In `summary.grading_coverage`, `total` counts attempts without a target
  error and `scored` counts how many received at least one emitted grade.
  The zero recorded for a grading error does not contribute to coverage.

  `summary.all_skipped_runs` counts successful target runs in which at least
  one evaluator was configured and every evaluator skipped. These runs neither
  pass nor count toward `grading_coverage.scored`.

  `summary.paused_runs` counts attempts that returned successfully with status
  `:paused`. Their evaluators can score whether the pause was expected.

  `summary.reliability` maps each `k` from 1 to the fewest attempts of any
  case (`:repeat` for `ExAgent.Eval.run/3`) to the mean over cases of
  `pass_at_k`, the chance that at least one of `k` attempts passes
  (`1 - C(n - c, k) / C(n, k)`), and `pass_all_k` (pass^k), the chance that
  all `k` pass (`C(c, k) / C(n, k)`), for a case with `c` passes in `n`
  attempts. `summary.case_reliability[name][k]` holds both metrics up to that
  case's own attempt count. Every attempt that does not pass counts against
  both metrics. Both maps are empty for an empty suite. The suite retains
  `pass_hat_k` as an alias for `pass_all_k`.

  `summary.grading` sums the usage of the grading models (`ExAgent.Eval.judge/1` and
  evaluators built with `:model`) over every attempt, in the shape of
  `ExAgent.Eval.Result` `grading`: known `input_tokens`, `output_tokens` and
  `requests` qualified by `token_coverage` and `request_coverage`,
  `cost_cents` (`nil` unless every graded attempt reported one) and
  `known_cost_cents`. It is `nil` when no attempt has grading usage, and it
  is not part of the target's totals above.

  `summary.simulation` sums the simulated users' usage in the same shape.
  Each simulated attempt also retains its stop reason in `Result.simulation`.

  `summary.warnings` lists `{:judge_same_model, evaluator}` for each
  evaluator whose model has the `{system, name}` of the `%ExAgent{}`
  target's model (any model of an `ExAgent.Models.Fallback`). A function
  target gets no warnings.

  `summary.token_coverage` qualifies the input and output subtotals separately.
  `:complete` means every run supplied that dimension, `:partial` means only
  a subtotal is known, and `:unknown` means no count was available.
  A complete count can include normalized provider usage. A run can retain a
  numeric count whose coverage is `:unknown`. Only counts with `:complete`
  or `:partial` coverage contribute to that dimension's subtotal. A partial
  count already summed within a run can include retained legacy counts whose
  individual coverage was unknown.
  """

  alias ExAgent.Eval.{Accounting, Fixtures, Provenance, Result, Statistics}

  defstruct results: [],
            summary: %{},
            cases: [],
            evaluators: [],
            mode: nil,
            suite: nil,
            created_at: nil,
            imported: false

  @doc """
  Project an evaluation report to its versioned JSON representation
  (`"format": "exagent.eval_report"`).

  Version 4 adds suite and case reliability and simulated-user accounting.
  Version 3 stores case digests, provenance flags and evaluator versions.
  A missing grading recording can add a portable `"diagnostic"` to its score.
  It omits the underlying inputs and reviewer configuration. Errors keep
  only their portable diagnostic. Pass `version: 3` to export without the
  version 4 fields. Versions 1 and 2 additionally omit comparison provenance. Version 1
  also omits turn metadata and interrupted request and tool-call subtotals.

  By default, the map omits output previews and writes score reasons as
  `null`. Pass `include_content: true` to include both, as with the Eval
  CLI's `--include-content`. With content enabled, `:output_preview` sets
  the byte limit per output (0 to 1,024, default 1,024). A limit of zero
  omits the field. `reasons: false` writes `null` in place of score reasons,
  which otherwise keep up to 2,048 bytes and can quote a reviewer's reasoning.
  """
  @spec to_map(%__MODULE__{}, keyword()) :: {:ok, map()} | {:error, :invalid_report}
  defdelegate to_map(report, opts \\ []), to: ExAgent.Eval.ReportJSON

  @doc """
  Load a versioned report, recalculating its summary. Reading is strict: an
  unknown key or value is `{:error, :invalid_report}` and another version is
  `{:error, {:unsupported_report_version, v}}`. A repeated attempt returns
  `{:error, {:duplicate_attempt, {case_name, attempt}}}`. The reader
  derives passes, reliability and grading coverage from the scores in versions
  1–4. Version 4 also checks the supplied reliability against that calculation.
  Versions 1 and 2 have incomplete comparison provenance. The reader works
  in a fresh VM, before the application starts.
  """
  @spec from_map(term()) ::
          {:ok, %__MODULE__{}}
          | {:error,
             :invalid_report
             | {:unsupported_report_version, term()}
             | {:duplicate_attempt, {String.t(), pos_integer()}}}
  defdelegate from_map(map), to: ExAgent.Eval.ReportJSON

  @doc false
  def describe(report, cases, evaluators, opts) do
    evaluators = Enum.map(evaluators, &Map.take(&1, [:name, :threshold, :version]))
    fixtures = opts[:fixtures]

    %{
      report
      | cases: Enum.map(cases, &Provenance.describe_case(&1, evaluators, opts)),
        evaluators: evaluators,
        created_at: DateTime.to_iso8601(DateTime.utc_now()),
        mode: if(fixtures, do: Keyword.get(fixtures, :mode, :replay), else: :live)
    }
  end

  @type t :: %__MODULE__{results: [Result.t()], summary: map()}

  @doc false
  def new(results), do: %__MODULE__{results: results, summary: summarize(results)}

  defp summarize(results) do
    runs = length(results)
    passed = Enum.count(results, & &1.passed)
    ok = Enum.reject(results, & &1.error)
    {requests, request_coverage} = counter_summary(results, :requests, runs)
    {tool_calls, tool_call_coverage} = counter_summary(results, :tool_calls, runs)
    counts = Statistics.counts(results)

    case_reliability =
      Map.new(counts, fn {name, count} -> {name, Statistics.case_reliability(count)} end)

    %{
      runs: runs,
      passed: passed,
      pass_rate: ratio(passed, runs),
      errors: runs - length(ok),
      grading_coverage: %{scored: Enum.count(ok, &Result.scored?(&1.scores)), total: length(ok)},
      grading_error_runs: grading_error_runs(results),
      all_skipped_runs: all_skipped_runs(results),
      paused_runs: Enum.count(results, &paused?/1),
      reliability: Statistics.reliability(case_reliability),
      case_reliability: case_reliability,
      evaluators: evaluators(results),
      cases:
        Map.new(counts, fn {name, {passes, attempts}} -> {name, ratio(passes, attempts)} end),
      duration_ms: percentiles(results |> Enum.map(& &1.duration_ms) |> Enum.reject(&is_nil/1)),
      # Failed runs count what they spent.
      input_tokens: known_tokens(results, :input, :input_tokens),
      output_tokens: known_tokens(results, :output, :output_tokens),
      token_coverage: token_coverage(results),
      requests: requests,
      request_coverage: request_coverage,
      tool_calls: tool_calls,
      tool_call_coverage: tool_call_coverage,
      known_cost_cents: known_cost(results),
      cost_cents:
        if(results != [] and Enum.all?(results, &is_number(&1.cost_cents)),
          do: sum(results, :cost_cents),
          else: nil
        ),
      grading: Accounting.combine(for %{grading: %{} = grading} <- results, do: grading),
      simulation:
        Accounting.combine(for %{simulation: %{usage: %{} = usage}} <- results, do: usage),
      warnings: []
    }
  end

  defp all_skipped_runs(results) do
    Enum.count(results, fn r ->
      is_nil(r.error) and r.scores != [] and not Result.grading_error?(r.scores) and
        Enum.all?(r.scores, &is_nil(&1.score))
    end)
  end

  defp paused?(result), do: is_nil(result.error) and result.run_status == :paused

  defp known_tokens(results, dimension, field) do
    for result <- results,
        run_coverage(result, dimension) in [:complete, :partial],
        reduce: 0 do
      total -> total + (Map.get(result, field) || 0)
    end
  end

  defp token_coverage(results) do
    for dimension <- [:input, :output], into: %{} do
      coverage =
        Enum.reduce_while(results, nil, fn result, previous ->
          current = run_coverage(result, dimension)

          if is_nil(previous) or current == previous,
            do: {:cont, current},
            else: {:halt, :partial}
        end)

      {dimension, coverage || :unknown}
    end
  end

  defp run_coverage(result, dimension), do: Map.get(result.token_coverage, dimension, :unknown)

  defp evaluators(results) do
    results
    |> Enum.flat_map(& &1.scores)
    |> Enum.reject(&is_nil(&1.score))
    |> Enum.group_by(& &1.name)
    |> Map.new(fn {name, scores} ->
      scored = length(scores)

      {name,
       %{
         scored: scored,
         errors: Enum.count(scores, &(Map.get(&1, :error) == true)),
         mean: Enum.sum(Enum.map(scores, & &1.score)) / scored,
         pass_rate: ratio(Enum.count(scores, & &1.passed), scored)
       }}
    end)
  end

  defp usage_origin(:replay), do: " (recorded usage and cost)"
  defp usage_origin(:record_missing), do: " (replayed and newly recorded usage)"
  defp usage_origin(_), do: ""

  defp ratio(_, 0), do: 0.0
  defp ratio(n, d), do: n / d

  defp grading_error_runs(results) do
    Enum.count(results, fn result ->
      is_nil(result.error) and Result.grading_error?(result.scores)
    end)
  end

  defp sum(results, key), do: results |> Enum.map(&(Map.get(&1, key) || 0)) |> Enum.sum()

  defp counter_summary(results, key, runs) do
    counts = for %{^key => n} <- results, is_integer(n) and n >= 0, do: n

    coverage =
      case length(counts) do
        0 -> :unknown
        ^runs -> if(Enum.any?(results, & &1.incomplete_turn), do: :partial, else: :complete)
        _ -> :partial
      end

    {Enum.sum(counts), coverage}
  end

  defp known_cost(results) do
    Enum.reduce(results, nil, fn result, sum ->
      cost = result.known_cost_cents
      if is_number(cost) and cost >= 0, do: (sum || 0) + cost, else: sum
    end)
  end

  defp percentiles([]), do: %{p50: nil, p95: nil, max: nil}

  defp percentiles(values) do
    sorted = Enum.sort(values)
    at = fn p -> Enum.at(sorted, min(length(sorted) - 1, ceil(p * length(sorted)) - 1)) end
    %{p50: at.(0.5), p95: at.(0.95), max: List.last(sorted)}
  end

  @doc """
  Compare a candidate report with a baseline. `added` and `removed` list
  cases unique to one side. `pass_rate_delta` compares all attempts in each
  suite. `common_case_pass_rate_delta` averages the change across all shared
  case names, weighted equally. It is nil when `common_case_count` is zero.
  These suite and shared-name deltas are descriptive.

  Comparable cases have scoring evidence and matching, verified digests in
  both reports. A target error is evidence of failure. An attempt that
  completed the target contributes evidence if at least one grade was
  emitted and no grader reported an error.
  The digest binds the input, expectations, case metadata, run
  options, execution and grading timeouts, and versioned evaluators. A
  scenario also binds its review configuration. The target may change. See
  `ExAgent.Eval.Case.new/3` and `ExAgent.Eval.evaluator/3` for host versions.
  `comparable_case_count` counts the eligible pairs. `changed_cases` lists
  shared names with verified but different digests. `unverified_cases`
  lists shared names with incomplete provenance. `ungraded_cases` lists
  shared names with matching verified digests and no eligible attempts on
  one or both sides.

  `regressed` and `improved` list point changes on comparable cases.
  The judgement is `verdict` (`method: "beta_paired_v1"`). Each comparable
  case with `c` passes in `n` attempts has the posterior
  `Beta(1 + c, 1 + n - c)` in each report. `pass_rate_delta_interval` is the
  95% interval `{low, high}` of the mean change in those posterior means over
  those pairs (normal approximation of a sum of independent cases). The
  interval is nil without comparable cases. `verdict` is `:regressed` when
  `high < 0`, `:improved` when `low > 0`, and `:inconclusive` when the
  interval includes zero. `:no_common_cases` means no shared names and
  `:no_comparable_cases` means none of the shared cases could be paired.
  `significant_regressions` lists, as
  `{name, before, after, probability}`, the comparable cases whose candidate is
  worse with posterior probability `P(p_candidate < p_base) >= 0.95`,
  computed exactly: a single pass that becomes a failure with one attempt
  each gives 5/6 and is not significant. A failed run counts as a failed
  attempt. The inference applies to this fixed subset of the suite.
  """
  @spec compare(t(), t()) :: %{
          regressed: [{String.t(), float(), float()}],
          improved: [{String.t(), float(), float()}],
          added: [String.t()],
          removed: [String.t()],
          pass_rate_delta: float(),
          common_case_count: non_neg_integer(),
          comparable_case_count: non_neg_integer(),
          common_case_pass_rate_delta: float() | nil,
          pass_rate_delta_interval: {float(), float()} | nil,
          verdict:
            :improved | :regressed | :inconclusive | :no_common_cases | :no_comparable_cases,
          significant_regressions: [{String.t(), float(), float(), float()}],
          changed_cases: [String.t()],
          unverified_cases: [String.t()],
          ungraded_cases: [String.t()],
          method: String.t()
        }
  def compare(%__MODULE__{summary: base} = before, %__MODULE__{summary: candidate} = later) do
    shared =
      for {name, before_rate} <- base.cases,
          Map.has_key?(candidate.cases, name),
          do: {name, before_rate, Map.fetch!(candidate.cases, name)}

    count = length(shared)
    {pairs, changed, unverified, ungraded} = comparable_cases(shared, before, later)
    interval = pairs |> Enum.map(fn {_, _, _, b, c} -> {b, c} end) |> Statistics.delta_interval()

    %{
      regressed: for({name, b, a, _, _} <- pairs, a < b, do: {name, b, a}),
      improved: for({name, b, a, _, _} <- pairs, a > b, do: {name, b, a}),
      added: Enum.sort(Map.keys(candidate.cases) -- Map.keys(base.cases)),
      removed: Enum.sort(Map.keys(base.cases) -- Map.keys(candidate.cases)),
      pass_rate_delta: candidate.pass_rate - base.pass_rate,
      common_case_count: count,
      comparable_case_count: length(pairs),
      common_case_pass_rate_delta: common_delta(shared, count, base, candidate),
      pass_rate_delta_interval: interval,
      verdict: verdict(interval, count),
      significant_regressions: significant_regressions(pairs),
      changed_cases: Enum.sort(changed),
      unverified_cases: Enum.sort(unverified),
      ungraded_cases: Enum.sort(ungraded),
      method: "beta_paired_v1"
    }
  end

  defp comparable_cases(shared, before, later) do
    base_digests = verified_digests(before)
    candidate_digests = verified_digests(later)
    base_counts = before.results |> Enum.filter(&Result.evidence?/1) |> Statistics.counts()
    candidate_counts = later.results |> Enum.filter(&Result.evidence?/1) |> Statistics.counts()

    {pairs, changed, unverified, ungraded} =
      Enum.reduce(shared, {[], [], [], []}, fn {name, _, _},
                                               {pairs, changed, unverified, ungraded} ->
        case {base_digests[name], candidate_digests[name], base_counts[name],
              candidate_counts[name]} do
          {digest, digest, {b, bn} = baseline, {c, cn} = candidate} when is_binary(digest) ->
            pair = {name, b / bn, c / cn, baseline, candidate}
            {[pair | pairs], changed, unverified, ungraded}

          {digest, digest, _, _} when is_binary(digest) ->
            {pairs, changed, unverified, [name | ungraded]}

          {left, right, _, _} when is_binary(left) and is_binary(right) and left != right ->
            {pairs, [name | changed], unverified, ungraded}

          _ ->
            {pairs, changed, [name | unverified], ungraded}
        end
      end)

    {Enum.sort(pairs), changed, unverified, ungraded}
  end

  defp verified_digests(report) do
    Map.new(for %{verified: true, name: name, digest: digest} <- report.cases, do: {name, digest})
  end

  defp verdict(nil, 0), do: :no_common_cases
  defp verdict(nil, _count), do: :no_comparable_cases
  defp verdict({_low, high}, _count) when high < 0, do: :regressed
  defp verdict({low, _high}, _count) when low > 0, do: :improved
  defp verdict(_interval, _count), do: :inconclusive

  defp significant_regressions(pairs) do
    for {name, b, a, base, candidate} <- pairs,
        {num, den} = probability = Statistics.regression_probability(base, candidate),
        Statistics.significant?(probability),
        do: {name, b, a, num / den}
  end

  defp common_delta([], 0, _base, _candidate), do: nil

  defp common_delta(shared, count, base, candidate) do
    with {base_passes, base_repeat} <- shared_passes(base, shared),
         {candidate_passes, candidate_repeat} <- shared_passes(candidate, shared) do
      (candidate_passes * base_repeat - base_passes * candidate_repeat) /
        (count * base_repeat * candidate_repeat)
    else
      nil -> Enum.reduce(shared, 0.0, fn {_, b, a}, sum -> sum + (a - b) end) / count
    end
  end

  # Eval.run executes the same number of attempts per case, including failures.
  # Recover a count only when it gives back the stored rate at that repeat count.
  # Above this scale a float can lose the precision needed to recover a count.
  @max_recoverable_repeat 2 ** 52
  defp shared_passes(%{cases: cases, runs: runs}, shared)
       when is_integer(runs) and runs > 0 and rem(runs, map_size(cases)) == 0 and
              div(runs, map_size(cases)) <= @max_recoverable_repeat do
    repeats = div(runs, map_size(cases))

    Enum.reduce_while(shared, {0, repeats}, fn {name, _, _}, {sum, _} ->
      rate = Map.fetch!(cases, name)
      passes = round(rate * repeats)

      if passes / repeats == rate,
        do: {:cont, {sum + passes, repeats}},
        else: {:halt, nil}
    end)
  end

  defp shared_passes(_summary, _shared), do: nil

  @doc """
  A plain-text summary and the failed runs, for a console or CI log.
  Pass `:include_content` as `true` to include evaluator reasons and detailed
  target errors. By default, failures show evaluator names or a portable
  error diagnostic.

  When an evaluator skips, the summary lists its name and number of skips.
  A total below 0.01 cents keeps its reported precision. Integer totals
  are shown exactly, and larger floating-point totals are rounded to two decimals.
  Invalid UTF-8 is replaced in the formatted text. Results retain the original values.
  """
  @spec format(t(), keyword()) :: String.t()
  def format(%__MODULE__{results: results, summary: s, mode: mode} = report, opts \\ []) do
    [include_content: include_content] =
      ExAgent.Options.validate!(opts, "Report.format", include_content: false)

    ExAgent.Options.check!(
      is_boolean(include_content),
      "Report.format",
      :include_content,
      "a boolean"
    )

    coverage = s.token_coverage
    skipped = s.all_skipped_runs
    paused = s.paused_runs

    pause_lines =
      if paused > 0 do
        attempts = for r <- results, paused?(r), do: "#{r.case} ##{r.attempt}"

        [
          "Paused runs (#{paused}) — #{Enum.join(attempts, ", ")}. For final outputs, require paused_runs == 0."
        ]
      else
        []
      end

    header =
      "Eval: #{s.passed}/#{s.runs} passed (#{percent(s.pass_rate)}), target errors: #{s.errors}" <>
        format_grading_errors(s) <>
        ", graded: #{s.grading_coverage.scored}/#{s.grading_coverage.total}" <>
        ", " <>
        "p50 #{s.duration_ms.p50 || "-"} ms, p95 #{s.duration_ms.p95 || "-"} ms, " <>
        "#{format_tokens(s.input_tokens, coverage.input)} in / #{format_tokens(s.output_tokens, coverage.output)} out tokens" <>
        format_cost(s) <> usage_origin(mode)

    evaluators =
      s.evaluators
      |> Enum.sort()
      |> Enum.map(fn {name, e} ->
        line = "  #{name}: pass #{percent(e.pass_rate)}, mean #{Float.round(e.mean, 2)}"
        if e.errors > 0, do: line <> ", grading errors #{e.errors}", else: line
      end)

    failures =
      results
      |> Enum.filter(&Result.failed?/1)
      |> Enum.map(fn r ->
        why =
          case Fixtures.diagnostic(r) do
            nil -> failure_detail(r, report.imported, include_content)
            diagnostic -> Fixtures.message(diagnostic)
          end

        "  FAIL #{r.case} ##{r.attempt}: #{why}"
      end)

    Enum.join(
      [header] ++
        usage_lines("Grading", s.grading, mode) ++
        usage_lines("Simulated user", s.simulation, mode) ++
        warning_lines(s) ++
        reliability_lines(s) ++
        pause_lines ++
        if(skipped > 0, do: ["Runs where every evaluator skipped: #{skipped}"], else: []) ++
        skipped_evaluation_lines(results) ++
        evaluators ++ if(failures == [], do: [], else: ["Failures:" | failures]),
      "\n"
    )
    |> String.replace_invalid()
  end

  defp failure_detail(%{error: error}, imported, include_content)
       when error not in [nil, false] do
    diagnostic =
      if include_content or imported, do: error, else: ExAgent.ErrorProjection.diagnostic(error)

    "error " <> inspect(diagnostic, limit: 5, printable_limit: 200)
  end

  defp failure_detail(result, _imported, include_content) do
    result.scores
    |> Enum.filter(&(&1.passed == false))
    |> Enum.map_join("; ", fn
      %{name: name, reason: reason} when include_content and is_binary(reason) ->
        name <> " (" <> String.slice(reason, 0, 200) <> ")"

      %{name: name} ->
        name
    end)
  end

  defp usage_lines(_label, nil, _mode), do: []

  defp usage_lines(label, usage, mode) do
    requests =
      case usage.request_coverage do
        :unknown -> "unknown"
        :partial -> "#{usage.requests} (partial)"
        :complete -> Integer.to_string(usage.requests)
      end

    [
      "#{label}: #{format_tokens(usage.input_tokens, usage.token_coverage.input)} in / " <>
        "#{format_tokens(usage.output_tokens, usage.token_coverage.output)} out tokens, " <>
        "#{requests} requests" <> format_cost(usage) <> usage_origin(mode)
    ]
  end

  defp warning_lines(%{warnings: warnings}) do
    for {:judge_same_model, name} <- warnings do
      "Warning: evaluator #{inspect(name)} grades with the target's model, " <>
        "which tends to favour its own answers"
    end
  end

  # pass@k and pass^k at the largest k, once a case has several attempts.
  defp reliability_lines(%{reliability: reliability}) when map_size(reliability) > 1 do
    k = reliability |> Map.keys() |> Enum.max()
    %{pass_at_k: at, pass_all_k: all} = Map.fetch!(reliability, k)
    ["Reliability over #{k} attempts: pass@#{k} #{percent(at)}, pass^#{k} #{percent(all)}"]
  end

  defp reliability_lines(_summary), do: []

  defp format_grading_errors(%{grading_error_runs: count}) when count > 0,
    do: ", runs with grading errors: #{count}"

  defp format_grading_errors(_summary), do: ""

  defp skipped_evaluation_lines(results) do
    counts =
      for result <- results,
          %{name: name, score: nil, passed: nil} = score <- result.scores,
          score[:error] != true,
          reduce: %{} do
        counts -> Map.update(counts, name, 1, &(&1 + 1))
      end

    case Enum.sort(counts) do
      [] ->
        []

      skips ->
        [
          "Skipped evaluations: " <>
            Enum.map_join(skips, ", ", fn {name, n} -> "#{name} (#{n})" end)
        ]
    end
  end

  defp percent(rate) do
    case round(rate * 100) do
      100 when rate < 1 -> ">99%"
      0 when rate > 0 -> "<1%"
      value -> "#{value}%"
    end
  end

  defp format_cost(%{cost_cents: cents}) when is_number(cents) do
    display = if is_float(cents) and cents >= 0.01, do: Float.round(cents, 2), else: cents
    ", #{display} cents"
  end

  defp format_cost(%{known_cost_cents: nil}), do: ""

  defp format_cost(%{known_cost_cents: subtotal}),
    do: ", known subtotal #{subtotal} cents (partial)"

  defp format_tokens(_, :unknown), do: "unknown"
  defp format_tokens(n, :partial), do: "#{n} (partial)"
  defp format_tokens(n, :complete), do: Integer.to_string(n)
end
