defmodule ExAgent.UsageLimits do
  @moduledoc stability: :stable
  @moduledoc candidate_variants: [:per_call_limits, :shared_spend_budget_errors]
  @moduledoc """
  Execution-tree safety net: each run's limits also constrain its framework
  descendants. The runtime serializes admission across the tree and uses
  these functions to check limits. Token and cost thresholds are checked
  again just before dispatch. A request that stops at this check still counts
  as admitted. The thresholds are retrospective, so already dispatched
  requests can exceed them.

  **Stability — Stable.**

  Set limits on the agent or pass `usage_limits:` to a direct run, stream,
  resume or Server turn. The lowest threshold applies for each dimension.
  If any of the applicable policies uses `:strict` accounting, the run uses
  `:strict`. A new `%UsageLimits{}` defaults to `:strict`, even if it sets only
  a request or tool threshold. Pass `accounting: :estimated` explicitly when
  tightening an estimated policy. Resuming retains the saved limits too.

  Any `nil` threshold is unchecked. When a limit is exceeded the run terminates with
  a `RunError` with reason `{:usage_limit_exceeded, dimension, value}`. Dimensions
  are `:requests`, `:total_tokens`, `:input_tokens`, `:output_tokens`,
  `:tool_calls` and `:budget_cents`.

  * `request_limit` / `total_tokens_limit` / `input_tokens_limit` /
    `output_tokens_limit` — checked before each model request.
  * `tool_calls_limit` — checked before a batch of tool calls is executed
    (pydanticAI semantics: if the model returned parallel calls that would
    exceed the limit, none run).
  * `max_budget_cents` — checked before each model request against an estimated
    cost (see `ExAgent.CostGuard`). An explicit `:estimate_cost` callback takes
    precedence over a qualified public upstream estimate; unknown/error never
    silently falls back. Candidate shared `:spend_budget` admission uses the same
    cents and limit reason, with `{:retry_after_ms, wait}` as its evidence.
    A cumulative stream update needs a fresh input or output measurement
    to trigger the estimator. An unavailable placeholder preserves the last
    priced subtotal. A reported zero is a measurement.

  `accounting: :strict` (default) requires sufficient Model-reported metrics for
  enabled thresholds. A declared normalized-only contract rejects before IO;
  unknown contracts are checked against actual reports before later effects.
  Ordinary runs check the reserved batch against accumulated usage again after
  resolving permissions for each tool. Strict accounting can block a waiting
  tool while another request's usage is unavailable. Work already dispatched
  can still finish. A successful fallback after a dispatched failure without
  usage may leave a strict token or cost limit without the coverage it requires.
  `accounting: :estimated` opts into available subtotals and may continue without
  metrics/pricing, but metric limits require a finite request_limit in this scope
  or an ancestor. The recorded subtotal also applies before preparing successor
  steps in Composition and Flow. Host-only limits require no accounting. A child's
  policy cannot weaken its ancestors. In-flight operations can exceed
  retrospective thresholds.

  ## Example

  Here `model` is an explicitly configured `ExAgent.Models.ReqLLM` instance;
  normalized metrics require opt-in estimated thresholds and a finite request bound.

      alias ExAgent.{CostGuard, UsageLimits}

      agent =
        ExAgent.new(
          model: model,
          usage_limits: %UsageLimits{
            accounting: :estimated,
            request_limit: 5,
            total_tokens_limit: 2000,
            tool_calls_limit: 10,
            max_budget_cents: 25
          }
        )

      pricing = CostGuard.estimator(%{input_per_1k_cents: 250, output_per_1k_cents: 1000})
      ExAgent.run(agent, "research this", estimate_cost: pricing)
  """

  @enforce_keys []
  defstruct request_limit: nil,
            total_tokens_limit: nil,
            input_tokens_limit: nil,
            output_tokens_limit: nil,
            tool_calls_limit: nil,
            max_budget_cents: nil,
            accounting: :strict

  @type t :: %__MODULE__{
          request_limit: non_neg_integer() | nil,
          total_tokens_limit: non_neg_integer() | nil,
          input_tokens_limit: non_neg_integer() | nil,
          output_tokens_limit: non_neg_integer() | nil,
          tool_calls_limit: non_neg_integer() | nil,
          max_budget_cents: number() | nil,
          accounting: :strict | :estimated
        }

  @doc """
  Validate a complete limits struct or `nil`. Counters must be nonnegative
  integers, and a monetary threshold must be a nonnegative number. A struct
  with missing or extra fields returns `{:error, :invalid_usage_limits}`.
  """
  def validate(nil), do: :ok

  def validate(%__MODULE__{} = limits) when map_size(limits) == map_size(%__MODULE__{}) do
    if Enum.all?(Map.keys(%__MODULE__{}), &Map.has_key?(limits, &1)),
      do: validate_fields(limits),
      else: {:error, :invalid_usage_limits}
  end

  def validate(_), do: {:error, :invalid_usage_limits}

  @doc false
  def intersect(nil, limits), do: limits
  def intersect(limits, nil), do: limits

  def intersect(%__MODULE__{} = left, %__MODULE__{} = right) do
    Map.merge(left, right, fn
      :accounting, :estimated, :estimated -> :estimated
      :accounting, _, _ -> :strict
      _, nil, other -> other
      _, other, nil -> other
      _, a, b -> min(a, b)
    end)
  end

  defp validate_fields(limits) do
    counters = [
      :request_limit,
      :total_tokens_limit,
      :input_tokens_limit,
      :output_tokens_limit,
      :tool_calls_limit
    ]

    invalid =
      Enum.find(counters, fn field ->
        value = Map.fetch!(limits, field)
        not (is_nil(value) or (is_integer(value) and value >= 0))
      end)

    cond do
      limits.accounting not in [:strict, :estimated] ->
        {:error, {:invalid_usage_limit, :accounting}}

      invalid ->
        {:error, {:invalid_usage_limit, invalid}}

      not (is_nil(limits.max_budget_cents) or
               (is_number(limits.max_budget_cents) and limits.max_budget_cents >= 0)) ->
        {:error, {:invalid_usage_limit, :max_budget_cents}}

      true ->
        :ok
    end
  end

  @doc false
  def metric_limits?(limits), do: dimensions(limits) != []

  @doc false
  def dimensions(limits) do
    []
    |> then(fn dims ->
      if limits.input_tokens_limit != nil or limits.total_tokens_limit != nil,
        do: ["input" | dims],
        else: dims
    end)
    |> then(fn dims ->
      if limits.output_tokens_limit != nil or limits.total_tokens_limit != nil,
        do: ["output" | dims],
        else: dims
    end)
    |> then(fn dims -> if limits.max_budget_cents != nil, do: ["cost" | dims], else: dims end)
  end

  @doc false
  def check_accounting(%__MODULE__{accounting: :estimated}, _usage), do: :ok

  def check_accounting(limits, usage) do
    usage = ExAgent.Message.Usage.qualify(usage)
    a = usage.accounting

    Enum.reduce_while(dimensions(limits), :ok, fn dimension, :ok ->
      available =
        if dimension == "cost", do: a["cost"]["availability"], else: a["availability"][dimension]

      cond do
        a["quality"] != "reported" ->
          {:halt, {:error, {:accounting_unavailable, dimension, :unreported}}}

        dimension == "cost" and available != "available" ->
          {:halt, {:error, :cost_unknown}}

        available != "available" ->
          {:halt, {:error, {:accounting_unavailable, dimension, :missing}}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  @doc """
  Check accumulated usage and cost before admitting another model request.
  `request_count` counts requests already admitted (zero before the first).

  Pass the estimated cost so far in nonnegative cents, `{:partial, cents}`
  for a known subtotal, or `:unknown` or `nil` when no price is available.
  A numeric quote represents the full accumulated price. If only some of
  the usage was measured, pass the price of that portion as a partial quote.
  A strict monetary limit requires a full price. An estimated limit compares
  the subtotal to its threshold.
  Omitting the quote is equivalent to passing `nil`.

  Returns `:ok` or `{:error, reason}`. An exceeded monetary limit reports
  `{:usage_limit_exceeded, :budget_cents, cents}` with the numeric amount.
  An invalid quote returns `{:error, :invalid_cost_estimate}`.
  """
  @spec check_before_request(
          t(),
          ExAgent.Message.Usage.t(),
          non_neg_integer(),
          number() | {:partial, number()} | :unknown | nil
        ) ::
          :ok | {:error, term()}
  def check_before_request(%__MODULE__{} = limits, usage, request_count, quote \\ nil) do
    usage = ExAgent.Message.Usage.qualify(usage)

    total =
      if usage.input_tokens != nil or usage.output_tokens != nil,
        do: (usage.input_tokens || 0) + (usage.output_tokens || 0)

    with {:ok, cost_cents} <- budget_cost(quote, limits.accounting),
         :ok <-
           check_accounting(
             limits,
             ExAgent.Message.Usage.with_cost(usage, cost_cents, "estimator")
           ) do
      cond do
        limits.accounting == :strict and limits.max_budget_cents != nil and
            not is_number(cost_cents) ->
          {:error, :cost_unknown}

        exceeds?(limits.request_limit, request_count) ->
          {:error, {:usage_limit_exceeded, :requests, request_count}}

        exceeds?(limits.total_tokens_limit, total) ->
          {:error, {:usage_limit_exceeded, :total_tokens, total}}

        exceeds?(limits.input_tokens_limit, usage.input_tokens) ->
          {:error, {:usage_limit_exceeded, :input_tokens, usage.input_tokens}}

        exceeds?(limits.output_tokens_limit, usage.output_tokens) ->
          {:error, {:usage_limit_exceeded, :output_tokens, usage.output_tokens}}

        exceeds?(limits.max_budget_cents, cost_cents) ->
          {:error, {:usage_limit_exceeded, :budget_cents, cost_cents}}

        true ->
          :ok
      end
    end
  end

  defp budget_cost(quote, _) when quote in [nil, :unknown], do: {:ok, nil}
  defp budget_cost(cents, _) when is_number(cents) and cents >= 0, do: {:ok, cents}

  defp budget_cost({:partial, cents}, mode) when is_number(cents) and cents >= 0,
    do: {:ok, if(mode == :estimated, do: cents)}

  defp budget_cost(_, _), do: {:error, :invalid_cost_estimate}

  @doc false
  def check_ledger_request(%__MODULE__{} = limits, usage, request_count) do
    usage = ExAgent.Message.Usage.qualify(usage)

    cost =
      if limits.accounting == :estimated,
        do: get_in(usage.accounting, ["cost", "subtotal_cents"]),
        else: ExAgent.Message.Usage.estimated_cost(usage)

    check_before_request(limits, usage, request_count, cost)
  end

  @doc """
  Check the `tool_calls_limit` before executing a batch of `incoming` tool
  calls. Returns `:ok` or `{:error, {:usage_limit_exceeded, :tool_calls, n}}`.

  `executed` is the historical parameter name for admitted/reserved tool calls,
  not dispatched calls, successes or external effects. Following
  pydanticAI, if `executed + incoming` would exceed the limit, none of the
  incoming calls are executed.
  """
  @spec check_tool_calls(t(), non_neg_integer(), non_neg_integer()) ::
          :ok | {:error, {:usage_limit_exceeded, :tool_calls, non_neg_integer()}}
  def check_tool_calls(%__MODULE__{tool_calls_limit: nil}, _executed, _incoming), do: :ok

  def check_tool_calls(%__MODULE__{tool_calls_limit: limit}, executed, incoming) do
    total = executed + incoming

    if total > limit do
      {:error, {:usage_limit_exceeded, :tool_calls, total}}
    else
      :ok
    end
  end

  defp exceeds?(nil, _), do: false
  defp exceeds?(_, nil), do: false
  defp exceeds?(limit, value), do: value >= limit
end

defmodule ExAgent.CostGuard do
  @moduledoc stability: :stable
  @moduledoc """
  Helpers for turning token usage into an estimated cost, used together with
  the `max_budget_cents` field of `ExAgent.UsageLimits`.

  **Stability — Stable.**

  ExAgent does **not** ship a pricing table (model prices change constantly and
  vary by vendor). You bring the prices that matter to you as a map and
  `CostGuard.estimator/1` builds the pricing function you pass to
  `ExAgent.run/3` via the `:estimate_cost` option.

  ## Example

      pricing = ExAgent.CostGuard.estimator(%{
        input_per_1k_cents: 250,
        output_per_1k_cents: 1000
      })

      ExAgent.run(agent, "go", estimate_cost: pricing)
  """

  alias ExAgent.Message.Usage

  @type pricing :: %{
          optional(:input_per_1k_cents) => number() | nil,
          optional(:output_per_1k_cents) => number() | nil
        }

  @doc """
  Build a cost estimator from a pricing map.

  The map accepts only `:input_per_1k_cents` and `:output_per_1k_cents`.
  Omit a key or set it to `nil` for an unknown rate. An unrecognized key
  raises `ArgumentError` when the estimator is built.

  Prices are per **1000 tokens**, in **cents** (`250` means $2.50 per 1K,
  or $2500 per 1M tokens). Fractions are preserved rather than truncating every
  small request to zero. A number prices complete token counts in all used
  directions. Partial token counts or a missing rate for one used direction
  yield `{:partial, subtotal_cents}` when there is a priced portion.
  An explicit zero rate counts as priced. If either token count is missing
  or marked unavailable, or positive usage has no applicable rate, the
  result is `:unknown`. Two fully reported zero counts cost zero.
  If the calculation overflows, only a partial whole-cent subtotal is available.
  This is a flat input/output approximation, without cache discounts or adding
  reasoning subsets twice. Supply a model-aware callback for differentiated prices.
  """
  @spec estimator(pricing()) :: (Usage.t() -> float() | {:partial, float()} | :unknown)
  def estimator(pricing) when is_map(pricing) do
    unless Map.take(pricing, [:input_per_1k_cents, :output_per_1k_cents]) === pricing do
      raise ArgumentError, "pricing accepts only :input_per_1k_cents and :output_per_1k_cents"
    end

    in_per_1k = Map.get(pricing, :input_per_1k_cents)
    out_per_1k = Map.get(pricing, :output_per_1k_cents)

    for rate <- [in_per_1k, out_per_1k] do
      unless is_nil(rate) or (is_number(rate) and rate >= 0),
        do: raise(ArgumentError, "token prices must be nonnegative numbers")
    end

    fn %Usage{} = usage ->
      input = usage.input_tokens
      output = usage.output_tokens
      coverage = token_coverage(usage)

      cond do
        coverage == :unavailable ->
          :unknown

        input > 0 and in_per_1k == nil ->
          partial_price(output, out_per_1k)

        output > 0 and out_per_1k == nil ->
          partial_price(input, in_per_1k)

        true ->
          price(input, in_per_1k || 0, output, out_per_1k || 0, coverage)
      end
    end
  end

  # A fresh report needs no accounting map to check its two counts.
  defp token_coverage(%Usage{accounting: nil, input_tokens: input, output_tokens: output}) do
    if is_integer(input) and input >= 0 and is_integer(output) and output >= 0,
      do: :complete,
      else: :unavailable
  end

  defp token_coverage(usage) do
    cond do
      not Usage.priceable?(usage) -> :unavailable
      Usage.complete?(usage) -> :complete
      true -> :partial
    end
  end

  defp partial_price(tokens, rate) when tokens > 0 and is_number(rate),
    do: price(tokens, rate, 0, 0, :partial)

  defp partial_price(_, _), do: :unknown

  @max_float 1.7976931348623157e308

  defp price(input, input_rate, output, output_rate, coverage) do
    cents = (input * input_rate + output * output_rate) / 1_000
    if coverage == :partial, do: {:partial, cents}, else: cents
  rescue
    # Keep a subtotal for budget checks even if a product overflows.
    ArithmeticError ->
      subtotal = whole_cents(input, input_rate) + whole_cents(output, output_rate)
      {:partial, :erlang.float(min(subtotal, @max_float))}
  end

  defp whole_cents(tokens, rate) do
    {n, d} = if is_float(rate), do: Float.ratio(rate), else: {rate, 1}
    div(tokens * n, 1_000 * d)
  end

  @doc """
  Evaluate homogeneous or model-aware pricing. A valid quote returns
  `{:ok, cents}` or `{:ok, {:partial, cents}}`. An estimator can also return
  `:unknown` or an error.
  """
  def estimate(estimator, model, usage) do
    value =
      cond do
        is_function(estimator, 2) -> estimator.(model, usage)
        is_function(estimator, 1) -> estimator.(usage)
        true -> :unknown
      end

    case value do
      value when is_number(value) and value >= 0 -> {:ok, value}
      {:partial, cents} when is_number(cents) and cents >= 0 -> {:ok, {:partial, cents}}
      :unknown -> :unknown
      nil -> :unknown
      {:error, reason} -> {:error, {:cost_estimation_failed, reason}}
      _ -> {:error, :invalid_cost_estimate}
    end
  rescue
    error -> {:error, {:cost_estimation_failed, error}}
  catch
    kind, reason -> {:error, {:cost_estimation_failed, {kind, reason}}}
  end
end
