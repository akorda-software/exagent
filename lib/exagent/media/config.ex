defmodule ExAgent.Media.Config do
  @moduledoc false

  alias ExAgent.{CallTimeout, Options, RateLimiter}
  alias ExAgent.Models.ReqLLM.ModelSpec
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.UsageLimits.{Budget, Money}

  @defaults [
    max_input_bytes: 1_048_576,
    max_output_bytes: 4_194_304,
    max_items: 64,
    timeout: 30_000,
    rate_limiter: nil,
    spend_budget: nil,
    observability: nil,
    price_per_unit_cents: nil,
    estimated_tokens: nil,
    req_llm: []
  ]
  @label "Media"
  @controlled ~w(total_timeout max_retries retry telemetry stream partial_images source_image
                 source_image_media_type mask mask_media_type input_fidelity include_images
                 document_type)a

  def new!(operation, model, opts) do
    config = opts |> Options.validate!(@label, @defaults) |> Map.new()

    for key <- [:max_input_bytes, :max_output_bytes, :max_items, :timeout] do
      check!(is_integer(config[key]) and config[key] > 0, key, "a positive integer")
    end

    CallTimeout.validate!(config.timeout)
    Budget.validate!(config.spend_budget, @label)

    check!(
      config.observability in [nil, false] or is_struct(config.observability, OpenTelemetry),
      :observability,
      "nil, false or an OpenTelemetry configuration"
    )

    check!(
      is_nil(config.rate_limiter) or RateLimiter.server?(config.rate_limiter),
      :rate_limiter,
      "a local rate limiter"
    )

    check!(
      is_nil(config.estimated_tokens) or
        (is_integer(config.estimated_tokens) and config.estimated_tokens > 0),
      :estimated_tokens,
      "nil or a positive token reservation"
    )

    rate = config.price_per_unit_cents

    check!(
      is_nil(rate) or (is_number(rate) and Money.adapter_amount?(Money.to_microcents(rate))),
      :price_per_unit_cents,
      "nil or a non-negative rate in cents within the adapter's signed 64-bit range"
    )

    case ModelSpec.resolve(model) do
      {:ok, resolved} ->
        req_llm = request_options!(operation, model, config.req_llm, config.max_items)
        Map.merge(config, %{operation: operation, model: resolved, req_llm: req_llm})

      {:error, _} ->
        Options.invalid!(@label, :model, "a valid ReqLLM model")
    end
  end

  defp request_options!(operation, model, opts, max_items) do
    %{schema: schema} = stock_schema(operation)
    allowed = (Keyword.keys(schema) -- @controlled) ++ [:api_key, :base_url]
    opts = Options.validate!(opts, "Media ReqLLM", allowed)

    opts =
      case model do
        {_, _, defaults} ->
          defaults
          |> Options.validate!("Media model defaults", allowed)
          |> Keyword.merge(opts)

        _ ->
          opts
      end

    case NimbleOptions.validate(Keyword.take(opts, Keyword.keys(schema)), schema) do
      {:ok, _} -> :ok
      {:error, %{key: key}} -> Options.invalid!("Media ReqLLM", key, "a valid stock option")
    end

    for key <- [:api_key, :base_url], Keyword.has_key?(opts, key) do
      value = opts[key]
      check!(is_binary(value) and value != "" and String.valid?(value), key, "nonempty UTF-8")
    end

    if operation == :generate_image do
      check!(Keyword.get(opts, :n, 1) <= max_items, :n, "at most :max_items")
    end

    if operation == :ocr and Keyword.has_key?(opts, :pages) do
      check!(length(opts[:pages]) in 1..max_items, :pages, "1 to :max_items page indexes")
    end

    http = Keyword.get(opts, :req_http_options, [])
    http = if is_map(http) and not is_struct(http), do: Map.to_list(http), else: http

    check!(
      Keyword.keyword?(http) and Keyword.keys(http) == Enum.uniq(Keyword.keys(http)),
      :req_http_options,
      "a map or a keyword list with unique Req options"
    )

    opts
    |> Keyword.put(
      :req_http_options,
      Keyword.merge(http, retry: false, max_retries: 0, redirect: false)
    )
    |> Keyword.put(:telemetry, payloads: :none)
    |> Keyword.put(:max_retries, 0)
    |> then(fn opts ->
      if operation == :ocr, do: opts, else: Keyword.put_new(opts, :on_unsupported, :error)
    end)
  end

  defp stock_schema(:transcribe), do: ReqLLM.Transcription.schema()
  defp stock_schema(:speak), do: ReqLLM.Speech.schema()
  defp stock_schema(:generate_image), do: ReqLLM.Images.schema()
  defp stock_schema(:ocr), do: ReqLLM.OCR.schema()

  defp check!(condition, key, expected), do: Options.check!(condition, @label, key, expected)
end
