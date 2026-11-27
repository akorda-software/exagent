defmodule ExAgent.ReqLLMMain.GoogleTest do
  use ExUnit.Case, async: true

  alias ExAgent.Test.MCPHTTPServer
  alias ReqLLM.{Context, Response, ToolCall}

  @model "google:gemini-3.5-flash-lite"

  test "orders same-tool parallel results by call ID inside each exchange (#1281)" do
    {server, opts} =
      fixture(%{
        "content" => %{"role" => "model", "parts" => [%{"text" => "done"}]},
        "finishReason" => "STOP"
      })

    context =
      [Context.user("Look up the first pair")]
      |> Context.new()
      |> exchange([{"a", "first"}, {"b", "second"}])
      |> Context.append(Context.user("Look up the next pair"))
      |> exchange([{"a", "third"}, {"c", "fourth"}])

    assert {:ok, %Response{finish_reason: :stop}} = ReqLLM.generate_text(@model, context, opts)
    assert [%{json: %{"contents" => contents}}] = MCPHTTPServer.journal(server)

    result_order =
      for %{"role" => "user", "parts" => parts} <- contents,
          results =
            for(%{"functionResponse" => %{"response" => %{"value" => value}}} <- parts, do: value),
          results != [],
          do: results

    assert result_order == [["first", "second"], ["third", "fourth"]]
  end

  test "keeps the provider finish on an empty JSON-mode candidate (#1286)" do
    for {raw, normalized} <- [{"MAX_TOKENS", :length}, {"SAFETY", :content_filter}] do
      {server, opts} = fixture(%{"finishReason" => raw, "finishMessage" => "fixture finish"})
      schema = [value: [type: :string, required: true]]

      assert {:ok,
              %Response{
                object: nil,
                finish_reason: ^normalized,
                provider_meta: %{
                  "finish_reason_raw" => ^raw,
                  "finish_message" => "fixture finish"
                }
              }} = ReqLLM.generate_object(@model, "Return a value", schema, opts)

      assert [%{json: %{"generationConfig" => %{"responseMimeType" => "application/json"}}}] =
               MCPHTTPServer.journal(server)
    end
  end

  defp exchange(context, pairs) do
    calls =
      for {id, value} <- pairs, do: ToolCall.new(id, "lookup", Jason.encode!(%{value: value}))

    results =
      for {id, value} <- Enum.reverse(pairs),
          do: Context.tool_result(id, "lookup", %{"value" => value})

    # Keep the caller's array order so this exercises the provider encoder.
    Context.append(context, [Context.assistant("", tool_calls: calls) | results])
  end

  defp fixture(candidate) do
    body = Jason.encode!(%{"candidates" => [candidate]})
    handler = fn _ -> {200, [{"content-type", "application/json"}], body} end
    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler}, id: make_ref())
    base_url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/v1beta")

    {server,
     [
       api_key: "fixture",
       base_url: base_url,
       receive_timeout: 2_000,
       req_http_options: [retry: false]
     ]}
  end
end
