Code.require_file("score_http_server.exs", __DIR__)

defmodule OllamaToolScoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.Test.MCPHTTPServer

  @model "llama3.3"
  @tool "lookup_stock"
  @call_id "call_stock_1"
  @arguments %{"sku" => "RIVET-42", "warehouse" => 3}
  @prompt "Check stock for RIVET-42 at warehouse 3."
  @tool_result "Warehouse 3 has 17 units."
  @answer "RIVET-42 is available in warehouse 3 (17 units)."

  test "a stock Ollama chat calls the tool once and returns the final answer" do
    owner = self()

    lookup = fn args ->
      send(owner, {:stock_lookup, args})
      @tool_result
    end

    server = start_supervised!({MCPHTTPServer, owner: owner, handler: &reply/1})
    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/v1")
    agent = Example.OllamaStock.agent(url, lookup)

    assert {:ok, %{status: :succeeded, output: @answer, tool_calls: 1}} =
             ExAgent.run(agent, @prompt)

    assert {:ok, %{"provider" => "ollama"}} = ExAgent.Model.continuation_binding(agent.model)
    assert_received {:stock_lookup, @arguments}
    refute_received {:stock_lookup, _}

    assert [first, followup] = MCPHTTPServer.journal(server)

    for request <- [first, followup] do
      assert %{method: "POST", path: "/v1/chat/completions", json: %{"model" => @model}} = request
      refute Map.has_key?(request.headers, "authorization")
    end

    assert [%{"content" => @prompt}] =
             Enum.filter(first.json["messages"], &(&1["role"] == "user"))

    assert [
             %{
               "type" => "function",
               "function" => %{
                 "name" => @tool,
                 "parameters" => %{
                   "properties" => %{
                     "arguments" => %{
                       "properties" => %{
                         "sku" => %{"type" => "string"},
                         "warehouse" => %{"type" => "integer"}
                       },
                       "required" => required
                     }
                   }
                 }
               }
             }
           ] = first.json["tools"]

    assert Enum.sort(required) == ["sku", "warehouse"]

    assert [%{"tool_call_id" => @call_id, "content" => @tool_result}] =
             Enum.filter(followup.json["messages"], &(&1["role"] == "tool"))
  end

  defp reply(%{method: "POST", path: "/v1/chat/completions", json: %{"messages" => messages}}) do
    if Enum.any?(messages, &(&1["role"] == "tool")) do
      completion(%{"content" => @answer}, "stop")
    else
      call = %{
        "id" => @call_id,
        "type" => "function",
        "function" => %{
          "name" => @tool,
          "arguments" => Jason.encode!(%{"arguments" => @arguments})
        }
      }

      completion(%{"tool_calls" => [call]}, "tool_calls")
    end
  end

  defp reply(_request), do: {404, [], ""}

  defp completion(message, finish) do
    body = %{
      "id" => "stock_chat",
      "object" => "chat.completion",
      "model" => @model,
      "choices" => [
        %{
          "index" => 0,
          "message" => Map.put(message, "role", "assistant"),
          "finish_reason" => finish
        }
      ]
    }

    {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  end
end
