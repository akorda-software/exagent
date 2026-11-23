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
