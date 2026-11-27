defmodule ExAgent.MCP.Server.InputApproval do
  @moduledoc false
  alias ExAgent.{Options, RuntimeIdentity, Store, Tool}
  alias ExAgent.Continuation.Record
  alias ExAgent.MCP.{Modern, Server.Exchange}
  alias ExAgent.Server.Admission

  @label "MCP.Server mrtr_approval"
  @fields ~w(version principal expires request approval rpc_id)
  @max_token_bytes 1_024
  @approval "approve"

  def config!(nil), do: nil

  def config!(opts) do
    config =
      opts
      |> Options.validate!(@label, [:store, :id, :key, ttl_ms: 300_000], [:store, :id, :key])
      |> Map.new()

    store? =
      with %Store.Scope{store: {module, _}, namespace: namespace} = store <- config.store,
           :ok <- RuntimeIdentity.validate(namespace, config.id),
           %{continuation: :atomic} <- Store.capabilities(store) do
        function_exported?(module, :turn_admission, 4)
      else
        _ -> false
      end

    Options.check!(
      store?,
      @label,
      :store,
      "a scoped atomic Store with turn admissions and a valid id"
    )

    Options.check!(
      is_binary(config.key) and byte_size(config.key) >= 32,
      @label,
      :key,
      "at least 32 secret bytes"
    )

    Options.check!(
      is_integer(config.ttl_ms) and config.ttl_ms in 1..3_600_000,
      @label,
      :ttl_ms,
      "1..3600000 ms"
    )

    config
  end

  def admit(config, request, actor, id, name, original, effective, decision) do
    continuing? = Map.has_key?(request, "inputResponses") or Map.has_key?(request, "requestState")

    cond do
      not continuing? and (is_nil(config) or decision != :ask) ->
        decision

      is_nil(config) ->
        invalid()

      not Exchange.form?(Modern.form_capability(request)) ->
        {:reject, -32021, "MCP approval requires the client's form elicitation capability.",
         %{"requiredCapabilities" => %{"elicitation" => %{"form" => %{}}}}}

      effective !== original or Tool.JSON.normalize(original) !== {:ok, original} ->
        {:deny, "Human approval unavailable for rewritten arguments."}

      true ->
        {:ok, digest} = Record.digest(["tools/call", name, original])
        {:ok, rpc_id} = Record.digest(id)

        principal =
          signature(config, ["principal", :erlang.term_to_binary(actor, [:deterministic])])

        if continuing?,
          do: continue(config, request, principal, digest, rpc_id, name, original, decision),
          else: open(config, principal, digest, rpc_id, name, original)
    end
  end

  defp open(config, principal, digest, rpc_id, name, args) do
    {expires, approval} = Admission.new_key(config.ttl_ms)

    claims = %{
      "version" => 1,
      "principal" => encode(principal),
      "expires" => expires,
      "request" => digest,
      "approval" => approval,
      "rpc_id" => rpc_id
    }

    body = Jason.encode!(claims)
    token = encode(body) <> "." <> encode(signature(config, ["state", body]))
    challenge(token, name, args)
  end

  defp continue(config, request, principal, digest, rpc_id, name, args, decision) do
    token = request["requestState"]
    principal = encode(principal)

    with {:ok, claims} <- verify(config, token),
         true <- claims["principal"] === principal and claims["request"] === digest,
         true <- claims["rpc_id"] !== rpc_id,
         true <- claims["expires"] > System.system_time(:millisecond) do
      case input_decision(request["inputResponses"]) do
        :missing ->
          challenge(token, name, args)

        :invalid ->
          invalid()

        answer ->
          key = {claims["expires"], claims["approval"]}
          claim(config, key, digest, principal, decision, answer)
      end
    else
      _ -> invalid()
    end
  end

  defp claim(config, key, digest, principal, decision, answer) do
    case Admission.claim_once(config.store, config.id, key, digest, principal) do
      :ok when answer == :allow and decision != :deny ->
        :allow

      :ok ->
        {:deny, "Human approval was not granted."}

      {:error, reason} when reason in [:already_used, :idempotency_expired] ->
        invalid()

      {:error, {:receipt_limit, scope}} ->
        {:reject, Modern.approval_capacity_code(), "MCP approval receipt limit reached.",
         %{"scope" => Atom.to_string(scope), "retryable" => true}}

      {:error, _} ->
        {:reject, -32603, "MCP approval could not be consumed.", nil}
    end
  end

  defp input_decision(nil), do: :missing

  defp input_decision(responses) do
    case Map.fetch(responses, @approval) do
      :error -> :missing
      {:ok, %{"action" => "accept", "content" => %{"approve" => true}}} -> :allow
      {:ok, %{"action" => "accept", "content" => %{"approve" => false}}} -> :deny
      {:ok, %{"action" => action}} when action in ["decline", "cancel"] -> :deny
      _ -> :invalid
    end
  end

  defp challenge(token, name, args) do
    {:input_required,
     %{
       "resultType" => "input_required",
       "requestState" => token,
       "inputRequests" => %{
         @approval => %{
           "method" => "elicitation/create",
           "params" => Map.put(Exchange.approval_form(name, args), "mode", "form")
         }
       }
     }}
  end

  defp verify(config, token) when is_binary(token) and byte_size(token) <= @max_token_bytes do
    with [body, mac] <- :binary.split(token, "."),
         {:ok, body} <- Base.url_decode64(body, padding: false),
         {:ok, <<_::256>> = mac} <- Base.url_decode64(mac, padding: false),
         true <- :crypto.hash_equals(mac, signature(config, ["state", body])),
         {:ok, %{"version" => 1} = claims} <- Jason.decode(body),
         true <- Record.exact?(claims, @fields) and Record.timestamp?(claims["expires"]) do
      {:ok, claims}
    else
      _ -> :error
    end
  end

  defp verify(_, _), do: :error

  defp signature(config, parts) do
    data =
      :erlang.term_to_binary(["exagent.mcp.approval", config.store.namespace, config.id | parts])

    :crypto.mac(:hmac, :sha256, config.key, data)
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
  defp invalid, do: {:reject, -32602, "Invalid, expired or used MCP approval state.", nil}
end
