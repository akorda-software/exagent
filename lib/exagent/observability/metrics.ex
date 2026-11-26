defmodule ExAgent.Observability.Metrics do
  @moduledoc false

  alias ExAgent.Observability.OpenTelemetry

  @durations ~w(gen_ai.invoke_agent.duration gen_ai.execute_tool.duration
                gen_ai.client.inference.duration gen_ai.client.embeddings.duration
                gen_ai.client.inference.time_to_first_chunk
                exagent.req_llm.stream.estimated_seconds_per_output_token)a
  @tokens ~w(gen_ai.client.inference.operation.input_tokens
             gen_ai.client.inference.operation.output_tokens
             gen_ai.client.embeddings.operation.input_tokens)a
  @providers ~w(anthropic aws.bedrock azure.ai.inference azure.ai.openai cohere
                deepseek gcp.gemini gcp.gen_ai gcp.vertex_ai groq ibm.watsonx.ai
                mistral moonshot_ai ollama openai perplexity x_ai)
  @error_types ~w(cancelled incomplete_response incomplete_stream request_error
                   timeout owner_down tool_error validation_error failed)

  def validate_labels!(labels) do
    unless is_list(labels) and length(labels) <= 32 and
             Enum.all?(labels, &(is_binary(&1) and byte_size(&1) in 1..256 and String.valid?(&1))) and
             length(labels) == length(Enum.uniq(labels)),
           do: raise(ArgumentError, "metrics require fixed allowlists of up to 32 unique labels")

    :ok
  end

  def available? do
    Enum.all?(
      [
        {:opentelemetry, :instrumentation_scope, 3},
        {:otel_meter_provider, :get_meter, 1},
        {:otel_meter, :lookup_instrument, 2},
        {:otel_meter, :create_histogram, 3},
        {:otel_histogram, :record, 5},
        {:otel_ctx, :get_current, 0}
      ],
      fn {module, function, arity} ->
        Code.ensure_loaded?(module) and function_exported?(module, function, arity)
      end
    )
  end

  def record(scope, instrument, value, attrs) do
    with {unit, boundaries} <- instrument_spec(instrument, value),
         true <- available?() do
      scope = apply(:opentelemetry, :instrumentation_scope, [scope, "2", :undefined])
      meter = apply(:otel_meter_provider, :get_meter, [scope])

      if apply(:otel_meter, :lookup_instrument, [meter, instrument]) == :undefined do
        apply(:otel_meter, :create_histogram, [
          meter,
          instrument,
          %{unit: unit, advisory_params: %{explicit_bucket_boundaries: boundaries}}
        ])
      end

      apply(:otel_histogram, :record, [
        apply(:otel_ctx, :get_current, []),
        meter,
        instrument,
        value,
        Map.reject(attrs, fn {_, value} -> is_nil(value) end)
      ])
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def seconds(native), do: System.convert_time_unit(native, :native, :nanosecond) / 1.0e9

  def model_dimensions(operation, provider, model, models) do
    provider = OpenTelemetry.provider_name(provider)

    %{
      "gen_ai.operation.name" => operation,
      "gen_ai.provider.name" => if(provider in @providers, do: provider, else: "_OTHER"),
      "gen_ai.request.model" => if(model in models, do: model, else: "other")
    }
  end

  def error_type(nil), do: nil

  def error_type(code)
      when is_binary(code) and byte_size(code) == 3 and code >= "400" and code <= "599" do
    case Integer.parse(code) do
      {_, ""} -> code
      _ -> "_OTHER"
    end
  end

  def error_type(type) when type in @error_types, do: type
  def error_type(_), do: "_OTHER"

  defp instrument_spec(instrument, value)
       when instrument in @durations and is_number(value) and value >= 0 and value <= 1.0e12,
       do: {"s", ReqLLM.OpenTelemetry.Metrics.duration_boundaries()}

  defp instrument_spec(instrument, value)
       when instrument in @tokens and is_integer(value) and value in 0..9_007_199_254_740_991,
       do: {"{token}", ReqLLM.OpenTelemetry.Metrics.token_boundaries()}

  defp instrument_spec(_, _), do: nil
end
