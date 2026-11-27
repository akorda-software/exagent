defmodule ExAgent.Qualification.Cost do
  @moduledoc false

  @unknown %{currency: "USD", upper_bound: nil, basis: :unknown}

  def bound(
        %{pricing: %{currency: "USD"}, limits: %{context: context} = limits} = model,
        true,
        requests
      )
      when is_integer(context) and context > 0 do
    components = ReqLLM.Pricing.components(model)
    token_limits = %{input: context, output: limits[:output] || context}

    # Count every listed rate that could apply, including mutually exclusive
    # tiers and surcharges. The probes use text and host tools only.
    prices = Enum.map(components, &price(&1, token_limits, components))

    if Enum.all?(prices, &match?({_, amount} when is_number(amount), &1)) and
         Enum.any?(prices, &match?({:input, _}, &1)) and
         Enum.any?(prices, &match?({:output, _}, &1)) do
      {multipliers, charges} = Enum.split_with(prices, &match?({:multiplier, _}, &1))
      total = requests * Enum.sum(Enum.map(charges, &elem(&1, 1)))
      total = Enum.reduce(multipliers, total, fn {_, factor}, cost -> cost * factor end)
      %{currency: "USD", upper_bound: Float.ceil(total * 1.0, 6), basis: :catalogue_limits}
    else
      @unknown
    end
  end

  def bound(_, _, _), do: @unknown

  defp price(%{kind: kind}, _, _) when kind in ["tool", "image", "storage"], do: {:unused, 0}

  defp price(%{kind: "other", multiplier: factor}, _, _) when is_number(factor) and factor >= 0,
    do: {:multiplier, max(factor, 1)}

  defp price(%{kind: "request", per: per, rate: rate}, _, _)
       when is_integer(per) and per > 0 and is_number(rate) and rate >= 0,
       do: {:request, rate / per}

  defp price(
         %{kind: "token", unit: "token", id: "token." <> id, per: per} = item,
         limits,
         components
       )
       when is_integer(per) and per > 0 do
    # Rate variants retain the base dimension, for example token.input.long_context.
    dimension = id |> String.split(".", parts: 2) |> hd()

    with rate when is_number(rate) and rate >= 0 <- rate(item, components) do
      case dimension do
        "input" -> {:input, rate * limits.input / per}
        "output" -> {:output, rate * limits.output / per}
        "reasoning" -> {:reasoning, rate * limits.output / per}
        cache when cache in ["cache_read", "cache_write"] -> {:cache, rate * limits.input / per}
        _ -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp price(_, _, _), do: :unknown

  defp rate(%{rate: rate}, _), do: rate

  defp rate(%{multiplier: factor, derives_from: source}, components)
       when is_number(factor) and factor >= 0 do
    case Enum.find(components, &(&1.id == source)) do
      %{rate: rate} when is_number(rate) and rate >= 0 -> factor * rate
      _ -> nil
    end
  end

  defp rate(_, _), do: nil
end
