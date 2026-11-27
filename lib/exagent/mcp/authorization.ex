defmodule ExAgent.MCP.Authorization do
  @moduledoc false

  @well_known "/.well-known/oauth-protected-resource"
  @token ~S/[!#$%&'*+.^_\x60|~0-9A-Za-z-]+/
  @quoted ~S/"(?:[\t\x20-\x21\x23-\x5b\x5d-\x7e\x80-\xff]|\\[\t\x20-\x7e\x80-\xff])*"/
  @scheme ~r/\A#{@token}(?=[ \t,]|\z)/
  @param ~r/\A(#{@token})[ \t]*=[ \t]*(#{@token}|#{@quoted})(?=[ \t]*(?:,|\z))/
  @token68 ~r{\A[A-Za-z0-9._~+/-]+=*(?=[ \t]*(?:,|\z))}
  @scope ~S/[\x21\x23-\x5b\x5d-\x7e]+/
  @scope_value ~r/\A#{@scope}(?: #{@scope})*\z/
  @scope_token ~r/\A#{@scope}\z/
  @error_value ~r/\A[\x20-\x21\x23-\x5b\x5d-\x7e]+\z/

  def denial(status, headers) do
    challenge =
      Enum.reduce_while(headers, nil, fn {name, value}, best ->
        candidate =
          if String.downcase(name, :ascii) == "www-authenticate",
            do: parse(skip_separators(value), nil)

        case prefer(best, candidate) do
          %{resource_metadata: url} = found when is_binary(url) -> {:halt, found}
          found -> {:cont, found}
        end
      end)

    case challenge do
      nil -> if status == 401, do: :unauthorized, else: :forbidden
      found -> {:authorization_required, found}
    end
  end

  # A comma can separate either auth-params or challenges. Parse auth-params
  # first, including quoted commas and quoted pairs, before reading a scheme.
  defp parse("", best), do: best

  defp parse(field, best) do
    with [scheme] <- Regex.run(@scheme, field),
         {:ok, params, rest} <- credentials(after_prefix(field, scheme)) do
      candidate = if String.downcase(scheme, :ascii) == "bearer", do: project(params)
      parse(rest, prefer(best, candidate))
    else
      _ -> nil
    end
  end

  defp credentials(<<" ", _::binary>> = field) do
    case skip_space(field) do
      <<",", rest::binary>> ->
        # RFC 9110 list recipients tolerate leading empty auth-params.
        parameters(skip_separators(rest), %{})

      rest ->
        credential_value(rest)
    end
  end

  defp credentials(field), do: credential_value(skip_space(field))

  defp credential_value(""), do: {:ok, %{}, ""}
  defp credential_value(<<",", rest::binary>>), do: {:ok, %{}, skip_separators(rest)}

  defp credential_value(field) do
    case parameters(field, %{}) do
      {:ok, _, ^field} ->
        case Regex.run(@token68, field) do
          [prefix] -> {:ok, nil, skip_separators(after_prefix(field, prefix))}
          nil -> :invalid
        end

      result ->
        result
    end
  end

  defp parameters(field, params) do
    case Regex.run(@param, field) do
      [prefix, name, value] ->
        key = String.downcase(name, :ascii)

        if Map.has_key?(params, key),
          do: :invalid,
          else:
            parameters(skip_separators(after_prefix(field, prefix)), Map.put(params, key, value))

      nil ->
        {:ok, params, field}
    end
  end

  defp project(nil), do: nil

  defp project(params) do
    url = value(params["resource_metadata"])

    %{
      resource_metadata: if(uri(url), do: :binary.copy(url)),
      scope: checked_value(params["scope"], @scope_value),
      error: checked_value(params["error"], @error_value)
    }
  end

  defp checked_value(input, pattern) do
    value = value(input)
    if value && Regex.match?(pattern, value), do: :binary.copy(value)
  end

  defp value(<<"\"", rest::binary>>) do
    Regex.replace(~r/\\(.)/s, binary_part(rest, 0, byte_size(rest) - 1), "\\1")
  end

  defp value(value), do: value

  defp prefer(%{resource_metadata: nil}, %{resource_metadata: url} = candidate)
       when is_binary(url),
       do: candidate

  defp prefer(first, next), do: first || next

  defp after_prefix(binary, prefix),
    do: binary_part(binary, byte_size(prefix), byte_size(binary) - byte_size(prefix))

  defp skip_space(<<space, rest::binary>>) when space in [?\s, ?\t], do: skip_space(rest)
  defp skip_space(rest), do: rest

  defp skip_separators(<<separator, rest::binary>>) when separator in [?,, ?\s, ?\t],
    do: skip_separators(rest)

  defp skip_separators(rest), do: rest

  defp uri(value) when is_binary(value) do
    with true <- Regex.match?(~r/\A[\x21-\x7e]+\z/, value),
         {:ok, %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil, port: port} = uri}
         when scheme in ["http", "https"] and is_binary(host) and host != "" and port in 1..65535 <-
           URI.new(value) do
      uri
    else
      _ -> nil
    end
  end

  defp uri(_), do: nil

  def resource_uri(value) do
    case uri(value) do
      %URI{scheme: "https"} = uri ->
        uri

      %URI{scheme: "http", host: host} = uri ->
        if String.downcase(host, :ascii) in ["127.0.0.1", "::1", "localhost"], do: uri

      _ ->
        nil
    end
  end

  def metadata_uri(%URI{} = uri) do
    suffix = if uri.path in [nil, "/"], do: "", else: uri.path
    %{uri | path: @well_known <> suffix}
  end

  def scopes?(scopes) do
    is_list(scopes) and not List.improper?(scopes) and
      Enum.all?(scopes, &(is_binary(&1) and Regex.match?(@scope_token, &1)))
  end

  def challenge(metadata_url, error, scopes) do
    "Bearer " <>
      Enum.join(
        [param("resource_metadata", metadata_url), param("error", error), scope_param(scopes)]
        |> Enum.reject(&is_nil/1),
        ", "
      )
  end

  defp param(_, nil), do: nil
  defp param(key, value), do: key <> "=\"" <> value <> "\""
  defp scope_param([]), do: nil
  defp scope_param(scopes), do: param("scope", Enum.join(scopes, " "))
end
