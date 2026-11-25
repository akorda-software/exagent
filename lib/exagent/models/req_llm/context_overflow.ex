defmodule ExAgent.Models.ReqLLM.ContextOverflow do
  @moduledoc false
  alias ExAgent.Message.{Response, Usage}

  # Stock streaming can infer kind from words quoted in an unrelated error.
  # Use the provider's code or its specific diagnostic on both HTTP paths.
  def classify(%{status: status} = error, provider) when status in [400, 413, 422] do
    body = decoded(Map.get(error, :response_body))
    detail = Map.get(body, "error", body)

    if Map.get(error, :provider_code) in ["context_length_exceeded", :context_length_exceeded] or
         (provider == :amazon_bedrock and status == 400 and
            body["message"] == "Input is too long for requested model.") or
         rejection?(provider, detail) do
      {:context_overflow, reported_usage(body, detail, provider)}
    else
      {:model_request_failed, nil}
    end
  end

  def classify(_, _), do: {:model_request_failed, nil}

  defp decoded(body) when is_binary(body) and byte_size(body) <= 16_384 do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp decoded(body) when is_map(body), do: body
  defp decoded(_), do: %{}

  defp rejection?(_, %{"code" => "context_length_exceeded"}), do: true
  defp rejection?(_, %{"type" => "context_length_exceeded"}), do: true

  defp rejection?(:anthropic, %{"type" => "invalid_request_error", "message" => message}),
    do: match?("prompt is too long:" <> _, message)

  defp rejection?(provider, %{"status" => "INVALID_ARGUMENT", "message" => msg})
       when provider in [:google, :google_vertex] and is_binary(msg) and byte_size(msg) <= 2048,
       do:
         Regex.match?(
           ~r/\A(?:The )?input token count(?: \([\d,]+\))? exceeds the maximum number of tokens\b/i,
           msg
         )

  defp rejection?(:openrouter, %{"code" => 400, "message" => msg})
       when is_binary(msg) and byte_size(msg) <= 2048,
       do:
         Regex.match?(
           ~r/\AThis (?:model|endpoint)'s maximum context length is [\d,]+ tokens\b/i,
           msg
         )

  defp rejection?(_, _), do: false

  # Never infer usage from a token limit or from the input size in an error
  # message. Copy only the counters actually available in a usage report.
  defp reported_usage(body, detail, provider) do
    report = usage_map(body) || usage_map(detail)

    if is_map(report) do
      usage = normalize(report, provider)
      total = count(report["total_tokens"] || report["totalTokenCount"])

      usage =
        if total,
          do: %{usage | details: Map.put(usage.details, "total_tokens", total)},
          else: usage

      if usage.input_tokens != nil or usage.output_tokens != nil or usage.details != %{},
        do: %Response{parts: [], usage: usage}
    end
  end

  defp normalize(report, provider) when provider in [:google, :google_vertex] do
    candidates = count(report["candidatesTokenCount"])
    reasoning = count(report["thoughtsTokenCount"])
    output = if candidates && reasoning, do: candidates + reasoning, else: candidates || reasoning

    usage =
      Usage.normalized(%{
        input: report["promptTokenCount"],
        output: output,
        reasoning: reasoning,
        cached_tokens: report["cachedContentTokenCount"],
        input_includes_cached: true,
        add_reasoning_to_cost: false
      })

    if output && (is_nil(candidates) or is_nil(reasoning)),
      do: put_in(usage.accounting["availability"]["output"], "partial"),
      else: usage
  end

  defp normalize(report, provider) do
    input_details = report["input_tokens_details"] || report["prompt_tokens_details"]
    output_details = report["output_tokens_details"] || report["completion_tokens_details"]

    Usage.normalized(%{
      input: report["input_tokens"] || report["prompt_tokens"],
      output: report["output_tokens"] || report["completion_tokens"],
      cached_tokens: report["cache_read_input_tokens"] || field(input_details, "cached_tokens"),
      cache_creation_tokens: report["cache_creation_input_tokens"],
      reasoning: report["reasoning_tokens"] || field(output_details, "reasoning_tokens"),
      input_includes_cached:
        case provider do
          :anthropic -> false
          p when p in [:openai, :openrouter] -> true
          _ -> nil
        end
    })
  end

  defp field(map, key) when is_map(map), do: map[key]
  defp field(_, _), do: nil
  defp count(n) when is_integer(n) and n >= 0, do: n
  defp count(_), do: nil

  defp usage_map(body) when is_map(body), do: body["usage"] || body["usageMetadata"]
  defp usage_map(_), do: nil
end
