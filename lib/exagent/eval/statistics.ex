defmodule ExAgent.Eval.Statistics do
  @moduledoc false
  # Method "beta_paired_v1": each case's pass probability has the posterior
  # Beta(1 + passes, 1 + failures) in each report. Deterministic and exact
  # where the formula allows it: no sampling and no dependencies.

  # Two-sided 95% normal quantile.
  @z 1.959963984540054

  @doc false
  # `%{case => {passes, attempts}}`; a failed attempt counts as a failure.
  def counts(results) do
    Enum.reduce(results, %{}, fn result, counts ->
      pass = if result.passed == true, do: 1, else: 0
      Map.update(counts, result.case, {pass, 1}, fn {c, n} -> {c + pass, n + 1} end)
    end)
  end

  @doc false
  # The 95% interval of the mean change in posterior pass probability over
  # the shared cases, by the normal approximation of a sum of independent
  # differences, clamped to [-1, 1].
  def delta_interval([]), do: nil

  def delta_interval(pairs) do
    m = length(pairs)

    {sum, variance} =
      Enum.reduce(pairs, {0.0, 0.0}, fn {base, candidate}, {sum, variance} ->
        {mb, vb} = moments(base)
        {mc, vc} = moments(candidate)
        {sum + mc - mb, variance + vb + vc}
      end)

    mean = sum / m
    half = @z * :math.sqrt(variance) / m
    {max(-1.0, mean - half), min(1.0, mean + half)}
  end

  defp moments({c, n}) do
    a = 1 + c
    b = 1 + n - c
    {a / (a + b), a * b / ((a + b) * (a + b) * (a + b + 1))}
  end

  @doc false
  # P(p_candidate < p_base) as an exact fraction `{numerator, denominator}`
  # (Evan Miller's closed form for integer Beta parameters):
  #   sum_{i=0}^{a_b-1} B(a_c+i, b_c+b_b) / ((b_b+i) B(1+i, b_b) B(a_c, b_c)),
  # with T_0 = prod_{j<b_b} (b_c+j)/(a_c+b_c+j) and
  # T_i = T_{i-1} (a_c+i-1)(b_b+i-1) / ((a_c+b_c+b_b+i-1) i).
  def regression_probability({cb, nb}, {cc, nc}) do
    {ab, bb, ac, bc} = {1 + cb, 1 + nb - cb, 1 + cc, 1 + nc - cc}
    first = Enum.reduce(0..(bb - 1)//1, {1, 1}, &mul(&2, {bc + &1, ac + bc + &1}))

    {sum, _} =
      Enum.reduce(1..(ab - 1)//1, {first, first}, fn i, {sum, term} ->
        term = mul(term, {(ac + i - 1) * (bb + i - 1), (ac + bc + bb + i - 1) * i})
        {add(sum, term), term}
      end)

    sum
  end

  @doc false
  def significant?({num, den}), do: 20 * num >= 19 * den

  @doc false
  # Mean over cases of pass@k (1 - C(n-c,k)/C(n,k)) and pass^k (C(c,k)/C(n,k),
  # tau-bench), for k from 1 to the fewest attempts of any case.
  def reliability(counts) when map_size(counts) == 0, do: %{}

  def reliability(counts) do
    cases = Map.values(counts)
    max_k = cases |> Enum.map(&elem(&1, 1)) |> Enum.min()

    Map.new(1..max_k//1, fn k ->
      {at, hat} =
        Enum.reduce(cases, {0.0, 0.0}, fn {c, n}, {at, hat} ->
          all = binomial(n, k)
          {at + 1 - binomial(n - c, k) / all, hat + binomial(c, k) / all}
        end)

      {k, %{pass_at_k: at / length(cases), pass_hat_k: hat / length(cases)}}
    end)
  end

  defp binomial(n, k) when k < 0 or k > n, do: 0

  defp binomial(n, k) do
    k = min(k, n - k)
    Enum.reduce(1..k//1, 1, fn i, acc -> div(acc * (n - k + i), i) end)
  end

  defp mul({a, b}, {c, d}), do: reduce(a * c, b * d)
  defp add({a, b}, {c, d}), do: reduce(a * d + c * b, b * d)

  defp reduce(n, d) do
    g = Integer.gcd(n, d)
    {div(n, g), div(d, g)}
  end
end
