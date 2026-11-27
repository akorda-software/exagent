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
  # Probability of drawing k attempts without replacement, with at least
  # one pass or with all passes. Update both binomial ratios in O(n).
  def case_reliability({passes, attempts}) do
    failures = attempts - passes

    0..(attempts - 1)
    |> Enum.map_reduce({0.0, 1.0}, fn drawn, {any, all} ->
      remaining = attempts - drawn
      any = if drawn >= failures, do: 1.0, else: any + (1.0 - any) * (passes / remaining)
      all = all * (max(passes - drawn, 0) / remaining)
      {{drawn + 1, %{pass_at_k: any, pass_all_k: all}}, {any, all}}
    end)
    |> elem(0)
    |> Map.new()
  end

  @doc false
  # Equal weight per case, for k supported by every case.
  def reliability(by_case) when map_size(by_case) == 0, do: %{}

  def reliability(by_case) do
    cases = by_case |> Enum.sort() |> Enum.map(&elem(&1, 1))
    count = length(cases)
    max_k = cases |> Enum.map(&map_size/1) |> Enum.min()

    Map.new(1..max_k, fn k ->
      {any, all} =
        Enum.reduce(cases, {0.0, 0.0}, fn metrics, {any, all} ->
          %{pass_at_k: at_k, pass_all_k: all_k} = Map.fetch!(metrics, k)
          {any + at_k, all + all_k}
        end)

      all = all / count
      {k, %{pass_at_k: any / count, pass_all_k: all, pass_hat_k: all}}
    end)
  end

  @doc false
  # The 95% equal-tailed interval of the posterior Beta(1 + hits, 1 + misses),
  # by bisection on its exact CDF (method "beta_uniform_v1").
  def beta_interval(hits, misses) do
    a = 1 + hits
    b = 1 + misses
    {beta_quantile(a, b, 0.025), beta_quantile(a, b, 0.975)}
  end

  defp beta_quantile(a, b, p), do: bisect(a, b, p, 0.0, 1.0)

  defp bisect(a, b, p, low, high) do
    mid = (low + high) / 2

    cond do
      mid <= low or mid >= high -> mid
      beta_cdf(a, b, mid) < p -> bisect(a, b, p, mid, high)
      true -> bisect(a, b, p, low, mid)
    end
  end

  # For integer a, b >= 1, I_x(a, b) = P(Binomial(a + b - 1, x) >= a); the
  # terms are summed from logarithms so that no power underflows early.
  defp beta_cdf(a, b, x) do
    m = a + b - 1
    log_x = :math.log(x)
    log_rest = :math.log(1 - x)

    {sum, _} =
      Enum.reduce(0..m, {0.0, 0.0}, fn j, {sum, log_choose} ->
        sum =
          if j >= a,
            do: sum + :math.exp(log_choose + j * log_x + (m - j) * log_rest),
            else: sum

        next = if j < m, do: log_choose + :math.log(m - j) - :math.log(j + 1), else: log_choose
        {sum, next}
      end)

    sum
  end

  defp mul({a, b}, {c, d}), do: reduce(a * c, b * d)
  defp add({a, b}, {c, d}), do: reduce(a * d + c * b, b * d)

  defp reduce(n, d) do
    g = Integer.gcd(n, d)
    {div(n, g), div(d, g)}
  end
end
