defmodule ExAgent.Models.RetryAfter do
  @moduledoc false

  # A lower bound for an unrepresentably large delta. Never schedule it.
  @overflow_ms 9_223_372_036_854_775_807
  def overflow_ms, do: @overflow_ms

  def from_headers(headers) when is_map(headers) or is_list(headers) do
    headers
    |> Enum.reduce_while(nil, fn
      {name, value}, found when is_binary(name) and byte_size(name) == 11 ->
        if String.downcase(name, :ascii) == "retry-after" do
          if is_nil(found), do: {:cont, {:header, value}}, else: {:halt, :multiple}
        else
          {:cont, found}
        end

      _, found ->
        {:cont, found}
    end)
    |> case do
      {:header, [value]} when is_binary(value) -> parse(value)
      {:header, value} when is_binary(value) -> parse(value)
      _ -> nil
    end
  end

  def from_headers(_), do: nil

  def from_error(error, provider, status) do
    header = from_headers(Map.get(error, :headers))

    body =
      if provider in [:google, :google_vertex] and status in [429, 503],
        do: retry_info(Map.get(error, :response_body))

    case {header, body} do
      {h, b} when is_integer(h) and is_integer(b) -> max(h, b)
      _ -> header || body
    end
  end

  # Stock can retain either decoded JSON or the original error bytes. Inspect
  # only Google's typed detail, bounding both decoding and the detail scan.
  defp retry_info(body) when is_binary(body) and byte_size(body) <= 16_384 do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> retry_info(decoded)
      _ -> nil
    end
  end

  defp retry_info(%{"error" => %{"details" => details}}) when is_list(details) do
    details
    |> Enum.take(32)
    |> Enum.find_value(fn
      %{"@type" => "type.googleapis.com/google.rpc.RetryInfo", "retryDelay" => delay}
      when is_binary(delay) and byte_size(delay) <= 24 ->
        duration(delay)

      _ ->
        nil
    end)
  end

  defp retry_info(_), do: nil

  defp duration(value) do
    case Regex.run(~r/\A([0-9]{1,12})(?:\.([0-9]{1,9}))?s\z/, value, capture: :all_but_first) do
      [s] ->
        String.to_integer(s) * 1000

      [s, f] ->
        String.to_integer(s) * 1000 +
          div(String.to_integer(String.pad_trailing(f, 9, "0")) + 999_999, 1_000_000)

      _ ->
        nil
    end
  end

  defp parse(value) do
    if Regex.match?(~r/\A[0-9]+\z/, value) do
      case String.trim_leading(value, "0") do
        "" ->
          0

        digits when byte_size(digits) <= 16 ->
          min(String.to_integer(digits) * 1_000, @overflow_ms)

        _ ->
          @overflow_ms
      end
    else
      date_delay(value)
    end
  end

  defp date_delay(<<_weekday::binary-size(3), ", ", _rest::binary-size(24)>> = value) do
    Req.Response.new(headers: [{"retry-after", value}]) |> Req.Response.get_retry_after()
  rescue
    _ in [ArgumentError, CaseClauseError] -> nil
  end

  defp date_delay(_), do: nil
end
