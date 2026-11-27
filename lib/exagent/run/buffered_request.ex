defmodule ExAgent.Run.BufferedRequest do
  @moduledoc false

  alias ExAgent.{
    CallTimeout,
    ExecutionScope,
    RateLimiter,
    Run,
    RunStream,
    Telemetry,
    UsageCoverage
  }

  alias ExAgent.Message.Usage
  alias ExAgent.Models.{ReqLLMBuffered, RetryAfter}
  alias ExAgent.Observability.OpenTelemetry
  alias ExAgent.UsageLimits.Budget
  alias ReqLLM.Error.{API, Invalid, Unknown}

  @default_cooldown_ms 1_000
  @retry_after_key {__MODULE__, :retry_after}
  @unit_measurements ~w(audio_input_milliseconds audio_output_milliseconds input_characters
                        output_images output_pages rerank_search_units)a

  def execute(config, deadline, ctx, observation, dispatch) do
    scope = ctx && ctx.execution_scope
    config = %{config | rate_limiter: rate_limiter(scope, config.rate_limiter)}
    id = Run.new_id(Atom.to_string(observation.family))
    request_id = (ctx && ctx.call_ref) || id
    agent = ctx && ctx.agent_name

    with :ok <- ready(scope, deadline),
         :ok <- ExecutionScope.check_normalized_tokens(scope),
         {:ok, quota} <- reserve_quota(config, deadline) do
      try do
        deadline = RateLimiter.attempt_deadline(quota, deadline)
        budget = ExecutionScope.spend_budget(scope, config.spend_budget)

        with :ok <- RateLimiter.dispatch(quota),
             :ok <- ready(scope, deadline),
             {:ok, hold} <- reserve_budget(budget, config, agent, request_id, deadline) do
          dispatch_reserved(scope, deadline, quota, hold, fn ->
            observe(config, observation, deadline, id, ctx, dispatch)
          end)
        end
      after
        RateLimiter.release(quota)
      end
    end
  end

  defp rate_limiter(%ExecutionScope{admission: {limiter, _budget}}, fallback),
    do: limiter || fallback

  defp rate_limiter(_, fallback), do: fallback

  defp reserve_budget(nil, _config, _agent, _id, _deadline), do: {:ok, nil}

  defp reserve_budget(budget, config, agent, id, deadline) do
    labels = %{
      "agent" => agent,
      "model" => config.model.id,
      "kind" => Atom.to_string(config.operation)
    }

    Budget.reserve(budget, id, deadline, nil, labels)
  end

  def ready(scope, deadline) do
    with :ok <- RunStream.check_cancellation(),
         :ok <- ExecutionScope.check_lease(scope) do
      if CallTimeout.remaining(deadline) > 0, do: :ok, else: {:error, :deadline_exceeded}
    else
      _ -> {:error, :cancelled}
    end
  end

  defp reserve_quota(%{rate_limiter: nil}, _deadline), do: {:ok, nil}

  defp reserve_quota(config, deadline) do
    identity = {Atom.to_string(config.model.provider), config.model.id}
    RateLimiter.reserve(config.rate_limiter, identity, config.estimated_tokens, 0, deadline)
  end

  defp dispatch_reserved(scope, deadline, quota, hold, dispatch) do
    with :ok <- ready(scope, deadline),
         :ok <- RateLimiter.started(quota),
         timeout when timeout > 0 <- CallTimeout.remaining(deadline),
         :ok <- Budget.started(hold) do
      {{_, %{usage: usage}} = result, cooldown} = dispatch.()
      Budget.finish(hold, usage, true, nil)
      # The TPM reservation and the operation's normalized observations are
      # independent. Keep the host quote for the quota window.
      RateLimiter.finish(quota, {nil, cooldown})
      result
    else
      0 -> {:error, :deadline_exceeded}
      {:error, _} = error -> error
    end
  after
    Budget.release(hold)
  end

  defp observe(config, observation, deadline, id, ctx, dispatch) do
    model = config.model
    event = [observation.family, :request]

    metadata =
      Map.merge(
        %{
          operation: Atom.to_string(observation.operation),
          provider: OpenTelemetry.provider_name(model.provider) || "other",
          model: OpenTelemetry.label(model.provider_model_id || model.id) || "other",
          telemetry_span_context: id,
          run_id: OpenTelemetry.label(ctx && ctx.run_id),
          call_ref: OpenTelemetry.label(ctx && ctx.call_ref)
        },
        Map.get(observation, :metadata, %{})
      )

    attrs =
      Map.merge(
        %{
          "gen_ai.provider.name" => metadata.provider,
          "gen_ai.request.model" => metadata.model,
          "exagent.request_id" => id,
          "exagent.run_id" => metadata.run_id,
          "exagent.call_ref" => metadata.call_ref
        },
        Map.get(observation, :attributes, %{})
      )

    span =
      OpenTelemetry.start(
        OpenTelemetry.configuration(config.observability, []),
        observation.kind,
        attrs
      )

    OpenTelemetry.within(span, fn ->
      started = System.monotonic_time()
      Telemetry.execute(event ++ [:start], %{system_time: System.system_time()}, metadata)

      {result, _cooldown} = terminal = dispatch.(config, CallTimeout.remaining(deadline))
      {_, %{usage: usage}} = result

      coverage = UsageCoverage.project(usage)
      counts = measurements(usage, System.monotonic_time() - started)

      outcome =
        case result do
          {:error, failure} ->
            %{outcome: :failed, reason: failure.reason, http_status: failure.status}

          {:ok, _} ->
            %{outcome: :succeeded, reason: nil, http_status: nil}
        end

      metadata = metadata |> Map.merge(outcome) |> Map.merge(UsageCoverage.telemetry(coverage))
      metadata = qualified_units(observation.family, metadata, usage)

      Telemetry.execute(event ++ [:stop], counts, metadata)
      OpenTelemetry.buffered_result(span, coverage)
      OpenTelemetry.attributes(span, %{"http.response.status_code" => outcome.http_status})
      OpenTelemetry.finish(span, if(outcome.reason, do: {:error, outcome.reason}, else: :ok))
      terminal
    end)
  end

  defp qualified_units(:media, metadata, usage) do
    cost = usage.accounting["cost"]

    Map.merge(metadata, %{
      usage_units: usage.units,
      cost_quality: cost["quality"],
      cost_source: cost["source"]
    })
  end

  defp qualified_units(_, metadata, _), do: metadata

  defp measurements(usage, duration) do
    counts = Map.put(Usage.available_measurements(usage), :duration, duration)

    Enum.reduce(@unit_measurements, counts, fn unit, acc ->
      case usage.units[Atom.to_string(unit)] do
        %{"availability" => "available", "value" => value} -> Map.put(acc, unit, value)
        _ -> acc
      end
    end)
  end

  def run_stock(_config, 0, _request), do: {{:error, :deadline_exceeded}, nil}

  def run_stock(config, timeout, request) do
    # A stock total timeout would start a separate, unlinked worker. The host
    # guard owns both the provider call and its deadline.
    ReqLLMBuffered.run(
      fn ->
        opts = Keyword.put(config.req_llm, :total_timeout, :infinity)
        opts = if config.rate_limiter, do: capture_retry_after(opts), else: opts
        result = invoke_stock(request, opts)
        {result, cooldown(result, config.model.provider)}
      end,
      timeout
    )
  catch
    :throw, {:req_llm_adapter, _} -> {{:error, :result_unconfirmed}, nil}
  end

  defp invoke_stock(request, opts) do
    request.(opts)
  rescue
    reason in [Invalid.Parameter, Invalid.Capability] -> {:error, reason}
  end

  # Some stock operations discard response headers when constructing their
  # public error. Observe the parsed Req response before provider decoding
  # and keep only the duration in this request's worker.
  defp capture_retry_after(opts) do
    http = Keyword.fetch!(opts, :req_http_options)
    plugins = Keyword.get_lazy(http, :plugins, fn -> Req.default_options()[:plugins] || [] end)

    capture = fn request ->
      Req.Request.prepend_response_steps(request, exagent_retry_after: &retry_after/1)
    end

    Keyword.put(opts, :req_http_options, Keyword.put(http, :plugins, plugins ++ [capture]))
  end

  defp retry_after({_, %Req.Response{status: 429, headers: headers}} = pair) do
    Process.put(@retry_after_key, RetryAfter.from_headers(headers))
    pair
  end

  defp retry_after(pair), do: pair

  defp cooldown({:error, %{status: 429} = error}, provider) do
    hint =
      max(Process.get(@retry_after_key) || 0, RetryAfter.from_error(error, provider, 429) || 0)

    if hint > 0, do: hint, else: @default_cooldown_ms
  end

  defp cooldown(_, _), do: nil

  def stock_error(%Invalid.Capability{}), do: {:unsupported_model, nil}
  def stock_error(%Invalid.Parameter{}), do: {:invalid_provider_options, nil}

  def stock_error(%Unknown.Unknown{error: %NimbleOptions.ValidationError{}}),
    do: {:invalid_provider_options, nil}

  def stock_error(%API.Response{status: nil}), do: {:invalid_response, nil}

  def stock_error(%{__struct__: type, status: status}) when type in [API.Request, API.Response] do
    case status do
      code when code in 200..299 -> {:invalid_response, code}
      code when code in 400..499 and code != 408 -> {:provider_rejected, code}
      code when code in 100..599 -> {:result_unconfirmed, code}
      _ -> {:result_unconfirmed, nil}
    end
  end

  def stock_error(:deadline_exceeded), do: {:deadline_exceeded, nil}
  def stock_error(_), do: {:result_unconfirmed, nil}
end
