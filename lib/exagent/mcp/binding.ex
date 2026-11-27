defmodule ExAgent.MCP.Binding do
  @moduledoc false
  alias ExAgent.Continuation.Record
  alias ExAgent.MCP.{Modern, Protocol}

  # Host references declare stable identities; they neither authenticate the
  # peer nor prove that two credentials belong to the same principal.
  def from_options(opts) do
    case Keyword.get(opts, :continuation_binding) do
      nil ->
        {:ok, :unbound}

      %{endpoint: endpoint, principal: principal} = identity
      when map_size(identity) == 2 or
             (map_size(identity) == 3 and is_map_key(identity, :protocol_version)) ->
        with true <- Record.reference?(endpoint) and Record.reference?(principal),
             {:ok, transport, protocol, target} <- target(opts, identity) do
          descriptor = %{
            "binding_version" => 1,
            "adapter" => "mcp",
            "endpoint" => endpoint,
            "principal" => principal,
            "transport" => transport,
            "protocol_version" => protocol
          }

          descriptor = if target, do: Map.put(descriptor, "target_hash", target), else: descriptor
          if valid?(descriptor), do: {:ok, descriptor}, else: invalid()
        else
          _ -> invalid()
        end

      _ ->
        invalid()
    end
  rescue
    _ -> invalid()
  end

  # Stdio pins one revision per bound client: `2025-06-18` unless the host names
  # another supported one, e.g. 2024-11-05 to restore a 2.x record. HTTP binds the
  # preferred profile until the first HTTP negotiation confirms one.
  defp target(opts, identity) do
    case {opts[:transport], Map.fetch(identity, :protocol_version)} do
      {:streamable_http, :error} ->
        with {:ok, url} <- public_url(opts[:url]) do
          protocol = Keyword.get(opts, :protocol_version, Modern.version())
          {:ok, "streamable_http", protocol, hash(url)}
        else
          _ -> invalid()
        end

      {:streamable_http, _} ->
        invalid()

      {_, :error} ->
        {:ok, "stdio", Protocol.stdio_protocol_version(), nil}

      {_, {:ok, version}} ->
        if version in Protocol.stdio_protocol_versions(),
          do: {:ok, "stdio", version, nil},
          else: invalid()
    end
  end

  # URI syntax aliases only. No IO, DNS equivalence, path/query normalization,
  # credential hashing or peer-supplied identity participates in authority.
  defp public_url(url) when is_binary(url) and byte_size(url) <= 8_192 do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, userinfo: nil, query: nil, fragment: nil} = uri
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, URI.to_string(%{uri | host: String.downcase(host), path: uri.path || "/"})}

      _ ->
        invalid()
    end
  end

  defp public_url(_), do: invalid()

  def protocol(:unbound, _), do: :unbound
  def protocol(binding, version), do: %{binding | "protocol_version" => version}

  def with_output_schema(:unbound, _), do: :unbound

  def with_output_schema(binding, schema) do
    {:ok, digest} = Record.digest(schema)
    Map.put(binding, "output_schema_hash", digest)
  end

  def without_output_schema(binding) when is_map(binding),
    do: Map.delete(binding, "output_schema_hash")

  def without_output_schema(binding), do: binding

  def valid?(data) do
    is_map(data) and
      Record.exact?(
        Map.drop(data, ["remote_name", "output_schema_hash"]),
        ~w(binding_version adapter endpoint principal transport protocol_version) ++
          if(data["transport"] == "streamable_http", do: ["target_hash"], else: [])
      ) and
      data["binding_version"] === 1 and data["adapter"] === "mcp" and
      (not Map.has_key?(data, "remote_name") or
         (Record.text?(data["remote_name"]) and byte_size(data["remote_name"]) <= 128)) and
      (not Map.has_key?(data, "output_schema_hash") or hash?(data["output_schema_hash"])) and
      Record.reference?(data["endpoint"]) and Record.reference?(data["principal"]) and
      case data["transport"] do
        "stdio" ->
          data["protocol_version"] in Protocol.stdio_protocol_versions()

        "streamable_http" ->
          data["protocol_version"] in Protocol.http_protocol_versions() and
            hash?(data["target_hash"])

        _ ->
          false
      end
  rescue
    _ -> false
  end

  defp hash(value), do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
  defp hash?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)
  defp invalid, do: {:error, :invalid_mcp_continuation_binding}
end
