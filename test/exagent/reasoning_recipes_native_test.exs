defmodule ExAgent.ReasoningRecipesNativeTest do
  use ExUnit.Case, async: true
  alias ExAgent.Test.{DocumentationSnippet, ReqTransport}

  test "one Anthropic request enables adaptive thinking and returns the visible answer" do
    owner = self()

    transport = fn req ->
      send(owner, {:request, Jason.decode!(IO.iodata_to_binary(req.body))})

      body = %{
        type: "message",
        id: "m1",
        role: "assistant",
        model: "claude-haiku-5-5",
        stop_reason: "end_turn",
        content: [%{type: "text", text: "24"}],
        usage: %{input_tokens: 20, output_tokens: 5}
      }

      {req,
       Req.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(body)
       )}
    end

    snippet =
      DocumentationSnippet.block("docs/guides/recipes/reasoning.md", "## Use native reasoning")

    opts = [
      api_key: "fixture",
      base_url: "https://fixture.invalid",
      http_options: [adapter: ReqTransport.bind(transport)]
    ]

    assert {{:ok, %{output: "24", request_count: 1}}, _} =
             DocumentationSnippet.eval(snippet, prompt: "Solve", transport_options: opts)

    assert_received {:request, %{"thinking" => %{"type" => "adaptive"}}}
    refute_received {:request, _}
  end
end
