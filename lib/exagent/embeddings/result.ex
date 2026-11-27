defmodule ExAgent.Embeddings.Embedding do
  @moduledoc stability: :candidate
  @moduledoc """
  One vector per input, in input order, and the request's qualified usage.
  The numeric format uses lists of numbers. A provider returning Base64
  supplies its encoded strings.

  **Stability — Candidate.**
  """
  @enforce_keys [:vectors, :usage]
  defstruct @enforce_keys

  @type vector :: [number()] | String.t()
  @type t :: %__MODULE__{vectors: [vector()], usage: ExAgent.Message.Usage.t()}
end

defmodule ExAgent.Embeddings.Reranking do
  @moduledoc stability: :candidate
  @moduledoc """
  Reranked results in descending relevance and the request's qualified usage.
  Each index is a zero-based position in the supplied documents.

  **Stability — Candidate.**
  """
  @enforce_keys [:results, :usage]
  defstruct @enforce_keys

  @type item :: %{index: non_neg_integer(), relevance_score: float()}
  @type t :: %__MODULE__{results: [item()], usage: ExAgent.Message.Usage.t()}
end

defmodule ExAgent.Embeddings.Error do
  @moduledoc stability: :candidate
  @moduledoc """
  A bounded failure from an embedding or rerank operation.
  `:result_unconfirmed` means the request may have reached the provider.
  `:quota_admission_unconfirmed` means no provider operation was dispatched.
  `:status` holds the HTTP status when available. Usage records any evidence
  retained even when the operation fails or the result exceeds its bound.

  **Stability — Candidate.**
  """
  @enforce_keys [:operation, :reason, :usage]
  defstruct @enforce_keys ++ [:status]

  @type reason ::
          :invalid_input
          | :input_limit
          | :output_limit
          | :invalid_response
          | :provider_rejected
          | :unsupported_model
          | :invalid_provider_options
          | :result_unconfirmed
          | :cancelled
          | :rate_limiter_unavailable
          | {:rate_limiter_migration_required, pos_integer()}
          | :quota_admission_unconfirmed
          | :token_estimate_required
          | {:accounting_unavailable, String.t(), :normalized_only}
          | ExAgent.UsageLimits.Budget.admission_error()
          | {:rate_limited, ExAgent.RateLimiter.key(), non_neg_integer() | atom()}

  @type t :: %__MODULE__{
          operation: ExAgent.Embeddings.operation(),
          reason: reason(),
          usage: ExAgent.Message.Usage.t(),
          status: pos_integer() | nil
        }
end

defmodule ExAgent.Embeddings.Result do
  @moduledoc false

  alias ExAgent.Embeddings.{Embedding, Reranking}
  alias ExAgent.Message.Usage
  alias ExAgent.{Retention, UsageCoverage}
  alias ExAgent.UsageLimits.Money

  @search_units "rerank_search_units"

  def project(%{operation: :embed} = config, %{embedding: value, usage: public}, input) do
    usage = embedding_usage(public, config.price_per_token_cents)
    vectors = if is_binary(input.text), do: [value], else: value

    with :ok <- size(vectors, config.max_output_bytes),
         true <- is_list(vectors) and length(vectors) == input.count,
         true <- valid_vectors?(vectors) do
      {:ok, %Embedding{vectors: Retention.detach_slices(vectors), usage: usage}}
    else
      {:error, reason} -> {:error, reason, usage}
      false -> {:error, :invalid_response, usage}
    end
  end

  def project(%{operation: :rerank} = config, %ReqLLM.RerankResponse{} = response, input) do
    usage = rerank_usage(response.meta, config.price_per_search_unit_cents)

    with {:ok, results} <- ranks(response.results, input.count),
         :ok <- size(results, config.max_output_bytes) do
      {:ok, %Reranking{results: results, usage: usage}}
    else
      {:error, reason} -> {:error, reason, usage}
    end
  end

  def project(config, _, _), do: {:error, :invalid_response, unknown(config.operation)}

  def unknown(:embed), do: embedding_usage(nil, nil)
  def unknown(:rerank), do: rerank_usage(nil, nil)

  defp size(value, max) do
    if Retention.bytes(value) <= max, do: :ok, else: {:error, :output_limit}
  end

  defp valid_vectors?([first | _] = vectors) when is_list(first) and first != [] do
    dimension = length(first)

    Enum.all?(vectors, fn vector ->
      is_list(vector) and length(vector) == dimension and Enum.all?(vector, &is_number/1)
    end)
  end

  defp valid_vectors?([first | _] = vectors) when is_binary(first) do
    Enum.all?(vectors, fn
      vector when is_binary(vector) and vector != "" ->
        match?({:ok, _}, Base.decode64(vector, padding: false))

      _ ->
        false
    end)
  end

  defp valid_vectors?(_), do: false

  defp ranks(items, count) when is_list(items) and length(items) <= count do
    Enum.reduce_while(items, {[], MapSet.new()}, fn
      %{index: index, relevance_score: score}, {ranks, seen}
      when is_integer(index) and index >= 0 and index < count and is_float(score) ->
        if MapSet.member?(seen, index) do
          {:halt, {:error, :invalid_response}}
        else
          rank = %{index: index, relevance_score: score}
          {:cont, {[rank | ranks], MapSet.put(seen, index)}}
        end

      _, _ ->
        {:halt, {:error, :invalid_response}}
    end)
    |> case do
      {ranks, %MapSet{}} -> {:ok, Enum.reverse(ranks)}
      error -> error
    end
  end

  defp ranks(_, _), do: {:error, :invalid_response}

  defp embedding_usage(public, rate) do
    flags = value(public, :usage_reported)
    input = evidenced(value(public, :input_tokens) || value(public, :input), value(flags, :input))
    output = value(public, :output_tokens) || value(public, :output)

    # ReqLLM 1.31 marks output as present for embedding pricing even when
    # the response omitted it. Its default zero is indistinguishable here.
    usage =
      Usage.normalized(%{
        input: input,
        output:
          if(is_integer(output) and output > 0, do: evidenced(output, value(flags, :output))),
        cached_tokens: evidenced(value(public, :cached_tokens), value(flags, :cache_read)),
        cache_creation_tokens:
          evidenced(value(public, :cache_creation_tokens), value(flags, :cache_write)),
        input_includes_cached: value(public, :input_includes_cached)
      })

    reported_cost = value(value(public, :provider_cost), :cost)
    complete? = is_integer(input) or is_number(reported_cost)

    # Stock rounds estimates in USD to six decimals, so a tiny metered
    # request can display as zero. Accept zero only as an explicit charge.
    priced =
      if is_number(rate) and is_integer(input) do
        Usage.with_estimated_cost(usage, Money.price_cents(input, rate))
      else
        stock_price(usage, public, complete?, reported_cost == 0)
      end

    qualified(priced)
  end

  defp rerank_usage(meta, rate) do
    tokens = value(meta, :tokens)
    billed = value(meta, :billed_units)
    search_units = count(value(billed, :search_units))

    usage =
      Usage.normalized(%{
        input: count(value(tokens, :input_tokens)) || count(value(billed, :input_tokens)),
        output: count(value(tokens, :output_tokens)) || count(value(billed, :output_tokens)),
        cached_tokens: count(value(meta, :cached_tokens))
      })

    measurement =
      if is_integer(search_units),
        do: %{"value" => search_units, "availability" => "available", "quality" => "normalized"},
        else: Usage.unavailable_unit()

    usage = %{usage | units: %{@search_units => measurement}}

    priced =
      if is_number(rate) and is_integer(search_units) do
        Usage.with_estimated_cost(usage, Money.price_cents(search_units, rate))
      else
        # The merged rerank metadata has no provenance for a stock zero price.
        stock_price(usage, meta, Usage.complete?(usage) and is_nil(search_units), false)
      end

    qualified(priced)
  end

  defp stock_price(usage, public, complete?, accept_zero?) do
    currency = value(value(public, :cost), :currency)
    usd = value(public, :total_cost) || value(value(public, :cost), :total)

    if currency in [nil, "USD"] and is_number(usd) and usd >= 0 and usd <= 1.0e12 and
         (usd > 0 or accept_zero?) do
      Usage.with_cost(usage, usd * 100, "req_llm", complete?)
    else
      usage
    end
  end

  defp qualified(usage), do: UsageCoverage.project(usage).usage

  defp evidenced(value, true), do: count(value)
  defp evidenced(value, nil) when is_integer(value) and value > 0, do: count(value)
  defp evidenced(_, _), do: nil

  defp count(value) when is_integer(value) and value >= 0 do
    if value <= Retention.max_measurement(), do: value
  end

  defp count(_), do: nil

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp value(_, _), do: nil
end
