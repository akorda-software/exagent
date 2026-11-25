defmodule ExAgent.ExecutionScope.Totals do
  @moduledoc false
  alias ExAgent.Message.Usage

  # Keep the first report intact. Usage.add/2 canonicalizes details only
  # from the second report on.
  defstruct usage: nil, complete: true, units: 0, scale: 1, float: false, count: 0

  def add(:ordered, _, _), do: :ordered

  def add(sum, value, complete) do
    usage = Usage.qualify(value)
    cost = usage.accounting["cost"]["subtotal_cents"]
    # The first omission marker and the special left identity in Usage.add
    # can make map order observable even when counts are integers.
    if is_nil(usage.payload_omitted) and usage != Usage.sum([]) do
      sum = add_cost(sum, cost)
      # Only the scalar subtotal requires a historical-order fold. Avoid
      # rounding a provisional number (or overflowing it) during regrouping.
      term =
        if sum.usage && sum.units == :ordered,
          do: put_in(usage.accounting["cost"]["subtotal_cents"], nil),
          else: usage

      %{
        sum
        | usage: if(sum.usage, do: Usage.add(sum.usage, term), else: usage),
          count: sum.count + 1,
          complete: sum.complete and complete
      }
    else
      :ordered
    end
  end

  defp add_cost(%{units: :ordered} = sum, _), do: sum
  defp add_cost(sum, nil), do: sum

  defp add_cost(sum, n) when is_integer(n) and not sum.float,
    do: %{sum | units: sum.units + n}

  defp add_cost(sum, n) do
    # Nonnegative IEEE doubles have power-of-two denominators. If the sum
    # on their finest grid fits the significand, all intermediate sums are
    # exact in any order. Preserve signed zero via the historical fold.
    {num, den} = if is_float(n), do: Float.ratio(n), else: {n, 1}
    scale = max(den, sum.scale)
    units = sum.units * div(scale, sum.scale) + num * div(scale, den)

    if units <= 9_007_199_254_740_992 and not (is_float(n) and <<n::float>> == <<1::1, 0::63>>),
      do: %{sum | units: units, scale: scale, float: true},
      else: %{sum | units: :ordered}
  end
end
