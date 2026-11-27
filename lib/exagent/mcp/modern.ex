defmodule ExAgent.MCP.Modern do
  @moduledoc false
  alias ExAgent.MCP.{Input, Protocol, Routing, Server}

  @version "2026-07-28"
  @protocol_key "io.modelcontextprotocol/protocolVersion"
  @client_info "io.modelcontextprotocol/clientInfo"
  @client_capabilities "io.modelcontextprotocol/clientCapabilities"
  @server_info "io.modelcontextprotocol/serverInfo"

  def version, do: @version
  def header_mismatch_code, do: -32020
  def unsupported_version_code, do: -32022
  def approval_capacity_code, do: -32040
  def unconfirmed_effect_code, do: 10_001

  def request_params(params, tasks? \\ false, input? \\ false) do
    capabilities =
      if tasks?, do: %{"extensions" => %{Protocol.tasks_extension() => %{}}}, else: %{}

    capabilities =
      if input?, do: Map.put(capabilities, "elicitation", %{"form" => %{}}), else: capabilities

    Map.put(params, "_meta", %{
      @protocol_key => @version,
      @client_info => %{"name" => "exagent", "version" => Protocol.client_version()},
      @client_capabilities => capabilities
    })
  end

  def result(result) do
    info = %{"name" => "ExAgent", "version" => Protocol.client_version()}

    result
    |> Map.put_new("resultType", "complete")
    |> Map.update("_meta", %{@server_info => info}, &Map.put(&1, @server_info, info))
  end

  def cacheable_result(result) do
    result |> Map.merge(%{"ttlMs" => 0, "cacheScope" => "private"}) |> result()
  end

  def complete(%{"resultType" => "complete"} = result), do: {:ok, result}

  def complete(%{"resultType" => type}) when is_binary(type),
    do: {:error, :unsupported_result_type}

  def complete(_), do: {:error, :invalid_jsonrpc}

  def negotiate(%{"supportedVersions" => versions, "capabilities" => caps})
      when is_list(versions) and versions != [] and is_map(caps) do
    cond do
      not Enum.all?(versions, &is_binary/1) -> {:error, :invalid_discovery}
      @version in versions -> :ok
      true -> {:error, :unsupported_protocol_version}
    end
  end

  def negotiate(_), do: {:error, :invalid_discovery}

  def validate(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = message, headers)
      when is_binary(method) and (is_binary(id) or is_integer(id)) and
             not is_map_key(message, "result") and not is_map_key(message, "error") do
    params = message["params"]

    with :ok <- Routing.check_required(headers, method),
         {:ok, version} <- request_version(params),
         :ok <- Routing.check_standard(headers, method, params, version),
         :ok <- supported(version),
         :ok <- request_context(method, params) do
      :ok
    else
      :header_mismatch ->
        {:error, header_mismatch(id)}

      :invalid_params ->
        {:error, Server.error(id, -32602, "Invalid request metadata or parameters")}

      :unsupported_version ->
        error = Server.error(id, unsupported_version_code(), "Unsupported protocol version")

        {:error,
         put_in(error, ["error", "data"], %{
           "requested" => version(params),
           "supported" => [@version]
         })}
    end
  end

  def validate(_, _), do: {:error, Server.error(nil, -32600, "Invalid Request")}

  def header_mismatch(id),
    do:
      Server.error(
        id,
        header_mismatch_code(),
        "MCP routing headers do not match the request (#{@version})"
      )

  defp request_version(params) do
    case version(params) do
      value when is_binary(value) -> {:ok, value}
      _ -> :invalid_params
    end
  end

  defp version(%{"_meta" => meta}) when is_map(meta), do: meta[@protocol_key]
  defp version(_), do: nil

  def form_capability(params),
    do: get_in(params, ["_meta", @client_capabilities, "elicitation"])

  defp request_context(method, %{"_meta" => %{@client_capabilities => caps}} = params)
       when is_map(caps) do
    if method == "tools/call" do
      if Input.request?(params), do: :ok, else: :invalid_params
    else
      if Map.has_key?(params, "inputResponses") or Map.has_key?(params, "requestState"),
        do: :invalid_params,
        else: :ok
    end
  end

  defp request_context(_, _), do: :invalid_params

  defp supported(@version), do: :ok
  defp supported(_), do: :unsupported_version
end
