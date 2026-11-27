defmodule ExAgent.MCP.OAuth do
  @moduledoc stability: :candidate
  @moduledoc """
  Pure OAuth helpers for the MCP client host.

  **Stability — Candidate.**

  Select an issuer from trusted protected resource metadata, then fetch
  `metadata_urls/1` in order and validate the document with `validate_metadata/2`.
  The host owns HTTP policy, authorization redirects, OAuth `state`, the code
  exchange, token custody and token refresh. Keep the validated issuer and PKCE
  verifier together in the host's per-authorization record.
  """

  @type metadata :: %{
          issuer: String.t(),
          authorization_endpoint: String.t(),
          token_endpoint: String.t(),
          iss_required?: boolean()
        }

  @doc "Return the RFC 8414 and OpenID Connect discovery URLs in MCP priority order."
  @spec metadata_urls(String.t()) :: {:ok, [String.t()]} | {:error, :invalid_issuer}
  def metadata_urls(issuer) do
    with {:ok, %URI{query: nil} = uri} <- https_uri(issuer) do
      path = String.trim_trailing(uri.path || "", "/")
      origin = %{uri | path: nil} |> URI.to_string()
      oidc = "/.well-known/openid-configuration"

      {:ok,
       Enum.uniq([
         origin <> "/.well-known/oauth-authorization-server" <> path,
         origin <> oidc <> path,
         origin <> path <> oidc
       ])}
    else
      _ -> {:error, :invalid_issuer}
    end
  end

  @doc """
  Validate issuer identity, HTTPS endpoints and advertised PKCE S256 support
  for the authorization code flow. Pass the issuer used to construct the
  discovery URL and the decoded document fetched over trusted HTTPS.

  Returns `{:error, :pkce_unsupported}` unless `code_challenge_methods_supported`
  is an array of strings containing `"S256"`.
  [MCP Authorization Code Protection](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization/security-considerations#authorization-code-protection)
  """
  @spec validate_metadata(String.t(), map()) :: {:ok, metadata()} | {:error, atom()}
  def validate_metadata(issuer, document) when is_non_struct_map(document) do
    with {:ok, _} <- metadata_urls(issuer),
         true <- document["issuer"] === issuer or {:error, :issuer_mismatch},
         {:ok, _} <- https_uri(document["authorization_endpoint"]),
         {:ok, _} <- https_uri(document["token_endpoint"]),
         required? = Map.get(document, "authorization_response_iss_parameter_supported", false),
         true <- is_boolean(required?),
         true <-
           supports_s256?(document["code_challenge_methods_supported"], false) or
             {:error, :pkce_unsupported} do
      {:ok,
       %{
         issuer: issuer,
         authorization_endpoint: document["authorization_endpoint"],
         token_endpoint: document["token_endpoint"],
         iss_required?: required?
       }}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_metadata}
    end
  end

  def validate_metadata(_, _), do: {:error, :invalid_metadata}

  @doc "Encode 32 to 96 bytes of host-generated random entropy as a PKCE verifier."
  @spec pkce_verifier(binary()) :: {:ok, String.t()} | {:error, :invalid_entropy}
  def pkce_verifier(entropy) when is_binary(entropy) and byte_size(entropy) in 32..96,
    do: {:ok, Base.url_encode64(entropy, padding: false)}

  def pkce_verifier(_), do: {:error, :invalid_entropy}

  @doc "Derive the unpadded base64url S256 challenge from an RFC 7636 verifier."
  @spec pkce_challenge(String.t()) :: {:ok, String.t()} | {:error, :invalid_verifier}
  def pkce_challenge(verifier) when is_binary(verifier) and byte_size(verifier) in 43..128 do
    if Regex.match?(~r/\A[A-Za-z0-9._~-]+\z/, verifier),
      do: {:ok, Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)},
      else: {:error, :invalid_verifier}
  end

  def pkce_challenge(_), do: {:error, :invalid_verifier}

  @doc """
  Check the decoded authorization-response `iss` against the issuer recorded
  before redirect. Use for both success and error callbacks, before consuming
  their contents. The host also verifies the callback's binding and `state`.
  """
  @spec validate_issuer(metadata(), map()) :: :ok | {:error, atom()}
  def validate_issuer(%{issuer: issuer, iss_required?: required?}, params)
      when is_binary(issuer) and is_boolean(required?) and is_non_struct_map(params) do
    case Map.fetch(params, "iss") do
      {:ok, ^issuer} -> :ok
      {:ok, _} -> {:error, :issuer_mismatch}
      :error when required? -> {:error, :missing_issuer}
      :error -> :ok
    end
  end

  def validate_issuer(_, _), do: {:error, :invalid_authorization_response}

  defp supports_s256?([], supported?), do: supported?

  defp supports_s256?([method | rest], supported?) when is_binary(method),
    do: supports_s256?(rest, supported? or method == "S256")

  defp supports_s256?(_, _), do: false

  defp https_uri(value) when is_binary(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, fragment: nil} = uri}
      when is_binary(host) and host != "" ->
        {:ok, uri}

      _ ->
        {:error, :invalid_metadata}
    end
  end

  defp https_uri(_), do: {:error, :invalid_metadata}
end
