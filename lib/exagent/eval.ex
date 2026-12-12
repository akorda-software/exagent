defmodule ExAgent.Eval do
  @moduledoc stability: :stable
  @moduledoc """
  Measure an agent on a set of cases: run each case, score the result with
  evaluators and summarize pass rate, latency, usage and cost.

  **Stability — Stable.**

      cases = [
        ExAgent.Eval.Case.new("refund", "Refund order 7", expected: "refunded"),
        ExAgent.Eval.Case.new("lookup", "Where is order 9?", expected: "shipped")
      ]

      report =
        ExAgent.Eval.run(agent, cases,
          evaluators: [
            ExAgent.Eval.contains(),
            ExAgent.Eval.tool_called("lookup_order")
          ],
          concurrency: 4,
          repeat: 3
        )

      IO.puts(ExAgent.Eval.Report.format(report))
      report.summary.pass_rate

  Use it to compare prompts, models or tools before shipping a change
  (`ExAgent.Eval.Report.compare/2` lists the cases that regressed), or in CI with
  a pass-rate threshold. Replay uses recorded model responses and usage. Live
  runs and explicit recordings can incur provider costs.

  ## Targets

  The target is an `%ExAgent{}` agent, run with `ExAgent.run/3`, or a function
  `fn input, run_opts -> ExAgent.run(...) end` returning `{:ok, result}` or
  `{:error, reason}`, for agents that need per-case setup.

  For a multi-turn agent target, use a candidate `ExAgent.Eval.Scenario` as the case
  input. One attempt covers the whole conversation under the same timeout. The
  final turn provides `:result` and `:output`. Evaluators can inspect each
  turn in `:trajectory`, and `tool_called/2` counts calls across all turns.
  A scenario with an `ExAgent.Eval.Simulator` also provides `:simulation`.

  ## Evaluators

  An evaluator has a name and a function of the case's outcome (`t:outcome/0`)
  that returns `true`, `false`, a score between `0` and `1`, `{score, reason}` or
  `:skip`. Return `{:error, reason}` with a text reason if grading could not
  finish. This records a grading error and fails at every threshold.
  A result passes an evaluator when its score is at least the
  evaluator's threshold (default `1.0`, so a boolean must be `true`). Build one
  with `evaluator/3` or use the built-ins `equals/1`, `contains/1`,
  `matches/2`, `tool_called/2` and `tool_arguments/1`. Model-based `judge/1`
  is candidate. A case whose run fails, raises or
  times out gets no scores and does not pass. An evaluator that raises
  records a grading error. An attempt passes when it has at least one
  emitted grade and every check passes or skips. Coverage of emitted
  grades is available in `report.summary.grading_coverage`.

  ## Grading usage

  An evaluator that calls a model reports what it spent as a third element:
  `{score, reason, usage}` or `{:error, reason, usage}`, where `usage` is the
  `%ExAgent.Result{}` of a grading run, its `%ExAgent.RunError{}`, an
  `%ExAgent.Message.Usage{}` or a list of them. The report keeps it apart
  from the target's usage, in `Result.grading` and `summary.grading`.
  `judge/1` reports its reviewer's runs. Build a model-calling evaluator with
  `evaluator/3`'s `:model` option, so that a score without usage, an
  exception or a timeout leaves its grading unknown instead of none.
  The candidate `calibration/3` measures an evaluator against human labels.
  """

  alias ExAgent.Eval.{
    Accounting,
    Capture,
    Case,
    Evaluator,
    Fixtures,
    Provenance,
    Report,
    Result,
    Scenario
  }

  alias ExAgent.Eval.ToolArguments
  alias ExAgent.{Fixture, Message, Options, Retention}
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Tool.OutputLimit

  # Fields read from the target result by result/2. Output is carried separately.
  @report_fields [:status, :usage, :usage_status, :request_count, :tool_calls, :cost_cents]
  # Same per-operation limit as ExAgent.Jobs.
  @max_timeout_ms 4_294_967_295

  @typedoc "What evaluators receive for one run of one case."
  @typedoc candidate_fields: [:trajectory, :simulation]
  @type outcome :: %{
          required(:case) => Case.t(),
          required(:output) => term(),
          required(:result) => ExAgent.result() | nil,
          required(:error) => term() | nil,
          optional(:fixture) => ExAgent.Fixture.t(),
          optional(:trajectory) => [map()],
          optional(:simulation) => map()
        }

  @typedoc "What a grading run reports: see the moduledoc's Grading usage."
  @type usage ::
          ExAgent.Result.t()
          | ExAgent.RunError.t()
          | ExAgent.Message.Usage.t()
          | [ExAgent.Result.t() | ExAgent.RunError.t() | ExAgent.Message.Usage.t()]

  @type score ::
          boolean()
          | number()
          | :skip
          | {boolean() | number() | :skip, String.t() | nil}
          | {boolean() | number() | :skip, String.t() | nil, usage()}
          | {:error, String.t()}
          | {:error, String.t(), usage()}

  @doc """
  Build an evaluator from a name and a function of `t:outcome/0`.
  Return `{:error, reason}` when the evaluator cannot grade the outcome.
  The report retains the text reason, marks the score as an error and assigns zero.
  A score or `:skip` may carry one optional explanation in a pair.
  Nesting that pair inside another pair records a grading error.
  With `:fixtures`, the outcome carries the case's `:fixture`; an evaluator
  that calls a model passes it as `fixture:` to `ExAgent.run/3` so its
  grading requests record and replay with the case, and returns the run's
  result as the third element so the report counts its usage:

      Eval.evaluator("faithful", fn outcome ->
        case ExAgent.run(grader, prompt(outcome), fixture: outcome[:fixture]) do
          {:ok, result} -> {result.output == "yes", nil, result}
          {:error, error} -> {:error, "grader failed", error}
        end
      end, model: grader.model)

  A third element that is not a usage (see `t:usage/0`) records a grading
  error.

  Options: `:threshold` (default `1.0`) and `:model`, the model the
  evaluator grades with, in any form `ExAgent.new/1` accepts. With `:model`,
  a score without usage, an exception or a timeout leaves the attempt's
  grading unknown instead of none, and the report warns when it is the
  target's model (`summary.warnings`). Unknown or duplicate keys and a model
  that does not resolve raise `ArgumentError` when the evaluator is
  constructed.

  Set `:version` to a non-secret UTF-8 identifier of 1 to 512 bytes for
  baseline comparisons or `ExAgent.Eval.Online`. Change it when the scoring
  code or configuration changes. Evaluators without a version can score cases and
  contribute to pass-rate summaries, with incomplete comparison provenance.
  """
  @spec evaluator(String.t(), (outcome() -> score()), keyword()) :: Evaluator.t()
  def evaluator(name, fun, opts \\ []) when is_binary(name) and is_function(fun, 1) do
    validate_options!(opts, "Eval.evaluator", [:threshold, :model, :version])
    version = evaluator_version!(opts, "Eval.evaluator")

    model =
      case Keyword.fetch(opts, :model) do
        :error ->
          nil

        {:ok, spec} ->
          case ExAgent.Model.resolve(spec) do
            {:ok, model} -> model
            {:error, _} -> ExAgent.Options.invalid!("Eval.evaluator", :model, "a model")
          end
      end

    evaluator = %Evaluator{
      name: name,
      fun: fun,
      threshold: Keyword.get(opts, :threshold, 1.0),
      model: model,
      version: version
    }

    unless valid_evaluator?(evaluator),
      do: raise(ArgumentError, "threshold must be a number between 0 and 1")

    evaluator
  end

  @run_options [
    :evaluators,
    :concurrency,
    :timeout,
    :evaluator_timeout,
    :repeat,
    :fixtures,
    :run_opts
  ]
  @doc validated_options: {@run_options, []}, candidate_variants: [:scenario]
  @doc """
  Run every case and score it. Passing a scripted or simulated scenario as
  a case's input is candidate.

  Options:

    * `:evaluators` — list of `t:ExAgent.Eval.Evaluator.t/0` (default `[]`: a
      case passes when its run succeeds).
    * `:concurrency` — runs (and scorings) at a time (default `4`).
    * `:timeout` — milliseconds per run (default `120_000`); a run that exceeds
      it is killed and its result's `error` is `:timeout`.
    * `:evaluator_timeout` — milliseconds to score one run with all evaluators
      (default `120_000`); when exceeded, every evaluator of that run fails with
      a timeout reason. Scoring time is not part of the run's `duration_ms`.
    * `:repeat` — runs per case (default `1`).
    * `:fixtures` — per-case cassette options including required `:dir`, optional
      `:mode` (defaults to `:replay`), `:tool_stubs` for strict tool dispatch,
      `:stream_events` for exact sequence capture and redaction callbacks for
      `ExAgent.Fixture.open/2`.
    * `:run_opts` — options for every run, merged under each case's own.

  Unknown or duplicate suite options raise `ArgumentError` before any target
  runs. Pass options for the target in `:run_opts`.
  For an `ExAgent` target, Eval merges each case's overrides with the suite
  defaults and checks the option names and message history before starting
  the first case. Invalid options raise `ArgumentError` with the case name.
  A function target defines its own option contract.
  Both `:timeout` and `:evaluator_timeout` accept integers from 1 through
  4_294_967_295 milliseconds.

  Before either kind of target runs, every case must have a unique binary name,
  map metadata and a keyword list of run options. Evaluator names identify metrics in the report.
  Before starting any attempts, Eval checks that each evaluator has a binary
  name, a one-argument function, a numeric threshold from 0 through 1 and
  a valid identifier when versioned.
  Invalid evaluator definitions and repeated evaluator names raise
  `ArgumentError`: give each criterion its own `:name`.

  Without evaluators, workers discard unused target history before completed
  cases wait for an earlier case. With evaluators, scoring starts after the
  target runs finish. Each grader sees the full result for its case. As the
  scores are collected in order, the runner releases fields that the report omits.

  A target that raises, exits or throws produces a
  failed result; so does an evaluator, which then scores `0` and fails
  regardless of its threshold.
  """
  @spec run(ExAgent.t() | (term(), keyword() -> term()), [Case.t()], keyword()) :: Report.t()
  def run(target, cases, opts \\ []), do: run_suite(target, cases, opts, nil)

  @doc false
  def run_with_trace(target, cases, opts, trace) when is_function(trace, 1),
    do: run_suite(target, cases, opts, trace)

  @doc false
  def validate_run!(target, cases, opts) do
    validate_options!(opts, "Eval.run", @run_options)

    evaluators = Keyword.get(opts, :evaluators, [])
    concurrency = positive!(opts, :concurrency, 4)
    timeout = timeout!(opts, :timeout)
    evaluator_timeout = timeout!(opts, :evaluator_timeout)
    repeat = positive!(opts, :repeat, 1)
    run_opts = Keyword.get(opts, :run_opts, [])

    validate_cases!(cases, 1)

    unless length(Enum.uniq_by(cases, & &1.name)) == length(cases),
      do: raise(ArgumentError, "case names must be unique")

    unless is_list(evaluators) and Enum.all?(evaluators, &valid_evaluator?/1),
      do: raise(ArgumentError, "evaluators must be a list built with ExAgent.Eval functions")

    unless Keyword.keyword?(run_opts), do: raise(ArgumentError, "run_opts must be a keyword list")

    unless match?(%ExAgent{}, target) or is_function(target, 2) do
      raise ArgumentError,
            "target must be an agent or a function of (input, run_opts). " <>
              "To evaluate a model, pass ExAgent.new(model: model)."
    end

    if is_struct(target, ExAgent), do: Enum.each(cases, &validate_case_options!(&1, run_opts))

    Enum.each(cases, &Capture.validate_replay!(&1, target, opts[:fixtures]))

    for %Case{input: %Scenario{} = scenario} = c <- cases do
      Scenario.validate!(scenario, target, Keyword.merge(run_opts, c.run_opts), opts[:fixtures])
    end

    unique_evaluators!(evaluators)

    {evaluators, concurrency, timeout, evaluator_timeout, repeat, run_opts}
  end

  defp run_suite(target, cases, opts, trace) do
    {evaluators, concurrency, timeout, evaluator_timeout, repeat, run_opts} =
      validate_run!(target, cases, opts)

    # Names are reused in scores, summaries and provenance across all attempts.
    cases = Enum.map(cases, &%{&1 | name: Retention.detach_binary(&1.name)})

    evaluators =
      Enum.map(evaluators, fn e ->
        %{e | name: Retention.detach_binary(e.name), version: Retention.detach_binary(e.version)}
      end)

    runs = for c <- cases, attempt <- 1..repeat, do: {c, attempt}

    # Unlinked tasks: a process the target links to and that crashes must not
    # take the caller down with it.
    {:ok, sup} = Task.Supervisor.start_link()
    checkpoints = :ets.new(:scenario_counts, [:set, :public])

    try do
      Fixtures.with_cases(cases, opts[:fixtures], fn fixtures ->
        runs =
          for {c, i} <- runs, do: {c, i, ExAgent.Eval.Fixtures.for_attempt(fixtures, c.name, i)}

        report =
          execute(
            sup,
            checkpoints,
            target,
            runs,
            evaluators,
            run_opts,
            concurrency,
            timeout,
            evaluator_timeout,
            trace
          )

        ExAgent.Eval.Fixtures.finish(report, fixtures, opts[:fixtures] || [])
        |> Report.describe(cases, evaluators,
          fixtures: opts[:fixtures],
          run_opts: run_opts,
          timeout: timeout,
          evaluator_timeout: evaluator_timeout
        )
        |> put_warnings(target, evaluators)
      end)
    after
      Supervisor.stop(sup)
      :ets.delete(checkpoints)
    end
  end

  # A grader on the target's own model favours that model's answers.
  defp put_warnings(report, %ExAgent{model: model}, evaluators) do
    target = identities(model)

    warnings =
      for %Evaluator{model: grader, name: name} <- evaluators,
          grader != nil,
          not MapSet.disjoint?(target, identities(grader)),
          do: {:judge_same_model, name}

    put_in(report.summary.warnings, warnings)
  end

  defp put_warnings(report, _target, _evaluators), do: report

  defp identities(%ExAgent.Models.Fallback{models: models}),
    do: models |> Enum.map(&identities/1) |> Enum.reduce(MapSet.new(), &MapSet.union/2)

  defp identities(model) do
    MapSet.new([{ExAgent.Model.system(model), ExAgent.Model.model_name(model)}])
  rescue
    _ -> MapSet.new()
  end

  @doc stability: :candidate
  @doc """
  Compare an evaluator's verdicts in `report` with human labels, to measure
  how far its grading can be trusted.

  `labels` maps a case name, or `{case_name, attempt}`, to `true` when the
  output should pass and `false` when it should fail. A case name labels
  every attempt of that case and an attempt key overrides it. Label the
  outputs that the report graded: live attempts each have their own output,
  so label attempts, or record the suite with `:fixtures` and label the
  replayed outputs.

  Returns `{:ok, calibration}` for the labeled attempts, where a pass is the
  positive class:

    * `tp`, `fp`, `tn`, `fn` and their sum `n` — the attempts the evaluator
      passed or failed.
    * `tpr` (`tp / (tp + fn)`), `tnr` (`tn / (tn + fp)`) and
      `balanced_accuracy`, their mean; each is `nil` without labels on its side.
    * `tpr_interval` and `tnr_interval` — the 95% equal-tailed interval
      `{low, high}` of the posterior `Beta(1 + hits, 1 + misses)` of each
      rate (`method: "beta_uniform_v1"`), or `nil`.
    * `abstained` (the evaluator skipped), `grading_errors` (its score is a
      grading error) and `unscored` (no score: the target run failed).
    * `disagreements` — `%{case, attempt, label, passed, reason}` for each
      attempt where the evaluator and the label differ, by case and attempt.

  Returns `{:error, {:unknown_evaluator, name}}` when the report has no
  definition or score for `evaluator`, and `{:error, {:unknown_labels, keys}}`
  when labels name cases or attempts that are not in the report. Labels that
  are not booleans keyed by a case name or `{name, attempt}` raise
  `ArgumentError`. Calibrate on labels the criteria were not tuned on, with
  a few dozen labels on each side before trusting the intervals.
  """
  @spec calibration(
          Report.t(),
          String.t(),
          %{optional(String.t() | {String.t(), pos_integer()}) => boolean()}
        ) :: {:ok, map()} | {:error, term()}
  def calibration(%Report{results: results} = report, evaluator, labels)
      when is_binary(evaluator) and is_map(labels) do
    unless Enum.all?(labels, &label?/1) do
      raise ArgumentError,
            "labels must map a case name or {case name, attempt} to true or false"
    end

    defined = for %{name: name} <- report.evaluators, do: name
    scored = for r <- results, %{name: name} <- r.scores, do: name
    names = MapSet.new(results, & &1.case)
    attempts = MapSet.new(results, &{&1.case, &1.attempt})

    unknown =
      for {key, _} <- labels,
          not MapSet.member?(if(is_binary(key), do: names, else: attempts), key),
          do: key

    cond do
      evaluator not in defined and evaluator not in scored ->
        {:error, {:unknown_evaluator, evaluator}}

      unknown != [] ->
        {:error, {:unknown_labels, Enum.sort(unknown)}}

      true ->
        {:ok, calibrate(results, evaluator, labels)}
    end
  end

  defp label?({key, value}) when is_boolean(value),
    do: is_binary(key) or match?({name, n} when is_binary(name) and is_integer(n) and n > 0, key)

  defp label?(_entry), do: false

  defp calibrate(results, evaluator, labels) do
    initial = %{tp: 0, fp: 0, tn: 0, fn: 0, abstained: 0, grading_errors: 0, unscored: 0}

    {counts, disagreements} =
      results
      |> Enum.sort_by(&{&1.case, &1.attempt})
      |> Enum.reduce({initial, []}, fn r, acc ->
        case Map.get(labels, {r.case, r.attempt}, Map.get(labels, r.case)) do
          nil -> acc
          label -> tally(acc, r, label, Enum.find(r.scores, &(&1.name == evaluator)))
        end
      end)

    %{tp: tp, fp: fp, tn: tn, fn: fneg} = counts
    tpr = if tp + fneg > 0, do: tp / (tp + fneg)
    tnr = if tn + fp > 0, do: tn / (tn + fp)

    Map.merge(counts, %{
      n: tp + fp + tn + fneg,
      tpr: tpr,
      tnr: tnr,
      balanced_accuracy: if(tpr && tnr, do: (tpr + tnr) / 2),
      tpr_interval: if(tpr, do: ExAgent.Eval.Statistics.beta_interval(tp, fneg)),
      tnr_interval: if(tnr, do: ExAgent.Eval.Statistics.beta_interval(tn, fp)),
      disagreements: Enum.reverse(disagreements),
      method: "beta_uniform_v1"
    })
  end

  defp tally({counts, list}, _result, _label, nil),
    do: {Map.update!(counts, :unscored, &(&1 + 1)), list}

  defp tally({counts, list}, _result, _label, %{error: true}),
    do: {Map.update!(counts, :grading_errors, &(&1 + 1)), list}

  defp tally({counts, list}, _result, _label, %{passed: nil}),
    do: {Map.update!(counts, :abstained, &(&1 + 1)), list}

  defp tally({counts, list}, result, label, %{passed: passed} = score) do
    key =
      case {label, passed} do
        {true, true} -> :tp
        {false, true} -> :fp
        {false, false} -> :tn
        {true, false} -> :fn
      end

    counts = Map.update!(counts, key, &(&1 + 1))

    if label == passed do
      {counts, list}
    else
      disagreement = %{
        case: result.case,
        attempt: result.attempt,
        label: label,
        passed: passed,
        reason: score.reason
      }

      {counts, [disagreement | list]}
    end
  end

  @doc false
  def valid_evaluator?(%Evaluator{name: name, fun: fun, threshold: threshold, version: version}) do
    is_binary(name) and is_function(fun, 1) and
      is_number(threshold) and threshold >= 0 and threshold <= 1 and valid_version?(version)
  end

  def valid_evaluator?(_), do: false

  defp validate_cases!([], _position), do: :ok

  defp validate_cases!([%Case{} = entry | rest], position) do
    Case.validate!(entry, position)
    validate_cases!(rest, position + 1)
  end

  defp validate_cases!(_, _position),
    do: raise(ArgumentError, "cases must be a list of ExAgent.Eval.Case structs")

  defp validate_case_options!(c, defaults) do
    defaults |> Keyword.merge(c.run_opts) |> ExAgent.run_options!()
  rescue
    e in ArgumentError ->
      raise ArgumentError,
            "invalid run options for case #{inspect(c.name)}: #{Exception.message(e)}"
  end

  defp validate_options!(opts, caller, keys), do: ExAgent.Options.validate!(opts, caller, keys)

  defp unique_evaluators!(evaluators) do
    duplicates =
      for {name, count} <- Enum.frequencies_by(evaluators, & &1.name), count > 1, do: name

    if duplicates != [] do
      raise ArgumentError,
            "evaluator names must be unique, repeated: #{inspect(Enum.sort(duplicates))}. " <>
              "Give each criterion a distinct :name"
    end
  end

  defp execute(
         sup,
         checkpoints,
         target,
         runs,
         evaluators,
         run_opts,
         concurrency,
         timeout,
         evaluator_timeout,
         trace
       ) do
    unscored? = evaluators == []

    # Runs first, each bounded by :timeout; scoring after, with its own bound,
    # so a slow reviewer never discards a finished run.
    outcomes =
      Task.Supervisor.async_stream_nolink(
        sup,
        runs,
        fn {c, attempt, handle} ->
          outcome =
            case handle do
              {:error, reason} -> failed(c, attempt, reason, 0)
              {:ok, f} -> attempt(target, c, attempt, run_opts, f, checkpoints)
            end

          compact_outcome(outcome, is_nil(trace) and (unscored? or not is_nil(outcome.error)))
        end,
        max_concurrency: concurrency,
        timeout: timeout,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Stream.zip(runs)
      |> Stream.map(fn
        {{:ok, outcome}, _} ->
          outcome

        # An attempt that did not finish cannot be recorded.
        {{:exit, :timeout}, {c, attempt, handle}} ->
          abort_recording(handle)
          failed(c, attempt, :timeout, timeout)

        {{:exit, reason}, {c, attempt, handle}} ->
          abort_recording(handle)
          failed(c, attempt, {:exit, reason}, nil)
      end)
      |> Stream.map(&with_scenario_counts(&1, checkpoints))

    if unscored? do
      outcomes |> Enum.map(&result(&1, [], trace)) |> Report.new()
    else
      score_outcomes(
        sup,
        Enum.to_list(outcomes),
        evaluators,
        concurrency,
        evaluator_timeout,
        trace
      )
    end
  end

  defp compact_outcome(%{result: result} = outcome, true) when is_map(result),
    do: outcome |> Map.put(:result, Map.take(result, @report_fields)) |> Map.delete(:trajectory)

  defp compact_outcome(outcome, _unscored?), do: outcome

  defp score_outcomes(sup, outcomes, evaluators, concurrency, evaluator_timeout, trace) do
    Task.Supervisor.async_stream_nolink(sup, outcomes, &score_all(&1, evaluators),
      max_concurrency: concurrency,
      timeout: evaluator_timeout,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Stream.zip(outcomes)
    |> Enum.map(fn
      {{:ok, scores}, outcome} ->
        result(outcome, scores, trace)

      {{:exit, reason}, outcome} ->
        abort_recording({:ok, outcome[:fixture]})
        result(outcome, timed_out(evaluators, outcome, reason), trace)
    end)
    |> Report.new()
  end

  defp abort_recording({:ok, %ExAgent.Fixture{mode: mode} = f}) when mode != :replay,
    do: ExAgent.Fixture.abort(f)

  defp abort_recording(_handle), do: :ok

  # One run of the target; never raises, exits or throws into the caller.
  defp attempt(target, c, attempt, run_opts, fixture, checkpoints) do
    opts = Keyword.merge(run_opts, c.run_opts)
    opts = if fixture, do: Keyword.put(opts, :fixture, fixture), else: opts
    started = System.monotonic_time(:millisecond)
    captured? = Capture.captured?(c)
    checkpoint = {checkpoints, {c.name, attempt}}

    {output, result, error, extra} =
      try do
        outcome =
          if captured? do
            Capture.replay(target, c, opts, &call(&1, &2, &3, checkpoint))
          else
            call(target, c.input, opts, checkpoint)
          end

        case outcome do
          {:scenario, turns, result, error, simulation}
          when captured? or is_struct(c.input, Scenario) ->
            output = if is_nil(error), do: result.output

            extra = %{trajectory: turns}
            extra = if simulation, do: Map.put(extra, :simulation, simulation), else: extra
            {output, result, error, extra}

          {:ok, %{output: output} = result} ->
            {output, result, nil, %{}}

          {:error, %ExAgent.RunError{reason: reason, partial: partial}} ->
            {nil, partial, reason || :error, %{}}

          {:error, reason} ->
            {nil, nil, reason || :error, %{}}

          _ ->
            {nil, nil, :invalid_target_result, %{}}
        end
      rescue
        error -> {nil, nil, {:raised, Exception.message(error)}, %{}}
      catch
        :exit, reason -> {nil, nil, {:exit, reason}, %{}}
        :throw, value -> {nil, nil, {:throw, value}, %{}}
      end

    %{
      case: c,
      attempt: attempt,
      fixture: fixture,
      # Only these projections survive into the report. An extracted value
      # must not keep the target's discarded history or transport buffer alive.
      output: Retention.detach_slices(output),
      # A failed run keeps its partial result for usage, not for evaluators.
      result: result,
      continuation_id: paused_continuation_id(result, error),
      error: Retention.detach_slices(error),
      duration_ms: System.monotonic_time(:millisecond) - started
    }
    |> Map.merge(extra)
  end

  defp paused_continuation_id(%{status: :paused, continuation: %{id: id}}, nil) do
    if ExAgent.Continuation.Record.text?(id), do: :binary.copy(id)
  end

  defp paused_continuation_id(_, _), do: nil

  defp failed(c, attempt, error, duration),
    do: %{
      case: c,
      attempt: attempt,
      output: nil,
      result: nil,
      continuation_id: nil,
      error: Retention.detach_slices(error),
      duration_ms: duration
    }

  defp score_all(%{error: nil} = outcome, evaluators) do
    view = Map.take(outcome, [:case, :output, :result, :error, :trajectory, :simulation])

    view =
      if outcome[:fixture],
        do: Map.put(view, :fixture, %{outcome.fixture | section: "grading"}),
        else: view

    score_evaluators(evaluators, view)
  end

  defp score_all(_failed, _evaluators), do: []

  defp score_evaluators(evaluators, %{fixture: %Fixture{} = fixture} = view) do
    {scores, _} =
      Enum.map_reduce(evaluators, false, fn evaluator, found_failure? ->
        {scored, usage} = score(evaluator, view)

        diagnostic =
          unless found_failure? do
            Fixtures.diagnostic(Fixture.status(fixture, fixture.attempt, fixture.section).failure)
          end

        if diagnostic do
          failed =
            evaluator
            |> grading_error(Fixtures.message(diagnostic))
            |> Map.put(:diagnostic, diagnostic)

          {{failed, usage || unreported(evaluator, failed)}, true}
        else
          {{scored, usage}, found_failure?}
        end
      end)

    scores
  end

  defp score_evaluators(evaluators, view), do: Enum.map(evaluators, &score(&1, view))

  defp timed_out(_evaluators, %{error: error}, _reason) when not is_nil(error), do: []

  defp timed_out(evaluators, _outcome, reason) do
    why = if reason == :timeout, do: "evaluators timed out", else: "evaluators exited"
    for e <- evaluators, error = grading_error(e, why), do: {error, unreported(e, error)}
  end

  defp result(outcome, scored, trace) do
    scores = Enum.map(scored, &elem(&1, 0))

    outcome =
      if trace do
        trace.({outcome.case, outcome.attempt, outcome, scores})
        compact_outcome(outcome, scored == [] or not is_nil(outcome.error))
      else
        outcome
      end

    result = if is_map(outcome.result), do: outcome.result, else: %{}

    fields = %{
      case: outcome.case.name,
      attempt: outcome.attempt,
      run_status: run_status(result),
      continuation_id: outcome.continuation_id,
      output: outcome.output,
      error: outcome.error,
      scores: scores,
      passed: Result.passed?(outcome.error, scores),
      duration_ms: outcome.duration_ms,
      tool_calls: count(Map.get(result, :tool_calls)),
      grading: scored |> Enum.map(&elem(&1, 1)) |> Enum.reject(&is_nil/1) |> Accounting.combine(),
      simulation: outcome[:simulation]
    }

    counts = outcome[:counts] || Accounting.counts(result, outcome.error)

    struct!(
      Result,
      fields
      |> Map.merge(counts)
      |> Map.merge(%{
        turn_count: outcome[:turn_count],
        incomplete_turn: outcome[:incomplete_turn] == true
      })
    )
  end

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_), do: nil

  defp run_status(%{status: status})
       when status in [:succeeded, :paused, :failed, :cancelled, :running],
       do: status

  defp run_status(_), do: nil

  defp call(%ExAgent{} = agent, %Scenario{} = scenario, opts, {table, key}) do
    # The suite owns this single numeric checkpoint per attempt. A killed
    # worker loses its trajectory but the suite can still report closed turns.
    :ets.insert(table, {key, 0, false, nil, nil})

    Scenario.run(agent, scenario, opts, fn
      :started ->
        turns = :ets.lookup_element(table, key, 2)
        :ets.update_element(table, key, [{2, turns + 1}, {3, true}])

      {:simulation, usage} ->
        :ets.update_element(table, key, {5, %{stop: :interrupted, usage: usage}})

      turn ->
        totals = Accounting.add_turn(turn, :ets.lookup_element(table, key, 4))
        :ets.update_element(table, key, [{3, false}, {4, totals}])
    end)
  end

  defp call(%ExAgent{} = agent, input, opts, _), do: ExAgent.run(agent, input, opts)
  defp call(fun, input, opts, _), do: fun.(input, opts)

  defp with_scenario_counts(outcome, table) do
    case :ets.take(table, {outcome.case.name, outcome.attempt}) do
      [{_, turns, interrupted?, totals, simulation}] ->
        outcome = if simulation, do: Map.put_new(outcome, :simulation, simulation), else: outcome

        if turns > 0 do
          counts =
            if interrupted? and totals != nil, do: Accounting.interrupted(totals), else: totals

          Map.merge(outcome, %{turn_count: turns, counts: counts, incomplete_turn: interrupted?})
        else
          outcome
        end

      _ ->
        outcome
    end
  end

  # `{score, grading}`: the grading an evaluator reported, unknown for one
  # that uses a model and reported none, `nil` otherwise.
  @doc false
  def score_observation(%Evaluator{} = evaluator, outcome), do: score(evaluator, outcome)

  defp score(%Evaluator{} = e, outcome) do
    {normalized, grading} =
      try do
        split_usage(e.fun.(outcome), outcome)
      rescue
        error -> {{:failed, "evaluator raised: " <> Exception.message(error)}, nil}
      catch
        kind, reason -> {{:failed, "evaluator #{kind}: " <> inspect(reason, limit: 5)}, nil}
      end

    score =
      case normalized do
        {:skip, reason} ->
          %{name: e.name, score: nil, passed: nil, reason: reason}

        {:fixture_error, reason} ->
          Map.put(grading_error(e, reason), :fixture_error, true)

        {:failed, reason} ->
          grading_error(e, reason)

        {value, reason} ->
          %{name: e.name, score: value, passed: value >= e.threshold, reason: reason}
      end

    # Drop the full reviewer reply before waiting for earlier graders.
    {%{score | reason: Retention.detach_binary(score.reason)}, grading || unreported(e, score)}
  end

  defp split_usage({value, reason, usage}, outcome) do
    case Accounting.grading(usage) do
      {:ok, grading} ->
        grading =
          if grading && Map.has_key?(outcome, :online),
            do: Map.put(grading, :quality, Accounting.quality(usage)),
            else: grading

        {normalize({value, reason}), grading}

      :error ->
        {{:failed, "invalid evaluator usage: " <> inspect(usage, limit: 5)}, nil}
    end
  end

  defp split_usage(value, _outcome), do: {normalize(value), nil}

  defp unreported(%Evaluator{model: nil}, _score), do: nil
  defp unreported(_evaluator, %{score: nil}), do: nil
  defp unreported(_evaluator, _score), do: Accounting.unknown()

  defp grading_error(e, reason),
    do: %{name: e.name, score: 0.0, passed: false, reason: reason, error: true}

  defp normalize(
         {:error, {:model_request_failed, %ExAgent.RequestError{provider: :fixture}} = reason}
       ),
       do: {:fixture_error, "reviewer failed: " <> inspect(reason, limit: 5)}

  defp normalize({:error, reason}) when is_binary(reason), do: {:failed, reason}

  defp normalize({value, reason})
       when not is_tuple(value) and (is_binary(reason) or is_nil(reason)) do
    case normalize(value) do
      {:failed, _} = failed -> failed
      {value, _} -> {value, reason}
    end
  end

  defp normalize(true), do: {1.0, nil}
  defp normalize(false), do: {0.0, nil}
  defp normalize(:skip), do: {:skip, nil}
  defp normalize(n) when is_number(n) and n >= 0 and n <= 1, do: {n * 1.0, nil}
  defp normalize(other), do: {:failed, "invalid evaluator result: " <> inspect(other, limit: 5)}

  defp positive!(opts, key, default) do
    case Keyword.get(opts, key, default) do
      n when is_integer(n) and n > 0 -> n
      _ -> raise ArgumentError, "#{key} must be a positive integer"
    end
  end

  defp timeout!(opts, key) do
    case Keyword.get(opts, key, 120_000) do
      ms when ms in 1..@max_timeout_ms -> ms
      _ -> raise ArgumentError, "#{inspect(key)} must be in 1..#{@max_timeout_ms} ms"
    end
  end

  # ----- built-in evaluators -------------------------------------------------

  defp valid_version?(version),
    do: is_nil(version) or ExAgent.Continuation.Record.text?(version)

  defp evaluator_version!(opts, caller) do
    version = opts[:version]

    ExAgent.Options.check!(
      valid_version?(version),
      caller,
      :version,
      "nil or a bounded identifier"
    )

    version
  end

  # Advance a built-in's revision when its scoring behavior changes.
  defp builtin_evaluator(name, fun, kind, dimensions, opts \\ []) do
    version =
      Provenance.evaluator_version(
        kind,
        dimensions,
        opts[:version],
        Keyword.get(opts, :opaque?, false)
      )

    evaluator(name, fun, Keyword.put(Keyword.take(opts, [:threshold, :model]), :version, version))
  end

  defp validate_text_options!(opts, caller, keys) do
    validate_options!(opts, caller, keys)

    Enum.each([:trim, :case_sensitive], fn key ->
      unless is_boolean(Keyword.get(opts, key, true)),
        do: raise(ArgumentError, "#{caller} #{inspect(key)} must be a boolean")
    end)
  end

  @doc """
  The output equals the case's `:expected`. For strings, `trim: true` (default)
  ignores surrounding whitespace and `case_sensitive: false` uses Unicode
  case folding, so `"Straße"` and `"STRASSE"` compare equal.
  Option `:name` (default `"equals"`) names it in reports.
  Both text flags require booleans. Unknown or duplicate options raise
  `ArgumentError` at construction.

  A case with `expected: nil` skips this check. To require a nil output, use
  `Eval.evaluator("nil output", &is_nil(&1.output))`.
  """
  @spec equals(keyword()) :: Evaluator.t()
  def equals(opts \\ []) do
    validate_text_options!(opts, "Eval.equals", [:name, :trim, :case_sensitive])

    score = fn
      %{online: _, output: nil} ->
        :skip

      %{case: c, output: output} ->
        if expected?(c), do: equal_output?(output, c.expected, opts), else: :skip
    end

    builtin_evaluator(Keyword.get(opts, :name, "equals"), score, {:equals, 1}, [
      Keyword.get(opts, :trim, true),
      Keyword.get(opts, :case_sensitive, true)
    ])
  end

  defp equal_output?(output, expected, opts) when is_binary(output) and is_binary(expected) do
    casing = case_mapping(opts, [output, expected])
    casing.(trim_text(output, opts)) == casing.(trim_text(expected, opts))
  end

  defp equal_output?(output, expected, _opts), do: output == expected

  @doc """
  Look for the case's expected terms in the text output. Terms can be strings
  or numbers, individually or in a list. The score is the fraction of nonempty
  terms found. When all terms are empty after trimming, the evaluator skips.
  Set `trim: false` to match literal whitespace.
  With the default case-insensitive matching, terms are substrings of the
  Unicode case-folded output. For example, `"SS"` matches `"ß"`.
  Other options: `:case_sensitive` (default `false`), `:name`, `:threshold`.
  Both text flags require booleans. Unknown or duplicate options raise
  `ArgumentError` at construction.
  """
  @spec contains(keyword()) :: Evaluator.t()
  def contains(opts \\ []) do
    validate_text_options!(opts, "Eval.contains", [:name, :trim, :case_sensitive, :threshold])
    opts = Keyword.put_new(opts, :case_sensitive, false)

    score = fn
      %{online: _, output: nil} ->
        :skip

      %{case: c, output: output} ->
        expected = List.wrap(c.expected)

        cond do
          not expected?(c) ->
            :skip

          not Enum.all?(expected, &(is_binary(&1) or is_number(&1))) ->
            {:error, "expected must be text, a number or a list of them"}

          true ->
            contains_score(output, expected, opts)
        end
    end

    builtin_evaluator(
      Keyword.get(opts, :name, "contains"),
      score,
      {:contains, 1},
      [Keyword.get(opts, :trim, true), opts[:case_sensitive]],
      opts
    )
  end

  defp contains_score(output, expected, opts) do
    wanted =
      for value <- expected,
          original = to_string(value),
          term = trim_text(original, opts),
          term != "",
          do: {original, term}

    case wanted do
      [] ->
        :skip

      _terms when not is_binary(output) ->
        {false, "output is not text"}

      terms ->
        casing = case_mapping(opts, [output | expected])
        text = casing.(trim_text(output, opts))

        missing =
          for {original, term} <- terms, not String.contains?(text, casing.(term)), do: original

        total = length(terms)
        score = (total - length(missing)) / total
        if missing == [], do: score, else: {score, "missing: " <> Enum.join(missing, ", ")}
    end
  end

  @doc """
  Check whether the text output matches `regex`. The only option is `:name`
  (default `"matches"`). Unknown or duplicate options raise `ArgumentError`
  at construction.
  """
  @spec matches(Regex.t(), keyword()) :: Evaluator.t()
  def matches(%Regex{} = regex, opts \\ []) do
    validate_options!(opts, "Eval.matches", [:name])

    score = fn
      %{online: _, output: nil} -> :skip
      %{output: output} -> is_binary(output) and Regex.match?(regex, output)
    end

    builtin_evaluator(Keyword.get(opts, :name, "matches"), score, {:matches, 1}, [
      Regex.source(regex),
      Regex.opts(regex)
    ])
  end

  @doc candidate_options: [:step]
  @doc """
  Counts calls to `name` emitted by the model, including calls with malformed
  arguments or failed execution. If an `:args` filter is supplied, only calls
  whose arguments decode to a map and pass the filter count. Absent arguments
  give the filter `%{}`. Supply a one-argument function for `:args`.
  Supply `:version` to identify that filter for baseline comparisons.
  With `:status`, count only calls whose first matching reply in the same
  response batch is a tool return with that status. A retry prompt consumes
  the call without recording a status. A user part closes the current batch.
  Replies before it still count. See `t:ExAgent.Message.Part.ToolReturn.status/0`.
  An argument filter checks the original request, before tool hooks.
  A non-negative integer for `:times` requires that exact count. With `nil`
  or no `:times`, at least one call must match. Use `:name` to label the score.
  Unknown or duplicate options raise `ArgumentError` at construction.
  By default this evaluator counts the target's `:new_messages`. A Composition
  or Flow requires an explicit step. Pass the candidate `step: "id"` to count calls in the
  retained `:messages` of that direct step or branch, including history from
  before a resume. A declared step that never started has an empty history.
  A function target using this option must supply a `:steps` list with exactly
  one matching `:id` and an ExAgent message list for that entry. Missing or
  ambiguous evidence records a grading error, including for `times: 0`.
  When a model response has omitted parts, visible matches give a lower bound.
  They can establish presence or disprove an exact count they already exceed.
  An undecidable count records a grading error at every threshold.
  A scenario supplies the new messages of every scripted turn, in order.
  """
  @spec tool_called(String.t(), keyword()) :: Evaluator.t()
  def tool_called(name, opts \\ []) when is_binary(name) do
    validate_options!(opts, "Eval.tool_called", [:name, :times, :args, :status, :step, :version])
    version = evaluator_version!(opts, "Eval.tool_called")
    times = Keyword.get(opts, :times)
    step = step_option!(opts, "Eval.tool_called")

    unless is_nil(times) or (is_integer(times) and times >= 0),
      do: raise(ArgumentError, "Eval.tool_called :times must be nil or a non-negative integer")

    args_filter =
      case Keyword.fetch(opts, :args) do
        :error -> nil
        {:ok, filter} when is_function(filter, 1) -> filter
        {:ok, _} -> raise ArgumentError, "Eval.tool_called :args must be a function of arity 1"
      end

    status = Keyword.get(opts, :status)

    if Keyword.has_key?(opts, :status) and
         status not in [
           :succeeded,
           :tool_error,
           :validation_error,
           :denied,
           :failed,
           :unknown,
           :not_executed
         ],
       do: raise(ArgumentError, "Eval.tool_called :status must be a ToolReturn status")

    score = fn
      %{online: %{tools: tools, tools_complete: complete?}} ->
        observed_calls(tools, complete?, name, times, args_filter, status, step)

      outcome ->
        messages = tool_history!(outcome, step)
        {count, reason} = count_calls(messages, name, args_filter, status)

        if Enum.any?(messages, &response_parts_omitted?/1) do
          reason = "Observed #{count} matching calls. Model response parts were omitted."
          partial_call_count(count, times, reason)
        else
          {call_count_matches?(count, times), reason}
        end
    end

    builtin_evaluator(
      Keyword.get(opts, :name, "tool_called:" <> name),
      score,
      {:tool_called, 1},
      [name, times, args_filter, status, step],
      version: version
    )
  end

  defp observed_calls(_tools, _complete?, _name, _times, filter, _status, step)
       when not is_nil(filter) or not is_nil(step),
       do: {:error, "online tool observations do not include arguments or workflow steps"}

  defp observed_calls(tools, complete?, name, times, nil, status, nil) do
    count =
      Enum.count(tools, fn tool ->
        tool["tool"] == name and (is_nil(status) or tool["status"] == Atom.to_string(status))
      end)

    if complete?,
      do: call_count_matches?(count, times),
      else: partial_call_count(count, times, "Tool observations are incomplete.")
  end

  defp call_count_matches?(count, nil), do: count > 0
  defp call_count_matches?(count, times), do: count == times

  defp partial_call_count(count, nil, reason) when count > 0, do: {true, reason}

  defp partial_call_count(count, times, reason) when is_integer(times) and count > times,
    do: {false, reason}

  defp partial_call_count(_, _, reason), do: {:error, reason}

  @output_checks_options [:only, require_present: true, name: "output_checks", threshold: 1.0]
  @doc stability: :candidate, validated_options: {@output_checks_options, []}
  @doc """
  Score the fraction of selected output checks that passed. Use `:only` to
  select a nonempty list of names. With `:require_present` (the default),
  absent selected names count as unpassed checks and no evidence scores zero.
  Set it to `false` to score only present checks and earn one when none are
  present. Reasons name absent required checks, failures and errors.
  `:name` labels the evaluator and `:threshold` defaults to `1.0`.
  """
  @spec output_checks(keyword()) :: Evaluator.t()
  def output_checks(opts \\ []) do
    label = "Eval.output_checks"
    opts = measurement_options!(opts, label, @output_checks_options)
    only = opts[:only]
    require_present = opts[:require_present]

    if Keyword.has_key?(opts, :only) do
      Options.check!(
        match?([_ | _], only) and not List.improper?(only) and Enum.all?(only, &is_atom/1),
        label,
        :only,
        "a nonempty list of atom names"
      )
    end

    Options.check!(is_boolean(require_present), label, :require_present, "a boolean")
    only = if only, do: Enum.sort(Enum.uniq(only))

    builtin_evaluator(
      opts[:name],
      &output_check_score(&1, only, require_present),
      {:output_checks, 1},
      [only, require_present],
      opts
    )
  end

  defp output_check_score(outcome, only, require_present) do
    checks =
      case outcome do
        %{result: %{output_checks: checks}} when is_map(checks) -> checks
        _ -> %{}
      end

    checks = if only, do: Map.take(checks, only), else: checks

    missing =
      if only && require_present, do: Enum.reject(only, &Map.has_key?(checks, &1)), else: []

    total = map_size(checks) + length(missing)

    if total == 0 do
      reason =
        if only, do: "no selected output checks are present", else: "no output checks are present"

      {if(require_present, do: 0.0, else: 1.0), reason}
    else
      names =
        checks
        |> Enum.sort()
        |> Enum.group_by(fn {_, verdict} -> verdict.status end, &elem(&1, 0))
        |> Map.put(:missing, missing)

      score = length(Map.get(names, :passed, [])) / total

      reason =
        for {status, label} <- [
              failed: "failed checks",
              error: "checks with errors",
              missing: "missing checks"
            ],
            checks = Map.get(names, status, []),
            checks != [],
            do: "#{label} #{Enum.map_join(checks, ", ", &inspect/1)}"

      {score, if(reason != [], do: Enum.join(reason, ". "))}
    end
  end

  @tool_sequence_options [match: :exact, name: "tool_sequence", threshold: 1.0]
  @doc stability: :candidate, validated_options: {@tool_sequence_options, []}
  @doc """
  Compare function tool calls in chronological order from an agent run or
  scenario. Output tool submissions and their retries are excluded.
  `:exact` (the default) checks the complete sequence, `:in_order` checks
  for a subsequence, and `:any_order` compares frequencies.
  `:name` labels the evaluator and `:threshold` defaults to `1.0`.
  """
  @spec tool_sequence([String.t()], keyword()) :: Evaluator.t()
  def tool_sequence(names, opts \\ []) do
    label = "Eval.tool_sequence"
    opts = measurement_options!(opts, label, @tool_sequence_options)
    mode = opts[:match]

    Options.check!(
      is_list(names) and not List.improper?(names) and Enum.all?(names, &tool_sequence_name?/1),
      label,
      :names,
      "a list of nonempty UTF-8 tool names"
    )

    Options.check!(
      mode in [:exact, :in_order, :any_order],
      label,
      :match,
      ":exact, :in_order or :any_order"
    )

    builtin_evaluator(
      opts[:name],
      &tool_sequence_score(&1, names, mode),
      {:tool_sequence, 1},
      [names, mode],
      opts
    )
  end

  defp tool_sequence_name?(name), do: is_binary(name) and name != "" and String.valid?(name)

  defp tool_sequence_score(outcome, names, mode) do
    histories = sequence_histories!(outcome)

    actual =
      Enum.flat_map(histories, fn {messages, output_name} ->
        function_tool_names(messages, output_name)
      end)

    omitted? =
      Enum.any?(histories, fn {messages, _} -> Enum.any?(messages, &response_parts_omitted?/1) end)

    case {sequence_matches?(mode, names, actual), omitted?} do
      {true, false} ->
        true

      {true, true} when mode == :in_order ->
        true

      {_, true} ->
        {:error, "model response parts were omitted"}

      {false, false} ->
        {false, "expected #{inspect(names)}, observed #{inspect(actual)} (#{mode})"}
    end
  end

  defp sequence_histories!(%{trajectory: turns}),
    do: Enum.map(turns, &{&1.messages, terminal_output_tool(&1)})

  defp sequence_histories!(%{result: %{steps: _}}),
    do: raise(ArgumentError, "tool_sequence requires a single agent run or scenario")

  defp sequence_histories!(outcome),
    do: [{tool_history!(outcome, nil, "tool_sequence"), terminal_output_tool(outcome.result)}]

  defp terminal_output_tool(%{output_mode: :tool, output_name: name}), do: name
  defp terminal_output_tool(_), do: nil

  defp function_tool_names(messages, output_name) do
    {_, names, _} =
      Enum.reduce(Enum.reverse(messages), {[], [], output_name}, fn
        %Message.Request{parts: replies}, {_, names, output} ->
          {replies, names, output}

        %Response{parts: parts}, {replies, names, output} ->
          names =
            if excluded_sequence_batch?(replies, output) do
              names
            else
              calls =
                for %Part.ToolCall{tool_name: name, kind: kind} <- parts,
                    kind != :output,
                    do: name

              calls ++ names
            end

          {[], names, nil}
      end)

    names
  end

  # An accepted output tool owns the terminal batch. Tool-linked Retry parts
  # come from output validation or envelope correction before function dispatch.
  defp excluded_sequence_batch?(replies, output_name) do
    Enum.any?(replies, fn
      %Part.Retry{tool_name: name} when is_binary(name) ->
        true

      %Part.ToolReturn{tool_name: ^output_name, status: :succeeded} when is_binary(output_name) ->
        true

      _ ->
        false
    end)
  end

  defp sequence_matches?(:exact, names, actual), do: names == actual

  defp sequence_matches?(:any_order, names, actual),
    do: Enum.frequencies(names) == Enum.frequencies(actual)

  defp sequence_matches?(:in_order, names, actual), do: subsequence?(names, actual)

  defp subsequence?([], _), do: true
  defp subsequence?([name | names], [name | actual]), do: subsequence?(names, actual)
  defp subsequence?(names, [_ | actual]), do: subsequence?(names, actual)
  defp subsequence?(_, []), do: false

  @budget_dimensions [:requests, :tool_calls, :cost_cents]
  @budget_options @budget_dimensions ++ [name: "budget", threshold: 1.0]
  @doc stability: :candidate, validated_options: {@budget_options, []}
  @doc """
  Check upper limits on the run's exact request and tool call counts or its
  full estimated cost in cents. Supply at least one of `:requests`,
  `:tool_calls` and `:cost_cents`. An unknown cost fails a cost limit.
  `:name` labels the evaluator and `:threshold` defaults to `1.0`.
  """
  @spec budget(keyword()) :: Evaluator.t()
  def budget(opts) do
    label = "Eval.budget"
    opts = measurement_options!(opts, label, @budget_options)
    limits = for key <- @budget_dimensions, Keyword.has_key?(opts, key), do: {key, opts[key]}

    Options.check!(
      limits != [],
      label,
      :limits,
      "at least one of :requests, :tool_calls or :cost_cents"
    )

    for {key, limit} <- limits do
      if key == :cost_cents do
        Options.check!(is_number(limit) and limit >= 0, label, key, "a non-negative number")
      else
        Options.check!(is_integer(limit) and limit >= 0, label, key, "a non-negative integer")
      end
    end

    builtin_evaluator(opts[:name], &budget_score(&1, limits), {:budget, 1}, limits, opts)
  end

  defp budget_score(outcome, limits) do
    result = outcome[:result] || %{}
    values = for {key, limit} <- limits, do: {key, budget_value(result, key), limit}

    unknown =
      for {key, value, _} <- values, not is_number(value) or value < 0, do: "#{key} is unknown"

    exceeded =
      for {key, value, limit} <- values,
          is_number(value) and value > limit,
          do: "#{key} #{value} exceeds the limit of #{limit}"

    cond do
      unknown != [] -> {:error, Enum.join(unknown ++ exceeded, ". ")}
      exceeded != [] -> {false, Enum.join(exceeded, ". ")}
      true -> true
    end
  end

  defp budget_value(result, :requests), do: Map.get(result, :request_count)
  defp budget_value(%{cost_status: :unknown}, :cost_cents), do: nil
  defp budget_value(result, key), do: Map.get(result, key)

  defp measurement_options!(opts, label, allowed) do
    opts = Options.validate!(opts, label, allowed)
    name = opts[:name]
    threshold = opts[:threshold]

    Options.check!(
      is_binary(name) and String.valid?(name) and String.trim(name) != "",
      label,
      :name,
      "a nonblank UTF-8 name"
    )

    Options.check!(
      is_number(threshold) and threshold >= 0 and threshold <= 1,
      label,
      :threshold,
      "a number from 0 through 1"
    )

    opts
  end

  @doc candidate_options: [:step]
  @doc """
  Score the application's observed tool arguments against
  `case.metadata["expected_tool_calls"]`.

  Each expectation is a map with `"tool"` (name) and `"args"` (JSON object).
  Omit the metadata key to skip the evaluator. An empty list expects no calls.
  Calls are paired by tool name, in order within each name. Output schema
  submissions are excluded. Scenarios include calls from every target turn.

  Each field in either side of a pair has equal weight: exact values earn
  1, values equal after Unicode case folding, normalization and trimming
  string values (or equivalent JSON numbers) earn 0.5. Missing, extra,
  different and invalid arguments earn 0. An argument-free call gets one
  point when matched, and zero when missing or extra. The reason lists the
  result for each field without including its value.

  Options are `:name` (default `"tool_arguments"`), `:threshold` (default
  `1.0`) and the candidate `:step` option for a workflow. The step uses the same evidence as
  `tool_called/2`. Omitted response parts and argument-free Online
  observations provide insufficient evidence and produce a grading error.
  """
  @spec tool_arguments(keyword()) :: Evaluator.t()
  def tool_arguments(opts \\ []) do
    validate_options!(opts, "Eval.tool_arguments", [:name, :threshold, :step])
    step = step_option!(opts, "Eval.tool_arguments")
    name = Keyword.get(opts, :name, "tool_arguments")
    ExAgent.Options.check!(is_binary(name), "Eval.tool_arguments", :name, "a string")

    score = fn %{case: c} = outcome ->
      case ToolArguments.expected(c.metadata) do
        {:ok, _expected} when is_map_key(outcome, :online) ->
          {:error, "online tool observations do not include arguments"}

        {:ok, expected} ->
          ToolArguments.grade(expected, tool_history!(outcome, step, "tool_arguments"))

        other ->
          other
      end
    end

    builtin_evaluator(name, score, {:tool_arguments, 1}, [step], opts)
  end

  defp tool_history!(outcome, step), do: tool_history!(outcome, step, "tool_called")

  defp tool_history!(%{trajectory: turns}, nil, _evaluator),
    do: Enum.flat_map(turns, & &1.messages)

  defp tool_history!(%{result: %{steps: _}}, nil, evaluator),
    do: raise(ArgumentError, "#{evaluator} requires :step for a workflow")

  defp tool_history!(%{result: %{new_messages: messages}}, nil, _evaluator)
       when is_list(messages),
       do: validate_history!(messages, ":new_messages")

  defp tool_history!(_, nil, evaluator),
    do: raise(ArgumentError, "#{evaluator} requires :new_messages to be a list")

  defp tool_history!(outcome, id, evaluator), do: step_history!(outcome, id, evaluator)

  defp step_option!(opts, caller) do
    step = Keyword.get(opts, :step)

    if Keyword.has_key?(opts, :step) and not ExAgent.Continuation.Record.text?(step),
      do: raise(ArgumentError, "#{caller} :step must be a UTF-8 step ID of 1 to 512 bytes")

    step
  end

  defp step_history!(outcome, id, evaluator) do
    with %{result: %{steps: steps}} when is_list(steps) <- outcome,
         false <- List.improper?(steps),
         [step] <- Enum.filter(steps, &match?(%{id: ^id}, &1)) do
      validate_history!(Map.get(step, :messages), ":messages for step #{inspect(id)}")
    else
      _ ->
        raise ArgumentError,
              "#{evaluator} requires exactly one entry for step #{inspect(id)} in :steps"
    end
  end

  defp response_parts_omitted?(%Response{payload_omitted: marker}),
    do: ExAgent.Retention.content_omitted?(marker)

  defp response_parts_omitted?(_), do: false

  defp count_calls(messages, name, filter, nil) do
    count =
      for %Response{parts: parts} <- messages,
          %Part.ToolCall{tool_name: ^name} = call <- parts,
          matches_args?(call, filter),
          reduce: 0,
          do: (n -> n + 1)

    {count, "called #{count} times"}
  end

  defp count_calls(messages, name, filter, status) do
    {count, _pending} =
      Enum.reduce(messages, {0, %{}}, fn
        %Response{} = response, {count, _previous} ->
          {count, pending_calls!(response, name)}

        %Message.Request{parts: parts}, acc ->
          Enum.reduce(parts, acc, fn
            %kind{tool_name: ^name, tool_call_id: id} = reply, {count, pending}
            when kind in [Part.ToolReturn, Part.Retry] and is_map_key(pending, id) ->
              {call, remaining} = Map.pop!(pending, id)

              if match?(%Part.ToolReturn{status: ^status}, reply) and matches_args?(call, filter),
                do: {count + 1, remaining},
                else: {count, remaining}

            %kind{}, {count, _pending} when kind in [Part.User, Part.JobNotice] ->
              {count, %{}}

            _, acc ->
              acc
          end)
      end)

    {count, "#{status} returns: #{count}"}
  end

  defp pending_calls!(response, name) do
    pending =
      for %Part.ToolCall{tool_name: ^name} = call <- response.parts,
          into: %{},
          do: {call.tool_call_id, call}

    if map_size(pending) == 0 do
      pending
    else
      case Response.validate_tool_call_ids(response) do
        :ok -> pending
        {:error, reason} -> raise ArgumentError, "tool_called cannot match returns: #{reason}"
      end
    end
  end

  defp matches_args?(_call, nil), do: true

  defp matches_args?(call, filter) do
    case evaluator_args(call) do
      {:ok, args} -> filter.(args)
      {:error, _} -> false
    end
  end

  defp evaluator_args(%Part.ToolCall{args: nil}), do: {:ok, %{}}
  defp evaluator_args(call), do: Part.ToolCall.args_as_map(call)

  defp validate_history!(messages, field) do
    unless Message.valid_history?(messages) do
      raise ArgumentError,
            "#{field} must contain ExAgent.Message structs with parts for their role. " <>
              "Decode persisted history with ExAgent.Message.from_json/1."
    end

    messages
  end

  @doc stability: :candidate
  @doc """
  A reviewer model grades the answer against `:criteria` and replies PASS or
  FAIL with a reason.

  Criteria must be valid UTF-8 and contain a non-whitespace character.

  The reviewer sees the task, a transcript of the run (tool calls and results
  included, so facts the agent looked up count as supported) and the answer,
  each bounded by `:max_transcript_bytes`; images and files in the task appear
  as placeholders. The case's `:expected`, when present, is shown as the key content a
  correct answer must convey, not as the only acceptable wording.
  A function target may omit `:messages` for output-only evaluation. The
  reviewer is told that the target supplied no transcript. If provided,
  `:messages` must be a list of ExAgent messages. In imported histories,
  a notice identifies model response parts omitted by the runtime.
  For scenarios the first prompt describes the task and the transcript covers
  every scripted turn, including subsequent corrections.

  Workflow results require `:step`. Pass `step: "id"` to review the overall answer using only that direct step's
  retained transcript. The task and expected answer still come from the case.
  A declared step with an empty history is identified in the prompt. A missing
  or duplicate ID or an invalid selected history records a grading error before
  the reviewer runs. The step history has the same shape as for `tool_called/2`.

  The reviewer reasons before a final `VERDICT: PASS` or `VERDICT: FAIL` line.
  That last non-empty line may use Markdown emphasis, any letter case and a
  closing period (`**Verdict: pass.**`); other text on it is not a verdict.
  Set `reasoning: false` for the label-first format. In this mode a PASS
  must fit on one line and cannot list FAIL as a second verdict.
  Starting with ExAgent 3.2.1 the judge uses scoring revision 2. Compare
  results against a baseline generated with the same revision.

  Options: `:model` and `:criteria` (required), `:model_settings`,
  `:max_transcript_bytes` (default `16_000`, at least `1_024`), `:step`, `:name`
  and `:version` for opaque or changing reviewer configuration.
  An unusable reply scores `0` with the error as reason. The reviewer's runs,
  including a format reminder or a failed review, count in the attempt's
  `grading`, not in the target's usage. Their agent is named
  `"exagent.eval.judge"`, so telemetry and traces tell grading apart from the
  target. A reviewer on the target's model gives a `{:judge_same_model, name}`
  warning: a model tends to favour its own answers.
  Unknown or duplicate options raise `ArgumentError` before the reviewer is built.
  """
  @spec judge(keyword()) :: Evaluator.t()
  def judge(opts) do
    label = "Eval.judge"

    keys = [
      :model,
      :criteria,
      :model_settings,
      :max_transcript_bytes,
      :step,
      :name,
      :reasoning,
      :version
    ]

    ExAgent.Options.validate!(opts, label, keys, [:model, :criteria])
    version = evaluator_version!(opts, label)

    reasoning = Keyword.get(opts, :reasoning, true)
    ExAgent.Options.check!(is_boolean(reasoning), label, :reasoning, "a boolean")

    format =
      if reasoning,
        do:
          "Explain your reasoning, then end with exactly one line: VERDICT: PASS or VERDICT: FAIL.",
        else: "Reply with one line: PASS, or FAIL followed by the reason."

    {model, settings, criteria} = ExAgent.Judge.reviewer_options!(opts, :criteria, label)
    max_bytes = Keyword.get(opts, :max_transcript_bytes, 16_000)
    step = step_option!(opts, label)
    transcript_label = if step, do: "Transcript of one workflow step only", else: "Run transcript"
    bytes? = is_integer(max_bytes) and max_bytes >= 1_024
    ExAgent.Options.check!(bytes?, label, :max_transcript_bytes, "an integer of at least 1024")

    reviewer =
      ExAgent.new(
        model: model,
        model_settings: settings,
        name: "exagent.eval.judge",
        instructions: """
        You grade an AI agent's final answer to a task against the criteria.
        Facts the agent obtained from tool results in the transcript are
        supported, not invented. When key content is given, the answer must
        convey it; extra correct detail is fine unless the criteria forbid it.
        #{format}
        """
      )

    name = Keyword.get(opts, :name, "judge")

    score = fn
      %{online: _, output: nil} ->
        :skip

      %{case: c, output: output} = outcome ->
        transcript = judge_transcript!(outcome, step, max_bytes)

        # Every part is bounded, so one large field cannot crowd out the rest.
        quarter = div(max_bytes, 4)

        key =
          if expected?(c),
            do:
              "\n\nKey content:\n<key_content>\n#{bounded(text(c.expected), quarter)}\n</key_content>",
            else: ""

        task =
          case c.input do
            %Scenario{turns: [{prompt, _} | _]} -> prompt
            %Scenario{} -> hd(outcome.trajectory).prompt
            input -> ExAgent.Message.Transcript.user_text(input)
          end
          |> bounded(quarter)

        prompt =
          "Criteria:\n#{criteria}\n\nTask:\n<task>\n#{task}\n</task>" <>
            "\n\n#{transcript_label} (may be shortened):\n<transcript>\n" <>
            transcript <>
            "\n</transcript>" <>
            key <> "\n\nFinal answer:\n<answer>\n#{bounded(text(output), 2 * quarter)}\n</answer>"

        {verdict, runs} =
          review_answer(reviewer, prompt, reasoning, outcome)

        case verdict do
          {:ok, "PASS", reason} ->
            {true, reason, runs}

          {:ok, "FAIL", reason} ->
            {false, reason, runs}

          {:error, {:model_request_failed, %ExAgent.RequestError{provider: :fixture}} = reason} ->
            {:error, reason, runs}

          {:error, reason} ->
            {:error, "reviewer failed: " <> inspect(reason, limit: 5), runs}
        end
    end

    {model_config, opaque?} = Provenance.model_configuration(reviewer.model)

    builtin_evaluator(
      name,
      score,
      {:judge, 2},
      [criteria, reviewer.model_settings, max_bytes, step, reasoning, model_config],
      model: reviewer.model,
      version: version,
      opaque?: opaque?
    )
  end

  defp review_answer(reviewer, prompt, reasoning, %{online: %{budget: budget}}) do
    settings = reviewer.model_settings
    max_tokens = min(settings.max_tokens || budget.max_tokens, budget.max_tokens)
    reviewer = %{reviewer | usage_limits: %ExAgent.UsageLimits{request_limit: 1}}

    ExAgent.Judge.review(nil, reviewer, prompt, ["PASS", "FAIL"],
      reasoning: reasoning,
      retry_format: false,
      model_settings: %{max_tokens: max_tokens},
      deadline: budget.deadline,
      observability: false
    )
  end

  defp review_answer(reviewer, prompt, reasoning, outcome),
    do:
      ExAgent.Judge.review(nil, reviewer, prompt, ["PASS", "FAIL"],
        reasoning: reasoning,
        fixture: Map.get(outcome, :fixture)
      )

  defp judge_transcript!(%{online: %{transcript: transcript}}, nil, max_bytes),
    do: bounded(transcript || "[No authorized transcript.]", max_bytes)

  defp judge_transcript!(%{online: _}, _step, _max_bytes),
    do: raise(ArgumentError, "online evaluations do not include workflow steps")

  defp judge_transcript!(%{trajectory: turns}, nil, max_bytes),
    do: turns |> Enum.flat_map(& &1.messages) |> Message.Transcript.render(max_bytes)

  defp judge_transcript!(%{result: %{steps: _}}, nil, _),
    do: raise(ArgumentError, "judge requires :step for a workflow")

  defp judge_transcript!(%{result: %{messages: messages}}, nil, max_bytes) do
    unless is_list(messages),
      do: raise(ArgumentError, "judge requires :messages to be a list when supplied")

    messages |> validate_history!(":messages") |> Message.Transcript.render(max_bytes)
  end

  defp judge_transcript!(_outcome, nil, _max_bytes),
    do: "[The target did not provide a transcript.]"

  defp judge_transcript!(outcome, step, max_bytes) do
    case step_history!(outcome, step, "judge") do
      [] -> "[The selected step has no retained messages.]"
      messages -> Message.Transcript.render(messages, max_bytes)
    end
  end

  defp expected?(%Case{expected: expected}), do: not is_nil(expected)

  defp bounded(text, max) when byte_size(text) <= max, do: text

  defp bounded(text, max),
    do: OutputLimit.shorten(text, OutputLimit.new(max_bytes: max), nil, "")

  defp text(value) when is_binary(value), do: value
  defp text(value), do: ExAgent.Message.Transcript.text(value)

  defp trim_text(value, opts),
    do: if(Keyword.get(opts, :trim, true), do: String.trim(value), else: value)

  defp case_mapping(opts, values) do
    cond do
      Keyword.get(opts, :case_sensitive, true) -> &Function.identity/1
      Enum.any?(values, &(is_binary(&1) and not String.valid?(&1))) -> &String.downcase/1
      true -> &:string.casefold/1
    end
  end
end
