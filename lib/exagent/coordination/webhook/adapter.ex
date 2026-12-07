defmodule ExAgent.Coordination.Webhook.Adapter do
  @moduledoc false
  alias ExAgent.HTTP.Direct

  # Req's bare pipeline has no retry or redirect steps. The direct HTTP/1
  # adapter avoids publishing Req/Finch request headers and the full URL.
  def run(request) do
    config = %{url: request.url, dispatch_gate: request.options.gate}

    acc = %{
      config: config,
      deadline: request.options.deadline,
      phase: :webhook,
      error: nil,
      status: nil
    }

    result =
      Direct.stream(:post, config, Req.get_headers_list(request), request.body, acc, &status/2)

    case result do
      {:ok, %{status: n}} when is_integer(n) -> {request, Req.Response.new(status: n)}
      _ -> {request, %Req.TransportError{reason: :closed}}
    end
  end

  # The final status is the receipt. Stop reading at that point and close
  # the connection even if the peer sends an endless response body.
  defp status({:status, n}, acc) when n in 200..599, do: {:halt, %{acc | status: n}}
  defp status(_, acc), do: {:cont, acc}
end
