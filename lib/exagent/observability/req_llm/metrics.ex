defmodule ExAgent.Observability.ReqLLM.Metrics do
  @moduledoc stability: :candidate
  @moduledoc """
  Optional histogram adapter for the published OTel experimental API 0.6.

  **Stability — Candidate.**

  Enable through `ExAgent.Observability.ReqLLM.attach(metrics: [models: ["my-model"]])`.
  The application supplies and starts its metric SDK, reader and exporter.
  The `:exagent_req_llm` meter projects stock ReqLLM records onto the GenAI
  inference and embedding instruments. With native ExAgent attempt metrics
  active, the bridge supplies streaming timings for the same request.
  """
  alias ExAgent.Observability.{Metrics, OpenTelemetry}

  @doc false
  def validate!(false), do: :ok

  def validate!(models: models) when is_list(models) and length(models) in 1..32 do
    Metrics.validate_labels!(models)
  end

  def validate!(_), do: raise(ArgumentError, "metrics require false or models: [labels]")

  @doc false
  defdelegate metrics_available?(), to: Metrics, as: :available?

  @doc false
  def record_histogram(%{name: name, value: value, attributes: attrs}, config)
      when is_map(attrs) do
    with [models: models] <- Keyword.get(config, :metrics, false),
         operation when is_binary(operation) <- operation(attrs["gen_ai.operation.name"]),
         {instrument, kind} <- instrument(name, operation, attrs["gen_ai.token.type"]),
         true <- permitted?(kind, value) do
      dimensions =
        Metrics.model_dimensions(
          operation,
          attrs["gen_ai.provider.name"],
          attrs["gen_ai.request.model"],
          models
        )
        |> Map.put("error.type", Metrics.error_type(attrs["error.type"]))
        |> Map.put("exagent.accounting.quality", if(kind == :tokens, do: "normalized"))

      Metrics.record(:exagent_req_llm, instrument, value, dimensions)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def record_histogram(_, _), do: :ok

  defp operation(name) when name in ["chat", "generate_content", "embeddings"], do: name
  defp operation(_), do: nil

  defp instrument("gen_ai.client.operation.duration", "embeddings", _),
    do: {:"gen_ai.client.embeddings.duration", :duration}

  defp instrument("gen_ai.client.operation.duration", _, _),
    do: {:"gen_ai.client.inference.duration", :duration}

  defp instrument("gen_ai.client.token.usage", "embeddings", "input"),
    do: {:"gen_ai.client.embeddings.operation.input_tokens", :tokens}

  defp instrument("gen_ai.client.token.usage", operation, type) when operation != "embeddings" do
    case type do
      "input" -> {:"gen_ai.client.inference.operation.input_tokens", :tokens}
      "output" -> {:"gen_ai.client.inference.operation.output_tokens", :tokens}
      _ -> nil
    end
  end

  defp instrument("gen_ai.client.operation.time_to_first_chunk", operation, _)
       when operation != "embeddings",
       do: {:"gen_ai.client.inference.time_to_first_chunk", :timing}

  # ReqLLM 1.31 divides elapsed time by output tokens. The per-chunk
  # histogram requires intervals between actual consecutive chunks.
  defp instrument("gen_ai.client.operation.time_per_output_chunk", operation, _)
       when operation != "embeddings",
       do: {:"exagent.req_llm.stream.estimated_seconds_per_output_token", :timing}

  defp instrument(_, _, _), do: nil

  defp permitted?(:timing, _), do: true

  # The stock metric callback does not provide availability evidence for zero.
  defp permitted?(:tokens, value) when not is_integer(value) or value <= 0, do: false
  defp permitted?(_, _), do: not OpenTelemetry.native_attempt_metrics?()
end
