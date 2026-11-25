defmodule ExAgent.Models.ReqLLM.ContextOverflow do
  @moduledoc false
  alias ExAgent.Message.{Response, Usage}

  # ReqLLM streaming may expose the inner error and its typed kind. Buffered
  # HTTP errors can retain a decoded envelope or its JSON bytes.
  def classify(%{status: status} = error, provider) when status in [400, 413, 422] do
    body = decoded(Map.get(error, :response_body))
    detail = Map.get(body, "error", body)

    if Map.get(error, :kind) == :context_length_exceeded or
         Map.get(error, :provider_code) == "context_length_exceeded" or
         (provider == :amazon_bedrock and status == 400 and
            body["message"] == "Input is too long for requested model.") or
         rejection?(provider, detail) do
      {:context_overflow, reported_usage(body, detail)}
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

  defp rejection?(:anthropic, %{"type" => "invalid_request_error", "message" => message}),
    do: match?("prompt is too long:" <> _, message)

  defp rejection?(provider, %{"status" => "INVALID_ARGUMENT", "message" => msg})
       when provider in [:google, :google_vertex] and is_binary(msg) and byte_size(msg) <= 2048,
       do:
         Regex.match?(
           ~r/\A(?:The )?input token count\b.*\bexceeds the maximum number of tokens/i,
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
  defp reported_usage(body, detail) do
    report = usage_map(body) || usage_map(detail)

    if is_map(report) do
      usage =
        Usage.normalized(%{
          input: report["input_tokens"] || report["prompt_tokens"] || report["promptTokenCount"],
          output:
            report["output_tokens"] || report["completion_tokens"] ||
              report["candidatesTokenCount"]
        })

      if usage.input_tokens != nil or usage.output_tokens != nil,
        do: %Response{parts: [], usage: usage}
    end
  end

  defp usage_map(body) when is_map(body), do: body["usage"] || body["usageMetadata"]
  defp usage_map(_), do: nil
end
