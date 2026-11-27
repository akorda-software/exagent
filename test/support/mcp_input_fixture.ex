defmodule ExAgent.Test.MCPInputFixture do
  @moduledoc false
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test

  def binding, do: %{endpoint: ref("mcp-endpoint"), principal: ref("mcp-principal")}

  def options(store, durability, id) do
    [
      continuation: %{
        store: store,
        durability: durability,
        id: id,
        expires_at: nil,
        lease_ms: 60_000,
        definition: ref("mcp-agent"),
        policy: ref("mcp-policy"),
        model_ref: ref("mcp-model"),
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]
  end

  def agent(tool) do
    call = %ToolCall{
      tool_name: tool.name,
      tool_call_id: "model-call",
      args: %{"value" => "review"}
    }

    ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done"]}, tools: [tool])
  end

  def accept(id, field, value),
    do: %{id => %{"action" => "accept", "content" => %{field => value}}}

  def reviewer(tool),
    do: [
      tool: tool,
      actor: :host,
      authorize: fn :host, :supply_result, _ -> {:ok, "reviewer"} end
    ]

  defp ref(id), do: %{"id" => id, "version" => "1"}
end
