defmodule ExAgent.MCP.StreamableHTTP.Message do
  @moduledoc false

  alias ExAgent.MCP.Protocol

  def decode(bytes, expected_id, negotiate? \\ false) do
    case Jason.decode(bytes, objects: :ordered_objects) do
      {:ok, value} ->
        with {:ok, message} <- Protocol.unique_objects(value),
             do: classify(message, expected_id, negotiate?)

      _ ->
        {:error, :invalid_jsonrpc}
    end
  rescue
    _ -> {:error, :invalid_jsonrpc}
  end

  defp classify(%{"jsonrpc" => "2.0"} = message, expected, negotiate?) do
    cond do
      Map.has_key?(message, "method") ->
        control(message)

      message["id"] !== expected ->
        {:error, :response_id_mismatch}

      Map.has_key?(message, "result") and not Map.has_key?(message, "error") and
          is_map(message["result"]) ->
        {:result, message["result"]}

      Map.has_key?(message, "error") and not Map.has_key?(message, "result") ->
        case message["error"] do
          %{"code" => code, "message" => text} when is_integer(code) and is_binary(text) ->
            # Server data/strings can contain credentials. Expose only the code.
            {:error, error_code(message["error"], negotiate?)}

          _ ->
            {:error, :invalid_jsonrpc}
        end

      true ->
        {:error, :invalid_jsonrpc}
    end
  end

  defp classify(_, _, _), do: {:error, :invalid_jsonrpc}

  defp error_code(%{"code" => -32022, "data" => %{"supported" => versions}}, true)
       when is_list(versions) do
    legacy = Enum.find(Protocol.legacy_http_versions(), &(&1 in versions))
    {:unsupported_protocol_version, if(Enum.all?(versions, &is_binary/1), do: legacy)}
  end

  defp error_code(%{"code" => code}, _), do: {:jsonrpc_error, code}

  defp control(message) do
    valid =
      is_binary(message["method"]) and
        is_map(Map.get(message, "params", %{})) and
        not Map.has_key?(message, "result") and not Map.has_key?(message, "error")

    cond do
      not valid ->
        {:error, :invalid_jsonrpc}

      message["method"] == "notifications/tools/list_changed" and
          not Map.has_key?(message, "id") ->
        :catalogue_changed

      not Map.has_key?(message, "id") ->
        :notification

      not (is_integer(message["id"]) or is_binary(message["id"])) ->
        {:error, :invalid_jsonrpc}

      message["method"] == "ping" ->
        {:control, Protocol.server_request_response(:ping, message["id"])}

      true ->
        {:control, Protocol.server_request_response(:unsupported_request, message["id"])}
    end
  end

  def tools(%{"tools" => tools} = result, limit) when is_list(tools) do
    cond do
      not (is_nil(result["nextCursor"]) or is_binary(result["nextCursor"])) ->
        {:error, :invalid_tools}

      length(tools) > limit ->
        {:error, :discovery_limit}

      not Enum.all?(tools, &tool?/1) ->
        {:error, :invalid_tools}

      length(Enum.uniq_by(tools, & &1["name"])) != length(tools) ->
        {:error, :invalid_tools}

      true ->
        {:ok, result}
    end
  end

  def tools(_, _), do: {:error, :invalid_tools}

  defp tool?(%{"name" => name, "inputSchema" => _} = spec),
    do:
      is_binary(name) and name != "" and
        (is_nil(spec["description"]) or is_binary(spec["description"]))

  defp tool?(_), do: false
end
