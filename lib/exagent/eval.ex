defmodule ExAgent.Eval do
  @moduledoc """
  Measure an agent on a set of cases: run each case, score the result with
  evaluators and summarize pass rate, latency, usage and cost.

      cases = [
        ExAgent.Eval.Case.new("refund", "Refund order 7", expected: "refunded"),
        ExAgent.Eval.Case.new("lookup", "Where is order 9?", expected: "shipped")
      ]

      report =
        ExAgent.Eval.run(agent, cases,
          evaluators: [
            ExAgent.Eval.contains(),
            ExAgent.Eval.tool_called("lookup_order"),
            ExAgent.Eval.judge(model: reviewer, criteria: "Polite and accurate.")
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

  ## Evaluators

  An evaluator has a name and a function of the case's outcome (`t:outcome/0`)
  that returns `true`, `false`, a score between `0` and `1`, `{score, reason}` or
  `:skip`. Return `{:error, reason}` with a text reason if grading could not
  finish. This records a grading error and fails at every threshold.
  A result passes an evaluator when its score is at least the
  evaluator's threshold (default `1.0`, so a boolean must be `true`). Build one
  with `evaluator/3` or use the built-ins: `equals/1`, `contains/1`,
  `matches/2`, `tool_called/2` and `judge/1`. A case whose run fails, raises or
  times out gets no scores and does not pass; an evaluator that raises scores
  `0`.
  """

  alias ExAgent.Eval.{Case, Evaluator, Report, Result}
  alias ExAgent.Message
  alias ExAgent.Message.{Part, Response}
  alias ExAgent.Tool.OutputLimit

  # Fields read from the target result by result/2. Output is carried separately.
  @report_fields [:status, :usage, :usage_status, :request_count, :tool_calls, :cost_cents]
  # Same per-operation limit as ExAgent.Jobs.
  @max_timeout_ms 4_294_967_295

  @typedoc "What evaluators receive for one run of one case."
  @type outcome :: %{
          required(:case) => Case.t(),
          required(:output) => term(),
          required(:result) => ExAgent.result() | nil,
          required(:error) => term() | nil,
          optional(:fixture) => ExAgent.Fixture.t()
        }

  @type score ::
          boolean()
          | number()
          | :skip
          | {boolean() | number() | :skip, String.t() | nil}
          | {:error, String.t()}

  @doc """
  Build an evaluator from a name and a function of `t:outcome/0`.
  Return `{:error, reason}` when the evaluator cannot grade the outcome.
  The report retains the text reason, marks the score as an error and assigns zero.
  A score or `:skip` may carry one optional explanation in a pair.
  Nesting that pair inside another pair records a grading error.
  With `:fixtures`, the outcome carries the case's `:fixture`; an evaluator
  that calls a model passes it as `fixture:` to `ExAgent.run/3` so its
  grading requests record and replay with the case.
  The optional `:threshold` defaults to `1.0`. Unknown or duplicate keys
  raise `ArgumentError` when the evaluator is constructed.
  """
  @spec evaluator(String.t(), (outcome() -> score()), keyword()) :: Evaluator.t()
  def evaluator(name, fun, opts \\ []) when is_binary(name) and is_function(fun, 1) do
    validate_options!(opts, "Eval.evaluator", [:threshold])
    evaluator = %Evaluator{name: name, fun: fun, threshold: Keyword.get(opts, :threshold, 1.0)}

    unless valid_evaluator?(evaluator),
      do: raise(ArgumentError, "threshold must be a number between 0 and 1")

    evaluator
  end

  @doc """
  Run every case and score it.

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
      `:mode` (defaults to `:replay`) and redaction callbacks for `ExAgent.Fixture.open/2`.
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
  name, a one-argument function and a numeric threshold from 0 through 1.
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
  def run(target, cases, opts \\ []) do
    validate_options!(opts, "Eval.run", [
      :evaluators,
      :concurrency,
      :timeout,
      :evaluator_timeout,
      :repeat,
      :fixtures,
      :run_opts
    ])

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

    unless match?(%ExAgent{}, target) or is_function(target, 2),
      do: raise(ArgumentError, "target must be an agent or a function of (input, run_opts)")

    if is_struct(target, ExAgent), do: Enum.each(cases, &validate_case_options!(&1, run_opts))
    unique_evaluators!(evaluators)
    runs = for c <- cases, attempt <- 1..repeat, do: {c, attempt}

    # Unlinked tasks: a process the target links to and that crashes must not
    # take the caller down with it.
    {:ok, sup} = Task.Supervisor.start_link()

    try do
      ExAgent.Eval.Fixtures.with_cases(cases, opts[:fixtures], fn fixtures ->
        runs =
          for {c, i} <- runs, do: {c, i, ExAgent.Eval.Fixtures.for_attempt(fixtures, c.name, i)}

        report =
          execute(
            sup,
            target,
            runs,
            evaluators,
            run_opts,
            concurrency,
            timeout,
            evaluator_timeout
          )

        ExAgent.Eval.Fixtures.finish(report, fixtures, opts[:fixtures] || [])
        |> Report.describe(cases, evaluators, opts[:fixtures])
      end)
    after
      Supervisor.stop(sup)
    end
  end

  defp valid_evaluator?(%Evaluator{name: name, fun: fun, threshold: threshold}) do
    is_binary(name) and is_function(fun, 1) and
      is_number(threshold) and threshold >= 0 and threshold <= 1
  end

  defp valid_evaluator?(_), do: false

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

  defp execute(sup, target, runs, evaluators, run_opts, concurrency, timeout, evaluator_timeout) do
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
              {:ok, f} -> attempt(target, c, attempt, run_opts, f)
            end

          compact_outcome(outcome, unscored? or not is_nil(outcome.error))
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

    if unscored? do
      outcomes |> Enum.map(&result(&1, [])) |> Report.new()
    else
      score_outcomes(sup, Enum.to_list(outcomes), evaluators, concurrency, evaluator_timeout)
    end
  end

  defp compact_outcome(%{result: result} = outcome, true) when is_map(result),
    do: %{outcome | result: Map.take(result, @report_fields)}

  defp compact_outcome(outcome, _unscored?), do: outcome

  defp score_outcomes(sup, outcomes, evaluators, concurrency, evaluator_timeout) do
    Task.Supervisor.async_stream_nolink(sup, outcomes, &score_all(&1, evaluators),
      max_concurrency: concurrency,
      timeout: evaluator_timeout,
      on_timeout: :kill_task,
      ordered: true
    )
    |> Stream.zip(outcomes)
    |> Enum.map(fn
      {{:ok, scores}, outcome} ->
        result(outcome, scores)

      {{:exit, reason}, outcome} ->
        abort_recording({:ok, outcome[:fixture]})
        result(outcome, timed_out(evaluators, outcome, reason))
    end)
    |> Report.new()
  end

  defp abort_recording({:ok, %ExAgent.Fixture{mode: mode} = f}) when mode != :replay,
    do: ExAgent.Fixture.abort(f)

  defp abort_recording(_handle), do: :ok

  # One run of the target; never raises, exits or throws into the caller.
  defp attempt(target, c, attempt, run_opts, fixture) do
    opts = Keyword.merge(run_opts, c.run_opts)
    opts = if fixture, do: Keyword.put(opts, :fixture, fixture), else: opts
    started = System.monotonic_time(:millisecond)

    {output, result, error} =
      try do
        case call(target, c.input, opts) do
          {:ok, %{output: output} = result} ->
            {output, result, nil}

          {:error, %ExAgent.RunError{reason: reason, partial: partial}} ->
            {nil, partial, reason || :error}

          {:error, reason} ->
            {nil, nil, reason || :error}

          other ->
            {nil, nil, {:invalid_target_result, other}}
        end
      rescue
        error -> {nil, nil, {:raised, Exception.message(error)}}
      catch
        :exit, reason -> {nil, nil, {:exit, reason}}
        :throw, value -> {nil, nil, {:throw, value}}
      end

    %{
      case: c,
      attempt: attempt,
      fixture: fixture,
      output: output,
      # A failed run keeps its partial result for usage, not for evaluators.
      result: result,
      continuation_id: paused_continuation_id(result, error),
      error: error,
      duration_ms: System.monotonic_time(:millisecond) - started
    }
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
      error: error,
      duration_ms: duration
    }

  defp score_all(%{error: nil} = outcome, evaluators) do
    view = %{case: outcome.case, output: outcome.output, result: outcome.result, error: nil}

    view =
      if outcome[:fixture],
        do: Map.put(view, :fixture, %{outcome.fixture | section: "grading"}),
        else: view

    Enum.map(evaluators, &score(&1, view))
  end

  defp score_all(_failed, _evaluators), do: []

  defp timed_out(_evaluators, %{error: error}, _reason) when not is_nil(error), do: []

  defp timed_out(evaluators, _outcome, reason) do
    why = if reason == :timeout, do: "evaluators timed out", else: "evaluators exited"
    Enum.map(evaluators, &grading_error(&1, why))
  end

  defp result(outcome, scores) do
    result = if is_map(outcome.result), do: outcome.result, else: %{}
    usage = Map.get(result, :usage)
    usage = if is_map(usage), do: usage, else: %{}
    partial_counts? = all_counts_partial?(outcome.error, result)
    cost = nonnegative_cost(Map.get(result, :cost_cents))

    %Result{
      case: outcome.case.name,
      attempt: outcome.attempt,
      run_status: run_status(result),
      continuation_id: outcome.continuation_id,
      output: outcome.output,
      error: outcome.error,
      scores: scores,
      passed: is_nil(outcome.error) and Enum.all?(scores, &(&1.passed != false)),
      duration_ms: outcome.duration_ms,
      input_tokens: count(Map.get(usage, :input_tokens)),
      output_tokens: count(Map.get(usage, :output_tokens)),
      token_coverage: %{
        input: token_coverage(usage, :input_tokens, "input", partial_counts?),
        output: token_coverage(usage, :output_tokens, "output", partial_counts?)
      },
      requests: count(Map.get(result, :request_count)),
      tool_calls: count(Map.get(result, :tool_calls)),
      cost_cents: cost,
      known_cost_cents: cost || partial_cost(usage)
    }
  end

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_), do: nil

  defp nonnegative_cost(value) when is_number(value) and value >= 0, do: value
  defp nonnegative_cost(_), do: nil

  defp partial_cost(%{
         accounting: %{"cost" => %{"availability" => "partial", "subtotal_cents" => n}}
       }),
       do: nonnegative_cost(n)

  defp partial_cost(_), do: nil

  defp run_status(%{status: status})
       when status in [:succeeded, :paused, :failed, :cancelled, :running],
       do: status

  defp run_status(_), do: nil

  # On success the missing direction can account for the overall partial
  # status. Its peer still has the coverage recorded in the ledger.
  defp all_counts_partial?(nil, %{
         status: status,
         usage: %{
           accounting: %{
             "version" => 1,
             "availability" => %{"input" => input, "output" => output}
           }
         }
       })
       when status == :succeeded and
              ((input == "available" and output in ["partial", "unavailable"]) or
                 (output == "available" and input in ["partial", "unavailable"])),
       do: false

  defp all_counts_partial?(_, result), do: Map.get(result, :usage_status) == :partial

  defp token_coverage(usage, field, dimension, partial_counts?) do
    with %{^field => n} when is_integer(n) and n >= 0 <- usage do
      availability =
        case usage do
          %{accounting: %{"availability" => %{^dimension => status}}} -> status
          _ -> nil
        end

      cond do
        availability == "unavailable" -> :unknown
        partial_counts? or availability == "partial" -> :partial
        true -> :complete
      end
    else
      _ -> :unknown
    end
  end

  defp call(%ExAgent{} = agent, input, opts), do: ExAgent.run(agent, input, opts)
  defp call(fun, input, opts), do: fun.(input, opts)

  defp score(%Evaluator{} = e, outcome) do
    normalized =
      try do
        normalize(e.fun.(outcome))
      rescue
        error -> {:failed, "evaluator raised: " <> Exception.message(error)}
      catch
        kind, reason -> {:failed, "evaluator #{kind}: " <> inspect(reason, limit: 5)}
      end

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
  end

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

    evaluator(Keyword.get(opts, :name, "equals"), fn %{case: c, output: output} ->
      if expected?(c), do: equal_output?(output, c.expected, opts), else: :skip
    end)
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

    evaluator(
      Keyword.get(opts, :name, "contains"),
      fn %{case: c, output: output} ->
        expected = List.wrap(c.expected)

        cond do
          not expected?(c) ->
            :skip

          not Enum.all?(expected, &(is_binary(&1) or is_number(&1))) ->
            {:error, "expected must be text, a number or a list of them"}

          true ->
            contains_score(output, expected, opts)
        end
      end,
      Keyword.take(opts, [:threshold])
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

    evaluator(Keyword.get(opts, :name, "matches"), fn %{output: output} ->
      is_binary(output) and Regex.match?(regex, output)
    end)
  end

  @doc """
  Counts calls to `name` emitted by the model, including calls with malformed
  arguments or failed execution. If an `:args` filter is supplied, only calls
  whose arguments decode to a map and pass the filter count. Absent arguments
  give the filter `%{}`. Supply a one-argument function for `:args`.
  With `:status`, count only calls whose first matching reply in the same
  response batch is a tool return with that status. A retry prompt consumes
  the call without recording a status. A user part closes the current batch.
  Replies before it still count. See `t:ExAgent.Message.Part.ToolReturn.status/0`.
  An argument filter checks the original request, before tool hooks.
  A non-negative integer for `:times` requires that exact count. With `nil`
  or no `:times`, at least one call must match. Use `:name` to label the score.
  Unknown or duplicate options raise `ArgumentError` at construction.
  By default this evaluator counts the target's `:new_messages`. A Composition
  or Flow requires an explicit step. Pass `step: "id"` to count calls in the
  retained `:messages` of that direct step or branch, including history from
  before a resume. A declared step that never started has an empty history.
  A function target using this option must supply a `:steps` list with exactly
  one matching `:id` and an ExAgent message list for that entry. Missing or
  ambiguous evidence records a grading error, including for `times: 0`.
  When a model response has omitted parts, visible matches give a lower bound.
  They can establish presence or disprove an exact count they already exceed.
  An undecidable count records a grading error at every threshold.
  """
  @spec tool_called(String.t(), keyword()) :: Evaluator.t()
  def tool_called(name, opts \\ []) when is_binary(name) do
    validate_options!(opts, "Eval.tool_called", [:name, :times, :args, :status, :step])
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

    evaluator(Keyword.get(opts, :name, "tool_called:" <> name), fn outcome ->
      messages = tool_history!(outcome, step)
      {count, reason} = count_calls(messages, name, args_filter, status)

      if Enum.any?(messages, &response_parts_omitted?/1) do
        reason = "Observed #{count} matching calls. Model response parts were omitted."

        cond do
          is_nil(times) and count > 0 -> {true, reason}
          is_integer(times) and count > times -> {false, reason}
          true -> {:error, reason}
        end
      else
        {if(is_nil(times), do: count > 0, else: count == times), reason}
      end
    end)
  end

  defp tool_history!(%{result: %{steps: _}}, nil),
    do: raise(ArgumentError, "tool_called requires :step for a workflow")

  defp tool_history!(%{result: %{new_messages: messages}}, nil) when is_list(messages),
    do: validate_history!(messages, ":new_messages")

  defp tool_history!(_, nil),
    do: raise(ArgumentError, "tool_called requires :new_messages to be a list")

  defp tool_history!(outcome, id), do: step_history!(outcome, id, "tool_called")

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

            %Part.User{}, {count, _pending} ->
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

  Workflow results require `:step`. Pass `step: "id"` to review the overall answer using only that direct step's
  retained transcript. The task and expected answer still come from the case.
  A declared step with an empty history is identified in the prompt. A missing
  or duplicate ID or an invalid selected history records a grading error before
  the reviewer runs. The step history has the same shape as for `tool_called/2`.

  The reviewer reasons before a final `VERDICT: PASS` or `VERDICT: FAIL` line.
  That last non-empty line may use Markdown emphasis, any letter case and a
  closing period (`**Verdict: pass.**`); other text on it is not a verdict.
  Set `reasoning: false` for the label-first format.

  Options: `:model` and `:criteria` (required), `:model_settings`,
  `:max_transcript_bytes` (default `16_000`, at least `1_024`), `:step`, `:name`. The
  reviewer's usage is not included in the report; an unusable reply scores `0`
  with the error as reason.
  Unknown or duplicate options raise `ArgumentError` before the reviewer is built.
  """
  @spec judge(keyword()) :: Evaluator.t()
  def judge(opts) do
    label = "Eval.judge"
    keys = [:model, :criteria, :model_settings, :max_transcript_bytes, :step, :name, :reasoning]
    ExAgent.Options.validate!(opts, label, keys, [:model, :criteria])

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
        instructions: """
        You grade an AI agent's final answer to a task against the criteria.
        Facts the agent obtained from tool results in the transcript are
        supported, not invented. When key content is given, the answer must
        convey it; extra correct detail is fine unless the criteria forbid it.
        #{format}
        """
      )

    evaluator(Keyword.get(opts, :name, "judge"), fn %{case: c, output: output} = outcome ->
      transcript = judge_transcript!(outcome, step, max_bytes)

      # Every part is bounded, so one large field cannot crowd out the rest.
      quarter = div(max_bytes, 4)

      key =
        if expected?(c),
          do:
            "\n\nKey content:\n<key_content>\n#{bounded(text(c.expected), quarter)}\n</key_content>",
          else: ""

      task = c.input |> ExAgent.Message.Transcript.user_text() |> bounded(quarter)

      prompt =
        "Criteria:\n#{criteria}\n\nTask:\n<task>\n#{task}\n</task>" <>
          "\n\n#{transcript_label} (may be shortened):\n<transcript>\n" <>
          transcript <>
          "\n</transcript>" <>
          key <> "\n\nFinal answer:\n<answer>\n#{bounded(text(output), 2 * quarter)}\n</answer>"

      case ExAgent.Judge.verdict(nil, reviewer, prompt, ["PASS", "FAIL"],
             reasoning: reasoning,
             fixture: Map.get(outcome, :fixture)
           ) do
        {:ok, "PASS", reason} ->
          {true, reason}

        {:ok, "FAIL", reason} ->
          {false, reason}

        {:error, {:model_request_failed, %ExAgent.RequestError{provider: :fixture}}} = error ->
          error

        {:error, reason} ->
          {:error, "reviewer failed: " <> inspect(reason, limit: 5)}
      end
    end)
  end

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
