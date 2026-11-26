defmodule ExAgent.UsageCoverage do
  @moduledoc false
  alias ExAgent.Message.Usage

  @counters [
    {:input_tokens, "input", [:input_tokens]},
    {:output_tokens, "output", [:output_tokens]},
    {:cache_read_tokens, "cache_read", [:details, "cached_tokens"]},
    {:cache_write_tokens, "cache_write", [:details, "cache_creation_input_tokens"]},
    {:reasoning_tokens, "reasoning", [:details, "reasoning_tokens"]}
  ]

  # Coverage describes the measured dimensions. A price is independent of token
  # coverage, and a known subtotal never becomes the total of a missing report.
  def project(usage, complete? \\ true)

  def project(nil, _),
    do: %{usage: nil, usage_status: :unknown, cost_cents: nil, cost_status: :unknown}

  def project(%Usage{} = usage, complete?) do
    usage = Usage.qualify(usage)
    status = status(usage, complete?)
    cost = Usage.estimated_cost(usage)

    %{
      usage:
        if(status == :unknown, do: put_in(usage.accounting["quality"], "unknown"), else: usage),
      usage_status: status,
      cost_cents: cost,
      cost_status: if(is_number(cost), do: :known, else: :unknown)
    }
  end

  def incomplete(nil), do: project(nil)
  def incomplete(usage), do: usage |> Usage.partial() |> project()

  # A cumulative update replaces only what it reports. Older measurements
  # omitted from that update are subtotals with their original provenance.
  def merge_reports(nil, report), do: report
  def merge_reports(previous, nil), do: previous

  def merge_reports(previous, report) do
    previous = Usage.qualify(previous)
    report = Usage.qualify(report)
    latest = Usage.known_measurements(report)
    carried = Map.drop(Usage.known_measurements(previous), Map.keys(latest))

    merged =
      Enum.reduce(@counters, Usage.preserve_reported(previous, report), fn
        {key, dimension, [field | rest]}, merged when is_map_key(carried, key) ->
          merged
          |> put_in([Access.key(field) | rest], carried[key])
          |> put_in([Access.key(:accounting), "availability", dimension], "partial")

        _, merged ->
          merged
      end)

    quality =
      cond do
        map_size(carried) == 0 ->
          report.accounting["quality"]

        map_size(latest) == 0 ->
          previous.accounting["quality"]

        report.accounting["quality"] == previous.accounting["quality"] ->
          report.accounting["quality"]

        true ->
          "mixed"
      end

    merged |> put_in([Access.key(:accounting), "quality"], quality) |> carry_cost(previous)
  end

  defp carry_cost(usage, previous) do
    earlier = previous.accounting["cost"]

    if not measured_price?(usage.accounting["cost"]) and measured_price?(earlier) do
      Usage.with_cost(usage, earlier["subtotal_cents"], earlier["source"], false)
    else
      usage
    end
  end

  defp measured_price?(%{"availability" => coverage, "subtotal_cents" => subtotal}),
    do: coverage in ["available", "partial"] and is_number(subtotal)

  defp status(usage, complete?) do
    units = Map.values(usage.units)

    cond do
      complete? and Usage.complete?(usage) and
        "partial" not in Map.values(usage.accounting["availability"]) and
          not Enum.any?(units, &(&1["availability"] == "partial")) ->
        :complete

      map_size(Usage.known_measurements(usage)) > 0 or
          Enum.any?(units, &(&1["availability"] in ["available", "partial"])) ->
        :partial

      true ->
        :unknown
    end
  end

  def telemetry(%{usage: usage, usage_status: status, cost_cents: cost, cost_status: cost_status}) do
    meta = %{
      usage_status: status,
      usage_quality: if(status != :unknown, do: usage.accounting["quality"]),
      cost_status: cost_status
    }

    subtotal = subtotal(usage)

    cond do
      is_number(cost) -> Map.put(meta, :cost_cents, cost)
      is_number(subtotal) -> Map.put(meta, :cost_subtotal_cents, subtotal)
      true -> meta
    end
  end

  def subtotal(%Usage{
        accounting: %{"cost" => %{"availability" => "partial", "subtotal_cents" => cents}}
      })
      when is_number(cents) and cents >= 0,
      do: cents

  def subtotal(_), do: nil
end
