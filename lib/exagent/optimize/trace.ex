defmodule ExAgent.Optimize.Trace do
  @moduledoc false
  alias ExAgent.ErrorProjection
  alias ExAgent.Eval.Scenario
  alias ExAgent.Message.Transcript

  # These per-field budgets include JSON escaping and list separators. The
  # complete observation fits within 4096 encoded bytes.
  def observation(entry, attempt, outcome, scores) do
    result = outcome.result || %{}
    checks = Map.get(result, :output_checks) || %{}
    repairs = get_in(result, [Access.key(:output_repair), Access.key(:kinds)]) || []

    trace = %{
      case_id: text(entry.name, 256),
      attempt: attempt,
      input: text(input(entry.input), 768),
      scores: bounded_list(scores, 1_152, &score/1),
      output_repair_kinds: bounded_list(repairs, 256, &text(Atom.to_string(&1), 96)),
      failed_checks: check_names(checks, :failed),
      error_checks: check_names(checks, :error)
    }

    if is_nil(outcome.error),
      do: Map.put(trace, :output, text(outcome.output, 768)),
      else: Map.put(trace, :error, text(ErrorProjection.reason(outcome.error), 768))
  end

  def text(nil, _limit), do: nil

  def text(value, limit) do
    clipped =
      value |> Transcript.text() |> String.replace_invalid() |> String.byte_slice(0, limit - 2)

    if byte_size(Jason.encode!(clipped)) <= limit,
      do: :binary.copy(clipped),
      else: :binary.copy(String.byte_slice(clipped, 0, div(limit - 2, 6)))
  end

  defp input(%Scenario{simulator: simulator}) when not is_nil(simulator),
    do: "[simulated conversation]"

  defp input(%Scenario{turns: turns}),
    do: Enum.map_join(turns, "\n", fn {prompt, _actions} -> Transcript.user_text(prompt) end)

  defp input(prompt), do: Transcript.user_text(prompt)

  defp score(%{name: name, score: score, reason: reason}),
    do: %{evaluator: text(name, 96), score: score, reason: text(reason, 160)}

  defp check_names(checks, status) do
    checks
    |> Enum.filter(fn {_, check} -> check.status == status end)
    |> Enum.map(fn {name, _} -> Atom.to_string(name) end)
    |> Enum.sort()
    |> bounded_list(256, &text(&1, 96))
  end

  defp bounded_list(items, bytes, project) do
    {_, kept} =
      Enum.reduce_while(items, {bytes - 2, []}, fn item, {remaining, kept} ->
        value = project.(item)
        size = byte_size(Jason.encode!(value)) + 1

        if size <= remaining,
          do: {:cont, {remaining - size, [value | kept]}},
          else: {:halt, {remaining, kept}}
      end)

    Enum.reverse(kept)
  end
end
