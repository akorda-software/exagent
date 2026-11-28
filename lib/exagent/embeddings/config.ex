defmodule ExAgent.Embeddings.Config do
  @moduledoc false

  alias ExAgent.{CallTimeout, Options, RateLimiter, Retention}
  alias ExAgent.Models.ReqLLM.ModelSpec
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.UsageLimits.{Budget, Money}

  @label "Embeddings"
  @stock_label "Embeddings ReqLLM"
  @defaults [
    max_input_bytes: 1_048_576,
    max_output_bytes: 4_194_304,
    max_items: 64,
    timeout: 30_000,
    rate_limiter: nil,
    estimated_tokens: nil,
    spend_budget: nil,
    observability: nil,
    req_llm: []
  ]
  @controlled ~w(total_timeout telemetry max_retries retry_statuses return_usage query documents batch_size)a

  def new!(operation, model, opts) do
    price_key =
      if operation == :rerank, do: :price_per_search_unit_cents, else: :price_per_token_cents

    config = opts |> Options.validate!(@label, @defaults ++ [{price_key, nil}]) |> Map.new()

    for key <- [:max_input_bytes, :max_output_bytes] do
      Options.check!(Retention.limit?(config[key]), @label, key, "an integer from 1 to 67108864")
    end

    Options.check!(config.max_items in 1..1000, @label, :max_items, "an integer from 1 to 1000")

    Options.check!(
      is_integer(config.timeout) and config.timeout > 0,
      @label,
      :timeout,
      "positive"
    )

    CallTimeout.validate!(config.timeout)
    Budget.validate!(config.spend_budget, @label)

    token_quote = config.estimated_tokens
    rate = config[price_key]

    Options.check!(
      is_nil(config.rate_limiter) or RateLimiter.server?(config.rate_limiter),
      @label,
      :rate_limiter,
      "nil or a local rate limiter"
    )

    Options.check!(
      is_nil(token_quote) or (is_integer(token_quote) and token_quote > 0),
      @label,
      :estimated_tokens,
      "nil or a positive token reservation"
    )

    Options.check!(
      is_nil(rate) or (is_number(rate) and Money.adapter_amount?(Money.to_microcents(rate))),
      @label,
      price_key,
      "nil or a non-negative rate in cents within the adapter's signed 64-bit range"
    )

    Options.check!(
      config.observability in [nil, false] or is_struct(config.observability, OpenTelemetry),
      @label,
      :observability,
      "nil, false or an OpenTelemetry configuration"
    )

    case ModelSpec.resolve(model) do
      {:ok, resolved} ->
        req_llm = request_options!(operation, model, config.req_llm)
        Map.merge(config, %{operation: operation, model: resolved, req_llm: req_llm})

      {:error, _} ->
        Options.invalid!(@label, :model, "a valid ReqLLM model")
    end
  end

  defp request_options!(operation, model, opts) do
    %{schema: schema} = stock_schema(operation)
    allowed = Enum.uniq((Keyword.keys(schema) -- @controlled) ++ common_options())
    opts = Options.validate!(opts, @stock_label, allowed)

    opts =
      case model do
        {_, _, defaults} ->
          defaults |> Options.validate!(@stock_label, allowed) |> Keyword.merge(opts)

        _ ->
          opts
      end

    # Inputs belong to the operation arguments. Validate the caller's stock
    # options on the same schema without passing the schema's defaults to ReqLLM.
    schema = Keyword.drop(schema, [:query, :documents])

    case NimbleOptions.validate(Keyword.take(opts, Keyword.keys(schema)), schema) do
      {:ok, _} -> :ok
      {:error, %{key: key}} -> Options.invalid!(@stock_label, key, "a valid stock option")
    end

    for key <- [:api_key, :base_url], Keyword.has_key?(opts, key) do
      value = opts[key]

      Options.check!(
        is_binary(value) and value != "" and String.valid?(value),
        @stock_label,
        key,
        "nonempty UTF-8"
      )
    end

    if Keyword.has_key?(opts, :receive_timeout) do
      value = opts[:receive_timeout]
      Options.check!(is_integer(value) and value > 0, @stock_label, :receive_timeout, "positive")
      CallTimeout.validate!(value)
    end

    if Keyword.has_key?(opts, :on_unsupported) do
      Options.check!(
        opts[:on_unsupported] in [:warn, :error, :ignore],
        @stock_label,
        :on_unsupported,
        ":warn, :error or :ignore"
      )
    end

    http = options_list!(opts[:req_http_options] || [], :req_http_options)
    provider = opts[:provider_options] || []

    Options.check!(
      (is_map(provider) and not is_struct(provider)) or unique_keyword?(provider),
      @stock_label,
      :provider_options,
      "a map or a keyword list with unique keys"
    )

    opts
    |> Keyword.put(
      :req_http_options,
      Keyword.merge(http, retry: false, max_retries: 0, redirect: false)
    )
    |> Keyword.put(:telemetry, payloads: :none)
    |> Keyword.put_new(:on_unsupported, :error)
    |> then(fn opts ->
      if operation == :rerank, do: Keyword.put(opts, :max_retries, 0), else: opts
    end)
  end

  defp options_list!(value, key) do
    opts = if is_map(value) and not is_struct(value), do: Map.to_list(value), else: value

    Options.check!(
      unique_keyword?(opts),
      @stock_label,
      key,
      "a map or a keyword list with unique atom keys"
    )

    opts
  end

  defp unique_keyword?(opts),
    do: Keyword.keyword?(opts) and Keyword.keys(opts) == Enum.uniq(Keyword.keys(opts))

  defp common_options, do: [:api_key, :base_url, :on_unsupported]
  defp stock_schema(:embed), do: ReqLLM.Embedding.schema()
  defp stock_schema(:rerank), do: ReqLLM.Rerank.schema()
end
