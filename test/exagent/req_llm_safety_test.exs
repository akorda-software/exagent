defmodule ExAgent.ReqLLMSafetyTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Message, Model, ModelRequestParameters, Tool}
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias Message.Part

  defp spec(provider \\ :openai),
    do: %{
      provider: provider,
      id: "safety-fixture",
      capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
    }

  defp model(bodies, opts \\ []) do
    owner = self()
    counter = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

    transport = fn req ->
      index = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(owner, {:request, index})

      {req,
       Req.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(Enum.fetch!(bodies, index))
       )}
    end

    Adapter.new(
      Keyword.merge(
        [
          model: spec(),
          api_key: "synthetic",
          base_url: "https://fixture.invalid/v1",
          http_options: [adapter: ExAgent.Test.ReqTransport.bind(transport)]
        ],
        opts
      )
    )
  end

  defp reply(arguments) do
    %{
      "id" => "safety",
      "model" => "safety-fixture",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{
            "role" => "assistant",
            "content" => nil,
            "tool_calls" => [
              %{
                "id" => "call-1",
                "type" => "function",
                "function" => %{"name" => "effect", "arguments" => arguments}
              }
            ]
          },
          "finish_reason" => "tool_calls"
        }
      ]
    }
  end

  defp final,
    do: %{
      "id" => "safety",
      "model" => "safety-fixture",
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => "done"},
          "finish_reason" => "stop"
        }
      ]
    }

  defp tool do
    owner = self()

    Tool.new(
      name: "effect",
      description: "Synthetic effect",
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object", "additionalProperties" => false},
      call: fn args ->
        send(owner, {:effect, args})
        "ok"
      end
    )
  end

  defp stock(model) do
    ReqLLM.generate_text(model.model, "synthetic",
      api_key: model.api_key,
      base_url: model.base_url,
      max_retries: 0,
      req_http_options: model.http_options
    )
  end

  @tag :req_llm_characterization
  test "stock normalizes both argument roots to objects and flags the invalid array" do
    m = model([reply("[]"), reply("{}")])
    assert {:ok, array} = stock(m)
    assert {:ok, object} = stock(m)
    assert [a] = ReqLLM.Response.tool_calls(array)
    assert [b] = ReqLLM.Response.tool_calls(object)
    assert a.function.arguments == "{}"
    assert b.function.arguments == "{}"
    assert ReqLLM.ToolCall.metadata(a) == %{invalid_arguments: true}
    assert ReqLLM.ToolCall.metadata(b) == %{}
  end

  test "non-object stock tool arguments cannot trigger an empty-object-compatible effect" do
    m = model([reply("[]"), final()])

    assert_raise ArgumentError, ~r/does not support tools/, fn ->
      ExAgent.new(model: m, tools: [tool()])
    end

    assert {:error, _} = ExAgent.run(%{ExAgent.new(model: m) | tools: [tool()]}, "go")
    refute_receive {:effect, _}, 0
    refute_receive {:request, _}, 0
  end

  test "even a valid stock object tool path is unavailable until argument provenance is faithful" do
    m = model([reply("{}"), final()])

    assert_raise ArgumentError, ~r/does not support tools/, fn ->
      ExAgent.new(model: m, tools: [tool()])
    end

    assert {:error, _} = ExAgent.run(%{ExAgent.new(model: m) | tools: [tool()]}, "go")
    refute_receive {:effect, _}, 0
    refute_receive {:request, _}, 0

    assert {:error, _} =
             Model.request(
               m,
               [
                 Message.new_response([
                   %Part.ToolCall{tool_name: "effect", tool_call_id: "call-1", args: "{}"}
                 ])
               ],
               nil,
               %ModelRequestParameters{}
             )

    refute_receive {:request, _}, 0
  end

  test "a text profile sends no reasoning control and takes the catalogue mode" do
    m = model([])
    assert {m.profile, m.reasoning_mode} == {:text_v1, :disabled}

    reasoning =
      Map.put(spec(), :capabilities, %{reasoning: %{enabled: true, thinking: %{supported: true}}})

    assert Adapter.new(model: reasoning, api_key: "synthetic").reasoning_mode == :enabled

    for {opts, message} <- [
          {[reasoning_mode: :disabled], ~r/cannot turn reasoning off/},
          {[reasoning_effort: "low"], ~r/sends no reasoning control/}
        ] do
      assert_raise ArgumentError, message, fn ->
        Adapter.new([model: reasoning, api_key: "synthetic"] ++ opts)
      end
    end

    assert_raise ArgumentError, ~r/reasoning_mode :enabled/, fn ->
      Adapter.new(model: spec(), api_key: "synthetic", reasoning_mode: :enabled)
    end

    anthropic = %{
      m
      | model: Map.put(reasoning, :provider, :anthropic),
        profile: :text_v1,
        reasoning_mode: :enabled
    }

    assert {:error, _} = Model.request(anthropic, [], nil, %ModelRequestParameters{})
    refute_receive {:request, _}, 0
  end

  test "custom Model validation still rejects arrays and accepts valid empty objects" do
    for {args, effect?} <- [{"[]", false}, {"{}", true}] do
      call = %Part.ToolCall{tool_name: "effect", tool_call_id: "call-1", args: args}
      m = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
      assert {:ok, _} = ExAgent.run(ExAgent.new(model: m, tools: [tool()]), "go")
      if effect?, do: assert_receive({:effect, %{}}), else: refute_receive({:effect, _}, 0)
    end
  end

  @tag :req_llm_characterization
  test "stock preserves redacted Anthropic blocks; Messages stores them and the text path stays closed" do
    body = %{
      "id" => "redacted",
      "type" => "message",
      "role" => "assistant",
      "model" => "safety-fixture",
      "content" => [
        %{"type" => "redacted_thinking", "data" => "opaque-redacted-block"},
        %{"type" => "text", "text" => "done"}
      ],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    }

    m = model([body, body, body], model: spec(:anthropic))
    assert {:ok, stock} = stock(m)

    assert [
             %ReqLLM.Message.ContentPart{
               type: :provider_block,
               data: %{"type" => "redacted_thinking", "data" => "opaque-redacted-block"}
             },
             %ReqLLM.Message.ContentPart{type: :text, text: "done"}
           ] = stock.message.content

    assert_receive {:request, 0}
    m = %{m | provider_options: [thinking: %{type: "enabled", budget_tokens: 1024}]}

    assert {:error, _} =
             Model.request(
               m,
               [Message.new_request([%Part.User{content: "go"}])],
               nil,
               %ModelRequestParameters{}
             )

    refute_receive {:request, _}, 0

    # The 2.x text path cannot replay an opaque provider block: it rejects
    # explicitly rather than drop it from the canonical continuation.
    assert {:error, %ExAgent.RequestError{reason: {:unsupported, :response_part}}} =
             Model.request(
               %{m | provider_options: [], profile: :text_v1},
               [Message.new_request([%Part.User{content: "go"}])],
               nil,
               %ModelRequestParameters{}
             )

    assert_receive {:request, 1}

    # The Messages profile stores the block for byte-identical replay.
    assert {:ok, response, _} =
             Model.request(
               %{m | provider_options: []},
               [Message.new_request([%Part.User{content: "go"}])],
               nil,
               %ModelRequestParameters{}
             )

    assert [%{"kind" => "anthropic_redacted", "data" => "opaque-redacted-block"}] =
             response.continuation["reasoning"]

    metadata = response.continuation["message_metadata"]
    refute Map.has_key?(metadata, "anthropic_content_blocks")
    refute Map.has_key?(metadata, "anthropic_content_snapshot")
    assert [_] = :binary.matches(Message.to_json([response]), "opaque-redacted-block")

    assert [%Part.Text{content: "done"}] = response.parts
    assert_receive {:request, 2}
    refute_receive {:request, _}, 0
  end
end
