defmodule ExAgent.Optimize.Evaluation do
  @moduledoc false

  alias ExAgent.Eval
  alias ExAgent.Message.Usage
  alias ExAgent.Optimize.Trace

  def run(agent, cases, opts, collect_traces?) do
    table = :ets.new(:optimize_observations, [:set, :private])
    :ets.insert(table, {:usage, Usage.sum([])})

    capture = fn {entry, attempt, outcome, scores} ->
      # Collect qualified usage and one representative trace per case. The
      # observer runs in case and attempt order in the report collector.
      usage = Usage.add(:ets.lookup_element(table, :usage, 2), target_usage(outcome))
      :ets.insert(table, {:usage, usage})

      if collect_traces? do
        score = attempt_score(scores)

        case :ets.lookup(table, {:trace, entry.name}) do
          [{_, previous, _}] when previous <= score ->
            :ok

          _ ->
            :ets.insert(
              table,
              {{:trace, entry.name}, score, Trace.observation(entry, attempt, outcome, scores)}
            )
        end
      end
    end

    try do
      report = Eval.run_with_trace(agent, cases, opts, capture)
      by_case = Enum.group_by(report.results, & &1.case, &attempt_score(&1.scores))
      by_case = Map.new(by_case, fn {name, attempts} -> {name, mean(attempts)} end)

      traces =
        if collect_traces? do
          Map.new(cases, fn entry ->
            {entry.name, :ets.lookup_element(table, {:trace, entry.name}, 3)}
          end)
        else
          %{}
        end

      # Grading and simulated users are part of the cost of a target phase.
      auxiliary = Enum.reject([report.summary.grading, report.summary.simulation], &is_nil/1)
      target = :ets.lookup_element(table, :usage, 2)
      requests = sum_requests([report.summary | auxiliary])

      %{
        report: report,
        by_case: by_case,
        score: score_for(by_case, cases),
        traces: traces,
        usage: Usage.sum([target | Enum.map(auxiliary, &usage_from_counts/1)]),
        requests: requests
      }
    after
      :ets.delete(table)
    end
  end

  def score_for(by_case, cases), do: cases |> Enum.map(&Map.fetch!(by_case, &1.name)) |> mean()

  defp attempt_score(scores) do
    scores
    |> Enum.map(& &1.score)
    |> Enum.filter(&is_number/1)
    |> mean()
  end

  defp mean([]), do: 0.0
  defp mean(scores), do: Enum.sum(scores) / length(scores)

  defp sum_requests(counts) do
    Enum.reduce_while(counts, 0, fn
      %{request_coverage: :complete, requests: n}, total -> {:cont, total + n}
      _, _ -> {:halt, nil}
    end)
  end

  defp target_usage(%{counts: counts}) when is_map(counts), do: usage_from_counts(counts)
  defp target_usage(%{result: %{usage: %Usage{} = usage}}), do: usage
  defp target_usage(_), do: Usage.qualify(nil)

  defp usage_from_counts(counts) do
    %{input: input, output: output} = counts.token_coverage

    usage =
      Usage.qualify(%Usage{
        input_tokens: if(input != :unknown, do: counts.input_tokens),
        output_tokens: if(output != :unknown, do: counts.output_tokens)
      })

    usage =
      for {name, :partial} <- [{"input", input}, {"output", output}], reduce: usage do
        usage -> put_in(usage.accounting["availability"][name], "partial")
      end

    case counts do
      %{cost_cents: cost} when is_number(cost) ->
        Usage.with_cost(usage, cost, "aggregate")

      %{known_cost_cents: subtotal} when is_number(subtotal) ->
        Usage.with_cost(usage, subtotal, "aggregate", false)

      _ ->
        usage
    end
  end
end
