defmodule ExAgent.Eval.Accounting do
  @moduledoc false
  # Usage counts of a target attempt and of its grading. Unknown is never
  # zero: a count contributes to a subtotal only with `:complete` or
  # `:partial` coverage, and a cost total exists only when every part has one.

  alias ExAgent.Message.Usage
  alias ExAgent.UsageCoverage
  alias ExAgent.UsageLimits.Money

  @doc false
  # The target fields of an `ExAgent.Eval.Result` from a run result (or its
  # partial result) and the attempt's error.
  def counts(result, error) do
    result = if is_map(result), do: result, else: %{}
    usage = Map.get(result, :usage)
    usage = if is_map(usage), do: usage, else: %{}
    partial_counts? = all_counts_partial?(error, result)
    cost = nonnegative_cost(Map.get(result, :cost_cents))

    %{
      input_tokens: count(Map.get(usage, :input_tokens)),
      output_tokens: count(Map.get(usage, :output_tokens)),
      token_coverage: %{
        input: token_coverage(usage, :input_tokens, "input", partial_counts?),
        output: token_coverage(usage, :output_tokens, "output", partial_counts?)
      },
      requests: count(Map.get(result, :request_count)),
      cost_cents: cost,
      known_cost_cents: cost || partial_cost(usage)
    }
  end

  @doc false
  def add_turn(turn, previous) do
    totals = from_counts(turn.accounting)
    totals = if previous, do: combine([from_counts(previous), totals]), else: totals
    previous_calls = if previous, do: previous.tool_calls, else: 0

    %{
      input_tokens: if(totals.token_coverage.input != :unknown, do: totals.input_tokens),
      output_tokens: if(totals.token_coverage.output != :unknown, do: totals.output_tokens),
      token_coverage: totals.token_coverage,
      requests: if(totals.request_coverage == :complete, do: totals.requests),
      tool_calls:
        if(is_integer(previous_calls) and is_integer(turn.tool_calls),
          do: previous_calls + turn.tool_calls
        ),
      cost_cents: totals.cost_cents,
      known_cost_cents: totals.known_cost_cents
    }
  end

  def interrupted(counts) do
    counts
    |> Map.put(:cost_cents, nil)
    |> Map.update!(
      :token_coverage,
      &Map.new(&1, fn {k, v} -> {k, if(v == :unknown, do: :unknown, else: :partial)} end)
    )
  end

  @doc false
  # Grading that an evaluator reports: an `ExAgent.Result`, an
  # `ExAgent.RunError` (its partial result), an `ExAgent.Message.Usage` or a
  # list of them. `{:ok, nil}` for an empty list.
  def grading(items) when is_list(items) do
    if List.improper?(items) do
      :error
    else
      Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
        case grading(item) do
          {:ok, grading} -> {:cont, {:ok, [grading | acc]}}
          :error -> {:halt, :error}
        end
      end)
      |> case do
        {:ok, gradings} -> {:ok, combine(gradings)}
        :error -> :error
      end
    end
  end

  def grading(%ExAgent.Result{} = result), do: {:ok, from_counts(counts(result, nil))}

  def grading(%ExAgent.RunError{reason: reason, partial: partial}),
    do: {:ok, from_counts(counts(partial, reason || :error))}

  def grading(%Usage{} = usage) do
    usage = Usage.qualify(usage)
    cost = Usage.estimated_cost(usage)
    {:ok, from_counts(counts(%{usage: usage, cost_cents: cost}, nil))}
  end

  def grading(_), do: :error

  @doc false
  def quality(%ExAgent.Result{usage: usage}), do: quality(usage)
  def quality(%ExAgent.RunError{partial: partial}), do: quality(partial)
  def quality(%Usage{} = usage), do: UsageCoverage.project(usage).usage.accounting["quality"]

  def quality(items) when is_list(items) do
    case Enum.uniq(Enum.map(items, &quality/1)) do
      [] -> "unknown"
      [quality] -> quality
      _ -> "mixed"
    end
  end

  def quality(_), do: "unknown"

  @doc false
  # The grading of an evaluator that uses a model but reported nothing.
  def unknown do
    %{
      input_tokens: 0,
      output_tokens: 0,
      token_coverage: %{input: :unknown, output: :unknown},
      requests: 0,
      request_coverage: :unknown,
      cost_cents: nil,
      known_cost_cents: nil
    }
  end

  @doc false
  # Sum gradings; `nil` for none.
  def combine([]), do: nil

  def combine(gradings) do
    %{
      input_tokens: Enum.sum(Enum.map(gradings, & &1.input_tokens)),
      output_tokens: Enum.sum(Enum.map(gradings, & &1.output_tokens)),
      token_coverage: %{
        input: coverage(Enum.map(gradings, & &1.token_coverage.input)),
        output: coverage(Enum.map(gradings, & &1.token_coverage.output))
      },
      requests: Enum.sum(Enum.map(gradings, & &1.requests)),
      request_coverage: coverage(Enum.map(gradings, & &1.request_coverage)),
      cost_cents: total_cost(gradings),
      known_cost_cents: known_cost(gradings)
    }
  end

  def total_cost([]), do: nil

  def total_cost(rows) do
    Enum.reduce_while(rows, 0, fn
      %{cost_cents: cost}, sum when is_number(cost) -> {:cont, Money.add_cents(sum, cost)}
      _, _ -> {:halt, nil}
    end)
  end

  def known_cost(rows) do
    Enum.reduce(rows, nil, fn
      %{known_cost_cents: cost}, sum when is_number(cost) and cost >= 0 ->
        Money.add_cents(sum || 0, cost)

      _, sum ->
        sum
    end)
  end

  defp from_counts(counts) do
    %{
      input_tokens: known(counts, :input_tokens, :input),
      output_tokens: known(counts, :output_tokens, :output),
      token_coverage: counts.token_coverage,
      requests: counts.requests || 0,
      request_coverage: if(counts.requests, do: :complete, else: :unknown),
      cost_cents: counts.cost_cents,
      known_cost_cents: counts.known_cost_cents
    }
  end

  defp known(counts, field, dimension) do
    if counts.token_coverage[dimension] in [:complete, :partial],
      do: Map.fetch!(counts, field),
      else: 0
  end

  defp coverage([first | rest]),
    do: if(Enum.all?(rest, &(&1 == first)), do: first, else: :partial)

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_), do: nil

  defp nonnegative_cost(value) when is_number(value) and value >= 0, do: value
  defp nonnegative_cost(_), do: nil

  defp partial_cost(%Usage{} = usage), do: UsageCoverage.subtotal(usage)

  defp partial_cost(%{
         accounting: %{"cost" => %{"availability" => "partial", "subtotal_cents" => n}}
       }),
       do: nonnegative_cost(n)

  defp partial_cost(_), do: nil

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

  defp all_counts_partial?(nil, %{
         status: :succeeded,
         usage_status: :partial,
         usage: %{accounting: %{"version" => 1, "availability" => availability}}
       })
       when is_map(availability),
       do: "partial" not in Map.values(availability)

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
end
