defmodule ExAgent.MCP.StreamableHTTP.Message do
  @moduledoc false

  alias ExAgent.MCP.Protocol

  def decode(bytes, expected_id) do
    case Jason.decode(bytes, objects: :ordered_objects) do
      {:ok, value} ->
        with {:ok, message} <- Protocol.unique_objects(value), do: classify(message, expected_id)

      _ ->
        {:error, :invalid_jsonrpc}
    end
  rescue
    _ -> {:error, :invalid_jsonrpc}
  end

  defp classify(%{"jsonrpc" => "2.0"} = message, expected) do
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
            {:error, {:jsonrpc_error, code}}

          _ ->
            {:error, :invalid_jsonrpc}
        end

      true ->
        {:error, :invalid_jsonrpc}
    end
  end

  defp classify(_, _), do: {:error, :invalid_jsonrpc}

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
        {:control, %{"jsonrpc" => "2.0", "id" => message["id"], "result" => %{}}}

      true ->
        {:control,
         %{
           "jsonrpc" => "2.0",
           "id" => message["id"],
           "error" => %{"code" => -32601, "message" => "Method not found"}
         }}
    end
  end

  def initialize(result) do
    with {:ok, _} <- ExAgent.MCP.Protocol.initialize_result(result, ["2025-06-18"]), do: :ok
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
