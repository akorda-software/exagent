defmodule ExAgent.Eval.Online.Scoring do
  @moduledoc false

  alias ExAgent.Eval
  alias ExAgent.Eval.Accounting

  @fields ~w(input_tokens output_tokens requests cost_cents known_cost_cents input_coverage output_coverage request_coverage quality)
  @errors ~w(evaluator_failed timeout evaluator_exit delivery_unconfirmed job_failed)
  @terminal_statuses %{
    "succeeded" => :succeeded,
    "failed" => :failed,
    "cancelled" => :cancelled,
    "cancelled_before_start" => :cancelled_before_start,
    "denied" => :denied,
    "expired" => :expired
  }

  def timed(fun, timeout) do
    [result] =
      Task.Supervisor.async_stream_nolink(ExAgent.TaskSupervisor, [fun], fn run -> run.() end,
        max_concurrency: 1,
        timeout: timeout,
        on_timeout: :kill_task
      )
      |> Enum.to_list()

    result
  end

  def evaluate(sample, evaluator, opts) do
    timeout = opts[:timeout_ms]
    deadline = System.monotonic_time(:millisecond) + timeout
    budget = %{deadline: deadline, max_tokens: opts[:judge_max_tokens]}
    outcome = outcome(sample, budget)

    case timed(fn -> Eval.score_observation(evaluator, outcome) end, timeout) do
      {:ok, {%{error: true}, usage}} ->
        from_error("evaluator_failed", usage)

      {:ok, {%{score: score, passed: passed}, usage}} ->
        label = if is_nil(passed), do: "skip", else: if(passed, do: "pass", else: "fail")
        %{"score" => score, "label" => label, "error" => nil, "grading" => usage(usage)}

      {:exit, :timeout} ->
        error("timeout", evaluator)

      {:exit, _} ->
        error("evaluator_exit", evaluator)
    end
  end

  def error(reason, evaluator) when reason in @errors,
    do: from_error(reason, if(evaluator.model, do: Accounting.unknown()))

  defp from_error(reason, grading),
    do: %{"score" => nil, "label" => nil, "error" => reason, "grading" => usage(grading)}

  defp outcome(sample, budget) do
    %{"content" => content, "run_id" => run_id, "status" => status} = sample
    status = Map.fetch!(@terminal_statuses, status)
    labels = Map.take(sample, ~w(scope run_id source))

    %{
      case:
        Eval.Case.new(run_id, content["input"] || "",
          expected: content["expected"],
          metadata: labels
        ),
      output: content["output"],
      result: %{status: status, run_id: run_id},
      error: if(status != :succeeded, do: status),
      online: %{
        budget: budget,
        transcript: content["transcript"],
        tools: sample["tools"],
        tools_complete: sample["tools_complete"]
      }
    }
  end

  defp usage(nil), do: nil

  defp usage(grading) do
    %{
      "input_tokens" => known(grading.input_tokens, grading.token_coverage.input),
      "output_tokens" => known(grading.output_tokens, grading.token_coverage.output),
      "requests" => known(grading.requests, grading.request_coverage),
      "input_coverage" => Atom.to_string(grading.token_coverage.input),
      "output_coverage" => Atom.to_string(grading.token_coverage.output),
      "request_coverage" => Atom.to_string(grading.request_coverage),
      "cost_cents" => grading.cost_cents,
      "known_cost_cents" => grading.known_cost_cents,
      "quality" => Map.get(grading, :quality, "unknown")
    }
  end

  defp known(_value, :unknown), do: nil
  defp known(value, _coverage), do: value

  def valid?(%{"label" => label, "score" => score, "error" => error, "grading" => usage} = grade) do
    map_size(grade) == 4 and score?(label, score, error) and usage?(usage)
  end

  def valid?(_), do: false

  defp score?(nil, nil, error), do: error in @errors
  defp score?("skip", nil, nil), do: true

  defp score?(label, score, nil) when label in ["pass", "fail"],
    do: is_number(score) and score >= 0 and score <= 1

  defp score?(_, _, _), do: false

  defp usage?(nil), do: true

  defp usage?(usage) do
    ExAgent.Continuation.Record.exact?(usage, @fields) and
      usage["quality"] in ~w(reported normalized mixed unknown) and
      quantity?(usage["input_tokens"], usage["input_coverage"]) and
      quantity?(usage["output_tokens"], usage["output_coverage"]) and
      quantity?(usage["requests"], usage["request_coverage"]) and
      cost?(usage["cost_cents"]) and cost?(usage["known_cost_cents"])
  end

  defp quantity?(nil, "unknown"), do: true

  defp quantity?(value, coverage) when coverage in ["complete", "partial"],
    do: is_integer(value) and value >= 0

  defp quantity?(_, _), do: false
  defp cost?(value), do: is_nil(value) or (is_number(value) and value >= 0)
end
