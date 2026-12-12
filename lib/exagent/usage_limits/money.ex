defmodule ExAgent.UsageLimits.Money do
  @moduledoc false

  @max_amount 9_223_372_036_854_775_807
  @scale 1_000_000

  # Keep ordinary float arithmetic and its order. A valid estimate can
  # outgrow a double when converted or accumulated. At that magnitude the
  # overflowing operand is integral. If the other operand is fractional,
  # round up to a whole cent instead of understating the budget charge.
  def add_cents(a, b) when is_number(a) and is_number(b) do
    a + b
  rescue
    ArithmeticError -> ceil(a) + ceil(b)
  end

  def usd_to_cents(total) when is_number(total) do
    total * 100
  rescue
    ArithmeticError -> trunc(total) * 100
  end

  def adapter_amount?(amount), do: amount in 0..@max_amount

  def to_microcents(cents, rounding \\ :ceiling)

  def to_microcents(cents, _) when is_integer(cents) and cents >= 0, do: cents * @scale

  def to_microcents(cents, rounding) when is_float(cents) and cents >= 0,
    do: cents |> Decimal.from_float() |> to_microcents(rounding)

  def to_microcents(%Decimal{coef: 0}, _), do: 0

  def to_microcents(%Decimal{sign: 1, coef: coef, exp: exp}, rounding)
      when is_integer(coef) and coef > 0 and is_integer(exp) do
    exponent = exp + 6
    digits = byte_size(Integer.to_string(coef)) + exponent

    cond do
      digits > 19 ->
        @max_amount + 1

      digits <= 0 ->
        if rounding == :ceiling, do: 1, else: 0

      exponent >= 0 ->
        coef * Integer.pow(10, exponent)

      true ->
        divisor = Integer.pow(10, -exponent)
        whole = div(coef, divisor)
        if rounding == :ceiling and rem(coef, divisor) != 0, do: whole + 1, else: whole
    end
  end

  def to_microcents(_, _), do: nil

  def from_microcents(amount) when rem(amount, @scale) == 0, do: div(amount, @scale)

  def from_microcents(amount) do
    cents = amount / @scale

    if to_microcents(cents, :floor) == amount and to_microcents(cents) == amount,
      do: cents,
      else: Decimal.new(1, amount, -6)
  end

  def price_cents(quantity, rate) when is_integer(rate), do: quantity * rate

  def price_cents(quantity, rate) do
    %Decimal{sign: sign, coef: coef, exp: exp} = Decimal.from_float(rate)
    Decimal.new(sign, quantity * coef, exp) |> Decimal.to_float()
  end

  def reservation?(cents) do
    amount = to_microcents(cents)
    adapter_amount?(amount) and amount > 0
  end
end
