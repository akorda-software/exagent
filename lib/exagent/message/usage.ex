defmodule ExAgent.Message.Usage do
  @moduledoc """
  Qualified metrics for a response or aggregate. `accounting` is a versioned,
  string-keyed JSON map, separate from additive token details. Reported means
  reported to the host by the Model contract, not audited provider presence.
  Cost is always an estimate in cents, never an invoice.

  `payload_omitted` marks bounded postdecode omission of oversized details or
  dimensions. Retained metric availability remains explicit; omitted values
  are not zero. The marker is versioned independently of accounting v1.
  """
  @derive [Jason.Encoder]
  @enforce_keys [:input_tokens, :output_tokens]
  defstruct [:input_tokens, :output_tokens, :accounting, :payload_omitted, details: %{}]

  @type t :: %__MODULE__{
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          accounting: map() | nil,
          details: map()
        }

  @dimensions ~w(input output cache_read cache_write reasoning)
  @availability ~w(available unavailable partial)
  @additive_details [
    {"total_tokens", ["total_tokens"]},
    {"cached_tokens", ["cached_tokens", "cache_read_input_tokens", "cached_input"]},
    {"cache_creation_input_tokens",
     ["cache_creation_input_tokens", "cache_creation_tokens", "cache_creation"]},
    {"reasoning_tokens", ["reasoning_tokens", "reasoning"]}
  ]

  @doc false
  def qualify(nil), do: qualify(%__MODULE__{input_tokens: nil, output_tokens: nil})
  def qualify(%__MODULE__{accounting: accounting} = usage) when is_map(accounting), do: usage

  def qualify(%__MODULE__{} = usage) do
    %{usage | accounting: marker(usage, "model", "reported")}
  end

  defp marker(usage, source, quality) do
    details = additive_details(usage.details)

    %{
      "version" => 1,
      "source" => source,
      "quality" => quality,
      "provider_presence" => "unknown",
      "input_semantics" => "unknown",
      "reasoning_semantics" => "unknown",
      "availability" => %{
        "input" => available(usage.input_tokens),
        "output" => available(usage.output_tokens),
        "cache_read" => available(details["cached_tokens"]),
        "cache_write" => available(details["cache_creation_input_tokens"]),
        "reasoning" => available(details["reasoning_tokens"])
      },
      "cost" => cost_map(nil, "unknown")
    }
  end

  @doc false
  def normalized(public, currency \\ "USD") do
    public = if is_map(public), do: public, else: %{}

    usage = %__MODULE__{
      input_tokens: metric(public, [:input_tokens, :input]),
      output_tokens: metric(public, [:output_tokens, :output]),
      details: %{}
    }

    details =
      for {key, aliases} <- [
            {"cached_tokens", [:cached_tokens, :cached_input]},
            {"cache_creation_input_tokens", [:cache_creation_tokens, :cache_creation]},
            {"reasoning_tokens", [:reasoning_tokens, :reasoning]}
          ],
          value = metric(public, aliases),
          value != nil,
          into: %{},
          do: {key, value}

    usage = %{usage | details: details}
    accounting = marker(usage, "req_llm", "normalized")

    input_semantics =
      case get(public, :input_includes_cached) do
        true -> "inclusive"
        false -> "exclusive_cache"
        _ -> "unknown"
      end

    reasoning_semantics =
      case get(public, :add_reasoning_to_cost) do
        false -> "included_in_output"
        true -> "separate"
        _ -> "unknown"
      end

    total = get(public, :total_cost)
    total = if total == nil, do: get(get(public, :cost), :total), else: total
    cents = if currency == "USD" and is_number(total) and total >= 0, do: total * 100

    %{
      usage
      | accounting: %{
          accounting
          | "input_semantics" => input_semantics,
            "reasoning_semantics" => reasoning_semantics,
            "cost" => cost_map(cents, "req_llm")
        }
    }
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp get(_, _), do: nil

  defp metric(map, keys) do
    value =
      Enum.find_value(keys, fn key ->
        case get(map, key) do
          nil -> nil
          value -> {:value, value}
        end
      end)

    case value do
      {:value, n} when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  @doc false
  def detail(usage, key) do
    detail_value(usage.details, key)
  end

  @doc false
  def canonical_details(usage), do: additive_details(usage.details)

  @doc false
  def for_export(%__MODULE__{} = usage) do
    %__MODULE__{
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      details: canonical_details(usage),
      accounting: usage.accounting,
      payload_omitted: usage.payload_omitted
    }
  end

  @doc false
  # Token measurements of one request: only the dimensions whose availability
  # is "available". A dimension that was not reported is absent, never zero.
  def available_measurements(%__MODULE__{} = usage) do
    usage = qualify(usage)
    availability = usage.accounting["availability"] || %{}
    details = additive_details(usage.details)

    [
      {:input_tokens, "input", usage.input_tokens},
      {:output_tokens, "output", usage.output_tokens},
      {:cache_read_tokens, "cache_read", details["cached_tokens"]},
      {:cache_write_tokens, "cache_write", details["cache_creation_input_tokens"]},
      {:reasoning_tokens, "reasoning", details["reasoning_tokens"]}
    ]
    |> Enum.filter(fn {_, dimension, value} ->
      availability[dimension] == "available" and is_integer(value) and value >= 0
    end)
    |> Map.new(fn {key, _, value} -> {key, value} end)
  end

  def available_measurements(_), do: %{}

  defp detail_value(details, key),
    do:
      Map.get(
        details,
        key,
        Enum.find_value(details, fn {k, v} ->
          if is_atom(k) and Atom.to_string(k) == key, do: v
        end)
      )

  defp additive_details(details) do
    for {key, aliases} <- @additive_details,
        value =
          Enum.find_value(aliases, fn name ->
            case detail_value(details, name) do
              nil -> nil
              value -> {:present, value}
            end
          end),
        match?({:present, n} when is_integer(n) and n >= 0, value),
        into: %{},
        do: {key, elem(value, 1)}
  end

  defp available(n) when is_integer(n) and n >= 0, do: "available"
  defp available(_), do: "unavailable"

  @doc false
  def with_cost(usage, cents, source, complete? \\ true) do
    usage = qualify(usage)
    cost = cost_map(cents, source)

    cost =
      if is_number(cents) and not complete?,
        do: %{cost | "cents" => nil, "availability" => "partial"},
        else: cost

    %{usage | accounting: Map.put(usage.accounting, "cost", cost)}
  end

  defp cost_map(cents, source) do
    %{
      "cents" => cents,
      "subtotal_cents" => cents,
      "source" => source,
      "quality" => "estimated",
      "availability" => if(is_number(cents), do: "available", else: "unavailable")
    }
  end

  @doc false
  def estimated_cost(usage), do: get_in(qualify(usage).accounting, ["cost", "cents"])

  @doc false
  def complete?(usage) do
    accounting = qualify(usage).accounting
    Enum.all?(~w(input output), &(accounting["availability"][&1] == "available"))
  end

  @doc false
  def priceable?(%__MODULE__{input_tokens: input, output_tokens: output} = usage) do
    availability = qualify(usage).accounting["availability"]

    is_integer(input) and is_integer(output) and
      Enum.all?(~w(input output), &(availability[&1] in ~w(available partial)))
  end

  @doc false
  def partial(usage) do
    usage = qualify(usage)

    availability =
      Map.new(usage.accounting["availability"], fn {k, v} ->
        {k, if(v == "available", do: "partial", else: v)}
      end)

    cost = usage.accounting["cost"]

    cost = %{
      cost
      | "cents" => nil,
        "availability" =>
          if(cost["availability"] == "available", do: "partial", else: cost["availability"])
    }

    %{usage | accounting: %{usage.accounting | "availability" => availability, "cost" => cost}}
  end

  @doc false
  def sum([]),
    do: qualify(%__MODULE__{input_tokens: 0, output_tokens: 0}) |> with_cost(0, "aggregate")

  def sum([usage]), do: qualify(usage)
  def sum([usage | rest]), do: Enum.reduce(rest, qualify(usage), &add(&2, &1))

  @doc false
  def add(left, right) do
    if left == sum([]), do: qualify(right), else: add_qualified(left, right)
  end

  defp add_qualified(left, right) do
    left = qualify(left)
    right = qualify(right)
    a = left.accounting
    b = right.accounting

    availability =
      Map.new(@dimensions, &{&1, coverage(a["availability"][&1], b["availability"][&1])})

    cost_availability = coverage(a["cost"]["availability"], b["cost"]["availability"])
    subtotal = add_number(a["cost"]["subtotal_cents"], b["cost"]["subtotal_cents"])

    cost = %{
      "cents" => if(cost_availability == "available", do: subtotal),
      "subtotal_cents" => subtotal,
      "source" => same(a["cost"]["source"], b["cost"]["source"], "mixed"),
      "quality" => "estimated",
      "availability" => cost_availability
    }

    %__MODULE__{
      input_tokens: add_number(left.input_tokens, right.input_tokens),
      output_tokens: add_number(left.output_tokens, right.output_tokens),
      details: add_details(left.details, right.details),
      payload_omitted: left.payload_omitted || right.payload_omitted,
      accounting: %{
        "version" => 1,
        "source" => "aggregate",
        "quality" => same(a["quality"], b["quality"], "mixed"),
        "provider_presence" => "unknown",
        "availability" => availability,
        "cost" => cost,
        "input_semantics" => same(a["input_semantics"], b["input_semantics"], "unknown"),
        "reasoning_semantics" =>
          same(a["reasoning_semantics"], b["reasoning_semantics"], "unknown")
      }
    }
  end

  defp coverage(a, a), do: a
  defp coverage(_, _), do: "partial"
  defp same(a, a, _), do: a
  defp same(_, _, fallback), do: fallback
  defp add_number(nil, nil), do: nil
  defp add_number(a, b), do: (a || 0) + (b || 0)

  defp add_details(a, b) do
    Map.merge(additive_details(a), additive_details(b), fn _, x, y -> x + y end)
  end

  @doc false
  def validate(usage) do
    if valid?(usage), do: :ok, else: {:error, :invalid_model_usage}
  end

  defp valid?(%__MODULE__{} = usage) do
    Enum.all?([usage.input_tokens, usage.output_tokens], &counter?/1) and
      valid_omission?(usage.payload_omitted) and
      is_map(usage.details) and
      (usage.accounting == nil or
         (accounting_valid?(usage.accounting) and available_values?(usage)))
  end

  defp valid?(_), do: false

  defp valid_omission?(marker) do
    ExAgent.Retention.Marker.validate!(marker)
    true
  rescue
    _ -> false
  end

  defp available_values?(usage) do
    details = additive_details(usage.details)

    Enum.all?(
      [
        {"input", usage.input_tokens},
        {"output", usage.output_tokens},
        {"cache_read", details["cached_tokens"]},
        {"cache_write", details["cache_creation_input_tokens"]},
        {"reasoning", details["reasoning_tokens"]}
      ],
      fn {key, value} ->
        usage.accounting["availability"][key] != "available" or
          (is_integer(value) and value >= 0)
      end
    )
  end

  defp counter?(nil), do: true
  defp counter?(n), do: is_integer(n) and n >= 0
  defp number?(nil), do: true
  defp number?(n), do: is_number(n) and n >= 0
  defp keys?(map, keys), do: is_map(map) and Enum.sort(Map.keys(map)) == Enum.sort(keys)

  defp accounting_valid?(a) do
    keys?(
      a,
      ~w(version source quality provider_presence input_semantics reasoning_semantics availability cost)
    ) and
      a["version"] == 1 and a["source"] in ~w(model req_llm aggregate legacy_snapshot) and
      a["quality"] in ~w(reported normalized mixed unknown) and
      a["provider_presence"] == "unknown" and
      a["input_semantics"] in ~w(inclusive exclusive_cache unknown) and
      a["reasoning_semantics"] in ~w(included_in_output separate unknown) and
      keys?(a["availability"], @dimensions) and
      Enum.all?(Map.values(a["availability"]), &(&1 in @availability)) and
      cost_valid?(a["cost"])
  end

  defp cost_valid?(cost) do
    keys?(cost, ~w(cents subtotal_cents source quality availability)) and
      cost["source"] in ~w(req_llm estimator aggregate mixed unknown) and
      cost["quality"] == "estimated" and
      cost["availability"] in @availability and number?(cost["cents"]) and
      number?(cost["subtotal_cents"]) and
      if cost["availability"] == "available",
        do: is_number(cost["cents"]) and cost["cents"] == cost["subtotal_cents"],
        else: cost["cents"] == nil
  end

  @doc false
  def to_map(usage) do
    usage = qualify(usage)
    if validate(usage) != :ok, do: raise(ArgumentError, "invalid usage accounting")

    map = %{
      "input_tokens" => usage.input_tokens,
      "output_tokens" => usage.output_tokens,
      "details" => usage.details,
      "accounting" => usage.accounting
    }

    if usage.payload_omitted,
      do: Map.put(map, "payload_omitted", usage.payload_omitted),
      else: map
  end

  @doc false
  def from_map!(map) when is_map(map) do
    usage = %__MODULE__{
      input_tokens: map["input_tokens"],
      output_tokens: map["output_tokens"],
      details: Map.get(map, "details", %{}),
      accounting: map["accounting"],
      payload_omitted: ExAgent.Retention.Marker.validate!(map["payload_omitted"])
    }

    usage =
      if usage.accounting == nil do
        a = marker(usage, "legacy_snapshot", "unknown")
        a = %{a | "availability" => Map.new(@dimensions, &{&1, "unavailable"})}
        %{usage | accounting: a}
      else
        usage
      end

    if validate(usage) != :ok, do: raise(ArgumentError, "invalid usage accounting")
    usage
  end
end
