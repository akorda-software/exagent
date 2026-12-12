defmodule ExAgent.Message.Usage do
  @moduledoc stability: :stable
  @moduledoc candidate_fields: [:units]
  @moduledoc """
  Qualified metrics for a response or aggregate. `accounting` is a versioned,
  string-keyed JSON map, separate from additive token details. Reported means
  reported to the host by the Model contract, not audited provider presence.
  Cost is always an estimate in cents, never an invoice.
  If a sum would overflow floating-point arithmetic, it is accumulated
  in whole cents, rounding a fractional residue up.

  **Stability — Stable.**

  `payload_omitted` marks bounded postdecode omission of oversized details or
  dimensions. Retained metric availability remains explicit; omitted values
  are not zero. The marker is versioned independently of accounting v1.

  An adapter with plain counts can set `accounting: nil` and use `nil` for
  any unreported count. `ExAgent.Message.new_response/2` qualifies those
  counts as reported. Supply a complete version 1 map to describe normalized
  or partial usage. See [the usage example](models-and-limits.md#qualify-usage-in-an-adapter).

  The optional accounting key `"service_tier"` carries the provider's
  returned tier as a short label. An aggregate keeps the label when its
  component reports all have the same tier.

  The candidate `units` field optionally describes non-token measurements. It accepts only
  `"audio_input_milliseconds"`, `"audio_output_milliseconds"`,
  `"input_characters"`, `"output_images"`, `"output_pages"` and
  `"rerank_search_units"`. Each entry
  has the string keys `"value"` (a non-negative integer or nil),
  `"availability"` and `"quality"`. Values with coverage `"available"`
  or `"partial"` carry a count with quality `"measured"`, `"reported"`,
  `"normalized"` or `"mixed"`. An `"unavailable"` value is nil with
  `"unknown"` quality. An omitted unit makes no claim and is neutral when
  combining reports. Cost and token limits continue to use their own evidence.
  """
  alias ExAgent.UsageLimits.Money

  @derive [Jason.Encoder]
  @enforce_keys [:input_tokens, :output_tokens]
  defstruct [
    :input_tokens,
    :output_tokens,
    :accounting,
    :payload_omitted,
    details: %{},
    units: %{}
  ]

  @typedoc stability: :candidate
  @type unit :: %{
          required(String.t()) => non_neg_integer() | String.t() | nil
        }

  @type t :: %__MODULE__{
          input_tokens: non_neg_integer() | nil,
          output_tokens: non_neg_integer() | nil,
          accounting: map() | nil,
          details: map(),
          units: %{optional(String.t()) => unit()}
        }

  @dimensions ~w(input output cache_read cache_write reasoning)
  @availability ~w(available unavailable partial)
  @units ~w(audio_input_milliseconds audio_output_milliseconds input_characters output_images
            output_pages rerank_search_units)
  @unit_qualities ~w(measured reported normalized mixed)
  # A single priority order for raw reports, cumulative updates and ratios.
  @additive_details Map.new(
                      [
                        [:total_tokens],
                        [:cached_tokens, :cache_read_input_tokens, :cached_input],
                        [:cache_creation_input_tokens, :cache_creation_tokens, :cache_creation],
                        [:reasoning_tokens, :reasoning]
                      ],
                      fn [first | _] = keys ->
                        {Atom.to_string(first), Enum.flat_map(keys, &[Atom.to_string(&1), &1])}
                      end
                    )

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

    cents =
      if currency == "USD" and is_number(total) and total >= 0, do: Money.usd_to_cents(total)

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

  @doc stability: :candidate
  @doc """
  Return the fraction of input tokens read from cache using the reported
  input semantics. Inclusive input already counts cache traffic. For
  exclusive input, add the cache read and any reported creation count to
  the denominator. The read count can use the normalized `"cached_tokens"`
  key. Input, cache reads and any cache creation count used in the
  denominator must be marked `"available"`. Incomplete measurements
  and invalid ratios return `:unknown`.
  """
  @spec cache_hit_ratio(t()) :: {:ok, float()} | :unknown
  def cache_hit_ratio(%__MODULE__{
        input_tokens: input,
        details: details,
        accounting: %{
          "input_semantics" => semantics,
          "availability" => %{"input" => "available", "cache_read" => "available"} = availability
        }
      })
      when is_map(details) and is_number(input) and input >= 0 do
    read = first_detail(details, @additive_details["cached_tokens"])
    creation = first_detail(details, @additive_details["cache_creation_input_tokens"])

    with true <- is_number(read) and read >= 0,
         true <- is_nil(creation) or (is_number(creation) and creation >= 0),
         total when is_number(total) and total > 0 and read <= total <-
           cache_input_total(semantics, input, read, creation, availability["cache_write"]) do
      {:ok, read / total}
    else
      _ -> :unknown
    end
  rescue
    ArithmeticError -> :unknown
  end

  def cache_hit_ratio(%__MODULE__{}), do: :unknown

  defp cache_input_total("inclusive", input, _read, _creation, _availability), do: input

  defp cache_input_total("exclusive_cache", input, read, creation, availability)
       when is_nil(creation) or availability == "available",
       do: input + read + (creation || 0)

  defp cache_input_total(_, _, _, _, _), do: nil

  @doc false
  def for_export(%__MODULE__{} = usage) do
    %__MODULE__{
      input_tokens: usage.input_tokens,
      output_tokens: usage.output_tokens,
      details: canonical_details(usage),
      accounting: usage.accounting,
      payload_omitted: usage.payload_omitted,
      units: usage.units
    }
  end

  @doc false
  # Token measurements of one request: only the dimensions whose availability
  # is "available". A dimension that was not reported is absent, never zero.
  def available_measurements(usage), do: measurements(usage, ["available"])

  @doc false
  # An attempt can retain the last known subtotal even without a terminal report.
  def known_measurements(usage), do: measurements(usage, ["available", "partial"])

  defp measurements(%__MODULE__{} = usage, coverage) do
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
      availability[dimension] in coverage and is_integer(value) and value >= 0
    end)
    |> Map.new(fn {key, _, value} -> {key, value} end)
  end

  defp measurements(_, _), do: %{}

  defp detail_value(details, key) when is_map_key(@additive_details, key),
    do: first_detail(details, @additive_details[key])

  defp detail_value(details, key) do
    Map.get_lazy(details, key, fn ->
      Enum.find_value(details, fn {k, v} ->
        if is_atom(k) and Atom.to_string(k) == key, do: v
      end)
    end)
  end

  defp additive_details(details) do
    for {key, aliases} <- @additive_details,
        value = first_detail(details, aliases),
        is_integer(value) and value >= 0,
        into: %{},
        do: {key, value}
  end

  defp first_detail(_, []), do: nil

  defp first_detail(details, [key | rest]) do
    case Map.get(details, key) do
      nil -> first_detail(details, rest)
      value -> value
    end
  end

  defp available(n) when is_integer(n) and n >= 0, do: "available"
  defp available(_), do: "unavailable"

  @doc stability: :candidate
  @doc """
  Attach a host price in cents. Pass a number for a complete estimate or
  `{:partial, cents}` for a known subtotal. Use zero only when it is known.
  Passing `nil` as usage starts a report with no token measurements.
  """
  @spec with_estimated_cost(t() | nil, number() | {:partial, number()}) :: t()
  def with_estimated_cost(usage, cents) when is_number(cents) and cents >= 0,
    do: with_cost(usage, cents, "estimator")

  def with_estimated_cost(usage, {:partial, cents}) when is_number(cents) and cents >= 0,
    do: with_cost(usage, cents, "estimator", false)

  def with_estimated_cost(_, _),
    do: raise(ArgumentError, "expected a non-negative price in cents")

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

  @doc false
  def with_unpriced_cost(usage, source) do
    usage = with_cost(usage, nil, source)
    put_in(usage.accounting["cost"]["availability"], "partial")
  end

  @doc stability: :candidate
  @doc """
  Return the provider's service tier for this report, or nil when unknown.
  An aggregate returns a tier when all component reports agree.
  """
  @spec service_tier(t() | nil) :: String.t() | nil
  def service_tier(%__MODULE__{accounting: %{"service_tier" => tier}}), do: tier
  def service_tier(_), do: nil

  @doc false
  def with_service_tier(usage, nil), do: usage

  def with_service_tier(usage, tier) do
    usage = qualify(usage)
    put_in(usage.accounting["service_tier"], tier)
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

    is_integer(input) and input >= 0 and is_integer(output) and output >= 0 and
      Enum.all?(~w(input output), &(availability[&1] in ~w(available partial)))
  end

  @doc false
  # Cumulative streaming reports can replace an earlier count or omit it.
  # An omitted count keeps the earlier subtotal with partial coverage.
  def preserve_reported(previous, nil), do: previous
  def preserve_reported(nil, usage), do: usage

  def preserve_reported(previous, usage) do
    usage
    |> qualify()
    |> carry_count(previous, :input_tokens, "input")
    |> carry_count(previous, :output_tokens, "output")
    |> with_service_tier(service_tier(usage) || service_tier(previous))
    |> Map.replace!(:details, snapshot_details(previous.details, usage.details))
    |> Map.replace!(:units, carry_units(previous.units, usage.units))
  end

  defp carry_units(previous, latest) do
    previous
    |> Map.new(fn {name, measurement} -> {name, partial_unit(measurement)} end)
    |> Map.merge(latest, fn
      _, previous, %{"availability" => "unavailable"} -> previous
      _, _, latest -> latest
    end)
  end

  defp carry_count(usage, previous, field, dimension) do
    count = Map.fetch!(previous, field)

    if is_nil(Map.fetch!(usage, field)) and is_integer(count) do
      coverage =
        if previous.accounting["availability"][dimension] in ~w(available partial),
          do: "partial",
          else: "unavailable"

      usage = put_in(usage.accounting["availability"][dimension], coverage)
      Map.replace!(usage, field, count)
    else
      usage
    end
  end

  # Resolve aliases before merging. Otherwise an older canonical key can
  # shadow a newer spelling, or an atom and a string can collide on export.
  defp snapshot_details(a, b), do: merge_details(snapshot_counts(a), snapshot_counts(b))

  defp snapshot_counts(details) when map_size(details) == 0, do: details

  defp snapshot_counts(details) do
    for {key, [_ | aliases] = keys} <- @additive_details,
        Enum.any?(aliases, &is_map_key(details, &1)),
        n = first_detail(details, keys),
        is_integer(n) and n >= 0,
        reduce: details do
      acc ->
        # Nested provider metadata may share the name of a counter.
        obsolete = Enum.filter(aliases, &counter?(Map.get(details, &1)))
        acc |> Map.drop(obsolete) |> Map.put(key, n)
    end
  end

  defp merge_details(a, b),
    do:
      Map.merge(a, b, fn _, x, y ->
        if is_map(x) and is_map(y), do: merge_details(x, y), else: y
      end)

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

    %{
      usage
      | accounting: %{usage.accounting | "availability" => availability, "cost" => cost},
        units: Map.new(usage.units, fn {name, unit} -> {name, partial_unit(unit)} end)
    }
  end

  defp partial_unit(%{"availability" => "available"} = unit),
    do: %{unit | "availability" => "partial"}

  defp partial_unit(unit), do: unit

  @doc false
  def unavailable_unit,
    do: %{"value" => nil, "availability" => "unavailable", "quality" => "unknown"}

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

    subtotal =
      case {a["cost"]["subtotal_cents"], b["cost"]["subtotal_cents"]} do
        {nil, nil} -> nil
        {x, y} -> Money.add_cents(x || 0, y || 0)
      end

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
      units: Map.merge(left.units, right.units, fn _, a, b -> add_unit(a, b) end),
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
    |> with_service_tier(same(service_tier(left), service_tier(right), nil))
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

  defp add_unit(a, b) do
    quality =
      case {a["quality"], b["quality"]} do
        {"unknown", quality} -> quality
        {quality, "unknown"} -> quality
        {left, right} -> same(left, right, "mixed")
      end

    %{
      "value" => add_number(a["value"], b["value"]),
      "availability" => coverage(a["availability"], b["availability"]),
      "quality" => quality
    }
  end

  @doc false
  def validate(usage) do
    if invalid_field(usage), do: {:error, :invalid_model_usage}, else: :ok
  end

  @doc false
  def validate!(nil, _label), do: :ok

  def validate!(usage, label) do
    case invalid_field(usage) do
      nil ->
        :ok

      {field, expected} ->
        raise ArgumentError, "invalid #{label} option :#{field}: expected #{expected}"
    end
  end

  defp invalid_field(
         %__MODULE__{
           input_tokens: _,
           output_tokens: _,
           details: _,
           units: _,
           accounting: _,
           payload_omitted: _
         } = usage
       )
       when map_size(usage) == map_size(%__MODULE__{input_tokens: nil, output_tokens: nil}) do
    cond do
      not counter?(usage.input_tokens) ->
        {"usage.input_tokens", "nil or a non-negative integer"}

      not counter?(usage.output_tokens) ->
        {"usage.output_tokens", "nil or a non-negative integer"}

      not valid_omission?(usage.payload_omitted) ->
        {"usage.payload_omitted", "a valid omission marker"}

      not is_map(usage.details) or is_struct(usage.details) ->
        {"usage.details", "a plain map"}

      not valid_units?(usage.units) ->
        {"usage.units", "measurements for the documented non-token units"}

      is_nil(usage.accounting) ->
        nil

      true ->
        invalid_accounting(usage.accounting) || invalid_measurement(usage)
    end
  end

  defp invalid_field(_), do: {"usage", "nil or a Message.Usage struct"}

  defp valid_units?(units)
       when is_map(units) and not is_struct(units) and map_size(units) <= length(@units),
       do: Enum.all?(units, fn {name, unit} -> name in @units and valid_unit?(unit) end)

  defp valid_units?(_), do: false

  defp valid_unit?(unit)
       when unit == %{"value" => nil, "availability" => "unavailable", "quality" => "unknown"},
       do: true

  defp valid_unit?(%{"value" => n, "availability" => availability, "quality" => quality} = unit),
    do:
      map_size(unit) == 3 and is_integer(n) and n >= 0 and
        availability in ~w(available partial) and quality in @unit_qualities

  defp valid_unit?(_), do: false

  defp valid_omission?(marker) do
    ExAgent.Retention.Marker.validate!(marker)
    true
  rescue
    _ -> false
  end

  defp invalid_measurement(usage) do
    details = additive_details(usage.details)

    Enum.find_value(
      [
        {"input", usage.input_tokens},
        {"output", usage.output_tokens},
        {"cache_read", details["cached_tokens"]},
        {"cache_write", details["cache_creation_input_tokens"]},
        {"reasoning", details["reasoning_tokens"]}
      ],
      fn {key, value} ->
        if usage.accounting["availability"][key] == "available" and is_nil(value) do
          {"usage.accounting.availability.#{key}",
           "a non-negative count for an available dimension"}
        end
      end
    )
  end

  defp counter?(nil), do: true
  defp counter?(n), do: is_integer(n) and n >= 0

  @doc false
  def service_tier?(value) when is_binary(value) and byte_size(value) in 1..32,
    do: value =~ ~r/\A[A-Za-z0-9_-]+\z/

  def service_tier?(_), do: false

  defp number?(nil), do: true
  defp number?(n), do: is_number(n) and n >= 0

  defp invalid_accounting(accounting) when is_map(accounting) and not is_struct(accounting) do
    tier? = Map.has_key?(accounting, "service_tier")

    cond do
      accounting["version"] != 1 ->
        {"usage.accounting.version", "1"}

      accounting["source"] not in ~w(model req_llm aggregate legacy_snapshot) ->
        {"usage.accounting.source", "model, req_llm, aggregate or legacy_snapshot"}

      accounting["quality"] not in ~w(reported normalized mixed unknown) ->
        {"usage.accounting.quality", "reported, normalized, mixed or unknown"}

      accounting["provider_presence"] != "unknown" ->
        {"usage.accounting.provider_presence", "unknown"}

      accounting["input_semantics"] not in ~w(inclusive exclusive_cache unknown) ->
        {"usage.accounting.input_semantics", "inclusive, exclusive_cache or unknown"}

      accounting["reasoning_semantics"] not in ~w(included_in_output separate unknown) ->
        {"usage.accounting.reasoning_semantics", "included_in_output, separate or unknown"}

      tier? and not service_tier?(accounting["service_tier"]) ->
        {"usage.accounting.service_tier",
         "a 1..32-byte tier label (letters, digits, underscores or hyphens)"}

      true ->
        fields = if tier?, do: 9, else: 8

        invalid_availability(accounting["availability"]) || invalid_cost(accounting["cost"]) ||
          extra_fields(accounting, fields, "usage.accounting")
    end
  end

  defp invalid_accounting(_), do: {"usage.accounting", "nil or a version 1 map with string keys"}

  defp invalid_availability(availability)
       when is_map(availability) and not is_struct(availability) do
    case Enum.find(@dimensions, &(availability[&1] not in @availability)) do
      nil -> extra_fields(availability, length(@dimensions), "usage.accounting.availability")
      key -> {"usage.accounting.availability.#{key}", "available, unavailable or partial"}
    end
  end

  defp invalid_availability(_),
    do: {"usage.accounting.availability", "a map of all five dimensions"}

  defp invalid_cost(cost) when is_map(cost) and not is_struct(cost) do
    cents = cost["cents"]
    subtotal = cost["subtotal_cents"]
    availability = cost["availability"]

    cond do
      cost["source"] not in ~w(req_llm estimator aggregate mixed unknown) ->
        {"usage.accounting.cost.source", "req_llm, estimator, aggregate, mixed or unknown"}

      cost["quality"] != "estimated" ->
        {"usage.accounting.cost.quality", "estimated"}

      availability not in @availability ->
        {"usage.accounting.cost.availability", "available, unavailable or partial"}

      not Map.has_key?(cost, "cents") or not number?(cents) ->
        {"usage.accounting.cost.cents", "nil or a non-negative number"}

      not Map.has_key?(cost, "subtotal_cents") or not number?(subtotal) ->
        {"usage.accounting.cost.subtotal_cents", "nil or a non-negative number"}

      availability == "available" and (is_nil(cents) or cents != subtotal) ->
        {"usage.accounting.cost.cents", "a number equal to subtotal_cents for available cost"}

      availability != "available" and not is_nil(cents) ->
        {"usage.accounting.cost.cents", "nil when the full cost is unavailable"}

      true ->
        extra_fields(cost, 5, "usage.accounting.cost")
    end
  end

  defp invalid_cost(_), do: {"usage.accounting.cost", "a map of estimated cost and coverage"}

  defp extra_fields(map, size, field),
    do: if(map_size(map) != size, do: {field, "only the documented string keys"})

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

    map = if map_size(usage.units) > 0, do: Map.put(map, "units", usage.units), else: map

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
      units: Map.get(map, "units", %{}),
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
