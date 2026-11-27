defmodule ExAgent.MCP.OAuthTest do
  use ExUnit.Case, async: true
  alias ExAgent.MCP.OAuth

  @issuer "https://auth.example.test:8443/tenant/blue"
  @metadata %{
    "issuer" => @issuer,
    "authorization_endpoint" => "https://login.example.test/authorize?provider=blue",
    "token_endpoint" => "https://auth.example.test/token",
    "code_challenge_methods_supported" => ["S256"]
  }

  test "discovers RFC 8414 and OIDC metadata URLs in MCP priority order" do
    assert OAuth.metadata_urls(@issuer) ==
             {:ok,
              [
                "https://auth.example.test:8443/.well-known/oauth-authorization-server/tenant/blue",
                "https://auth.example.test:8443/.well-known/openid-configuration/tenant/blue",
                "https://auth.example.test:8443/tenant/blue/.well-known/openid-configuration"
              ]}

    assert OAuth.metadata_urls("https://auth.example.test/") ==
             {:ok,
              [
                "https://auth.example.test/.well-known/oauth-authorization-server",
                "https://auth.example.test/.well-known/openid-configuration"
              ]}

    for url <- [
          "/tenant",
          "http://remote.test/tenant",
          @issuer <> "?x=y",
          @issuer <> "#x",
          "https://user@auth.example.test/tenant"
        ] do
      assert OAuth.metadata_urls(url) == {:error, :invalid_issuer}
    end
  end

  test "validates the metadata issuer and callback iss byte for byte on success and error" do
    assert {:ok, metadata} = OAuth.validate_metadata(@issuer, @metadata)
    assert %{issuer: @issuer, iss_required?: false} = metadata
    assert :ok = OAuth.validate_issuer(metadata, %{"code" => "synthetic"})
    assert :ok = OAuth.validate_issuer(metadata, %{"iss" => @issuer, "error" => "denied"})

    assert {:error, :issuer_mismatch} =
             OAuth.validate_issuer(metadata, %{"iss" => @issuer <> "/", "error" => "denied"})

    assert {:error, :issuer_mismatch} = OAuth.validate_issuer(metadata, %{"iss" => nil})
    assert {:error, :issuer_mismatch} = OAuth.validate_metadata(@issuer <> "/", @metadata)

    assert {:error, :invalid_metadata} =
             OAuth.validate_metadata(@issuer, %{
               @metadata
               | "token_endpoint" => "http://remote.test/token"
             })

    assert {:ok, required} =
             OAuth.validate_metadata(
               @issuer,
               Map.put(@metadata, "authorization_response_iss_parameter_supported", true)
             )

    assert {:error, :missing_issuer} = OAuth.validate_issuer(required, %{"code" => "synthetic"})
    assert :ok = OAuth.validate_issuer(required, %{"iss" => @issuer, "code" => "synthetic"})
  end

  test "requires metadata to advertise S256 as a PKCE method" do
    field = "code_challenge_methods_supported"

    assert {:error, :pkce_unsupported} =
             OAuth.validate_metadata(@issuer, Map.delete(@metadata, field))

    for methods <- [
          [],
          ["plain"],
          "S256",
          nil,
          %{"S256" => true},
          ["S256", 42],
          ["S256" | :invalid]
        ] do
      assert {:error, :pkce_unsupported} =
               OAuth.validate_metadata(@issuer, Map.put(@metadata, field, methods))
    end

    assert {:ok, _} =
             OAuth.validate_metadata(@issuer, Map.put(@metadata, field, ["plain", "S256"]))
  end

  test "computes PKCE S256 from the RFC 7636 known-answer vector" do
    assert {:ok, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"} =
             OAuth.pkce_challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")

    assert {:ok, verifier} = OAuth.pkce_verifier(:binary.copy(<<255>>, 32))
    assert byte_size(verifier) == 43
    assert {:ok, challenge} = OAuth.pkce_challenge(verifier)
    assert byte_size(challenge) == 43
    assert {:error, :invalid_entropy} = OAuth.pkce_verifier(<<0>>)
    assert {:error, :invalid_verifier} = OAuth.pkce_challenge(verifier <> "=")
  end
end
