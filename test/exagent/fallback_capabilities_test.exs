defmodule ExAgent.FallbackCapabilitiesTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Message, Model, ModelRequestParameters, RequestError, Store, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Models.{Fallback, ReqLLM, Test}

  defp gemini(modalities) do
    ReqLLM.new(
      model: %{
        provider: :google,
        id: "gemini-3-pro-preview",
        capabilities: %{tools: %{enabled: true}},
        modalities: %{input: modalities, output: [:text]}
      },
      api_key: "fixture",
      http_options: [
        adapter: ExAgent.Test.ReqTransport.bind(fn _ -> flunk("unexpected HTTP") end)
      ]
    )
  end

  defp bedrock do
    ReqLLM.new(
      model: "amazon_bedrock:amazon.nova-lite-v1:0",
      api_key: "fixture",
      provider_options: [region: "us-east-1"],
      http_options: [
        adapter: ExAgent.Test.ReqTransport.bind(fn _ -> flunk("unexpected HTTP") end)
      ]
    )
  end

  test "even an unselected nested leaf constrains preflight and both direct request modes" do
    owner = self()

    first = %Test{
      script: [
        fn _, _ ->
          send(owner, :dispatched)
          "done"
        end
      ]
    }

    camera = Tool.new(name: "camera", result_mode: :multimodal)

    parts = [
      %{"type" => "image", "media_type" => "image/png", "data" => ExAgent.Test.Image.png_base64()}
    ]

    image = %Part.ToolReturn{
      content: %Tool.Content{parts: parts},
      tool_name: "camera",
      tool_call_id: "c"
    }

    history = [Message.new_request([image])]
    plain = [Message.new_request([%Part.User{content: "go"}])]

    for {last, messages, params, capability} <- [
          {gemini([:text]), plain, %ModelRequestParameters{function_tools: [camera]},
           :image_tool_results},
          {gemini([:text]), history, %ModelRequestParameters{}, :image_tool_results},
          {bedrock(), plain, %ModelRequestParameters{function_tools: [Tool.new(name: "write")]},
           :tools},
          {bedrock(), plain, %ModelRequestParameters{output_tools: [Tool.new(name: "finish")]},
           :tools}
        ] do
      group = Fallback.new(models: [first, Fallback.new(models: [%Test{}, last])])
      error = %RequestError{provider: :fallback, reason: {:unsupported, capability}}
      assert {:error, ^error} = Model.validate_resume(group, messages, nil, params)
      assert {:error, ^error} = Model.request(group, messages, nil, params)
      assert [{:error, ^error}] = Enum.to_list(Model.request_stream(group, messages, nil, params))
      refute_received :dispatched
    end
  end

  test "a capability downgrade with the same binding leaves the approved batch unclaimed" do
    owner = self()

    for {previous, current, result_mode, capability} <- [
          {gemini([:text, :image]), gemini([:text]), :multimodal, :image_tool_results},
          {%Test{}, bedrock(), :json, :tools}
        ] do
      call = %Part.ToolCall{tool_name: "write", tool_call_id: "w", args: %{}}
      first = %Test{script: [{:tool_calls, [call]}, "done"]}
      original = Fallback.new(models: [first, previous])
      changed = Fallback.new(models: [first, current])
      assert Model.continuation_binding(original) == Model.continuation_binding(changed)

      tool =
        Tool.new(
          name: "write",
          requires_approval: true,
          result_mode: result_mode,
          call: fn _, _ ->
            send(owner, :effect)
            {:ok, "done"}
          end
        )

      agent = ExAgent.new(model: original, tools: [tool])
      ref = %{"id" => "sample", "version" => "1"}

      config = %{
        store: Store.scoped(:ets, Atom.to_string(capability)),
        id: "approved",
        definition: ref,
        policy: ref,
        model_ref: ref,
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 30_000,
        model_codec: %{
          dump: fn %{models: [test, _]} -> {:ok, %{"index" => test.index}} end,
          load: fn %{models: [test, other]} = group, %{"index" => i} ->
            {:ok, %{group | models: [%{test | index: i}, other]}}
          end
        }
      }

      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", continuation: config)
      assert {:ok, [pending]} = Continuation.pending(config.store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(config.store, pending, :approve,
                 actor: :ci,
                 authorize: fn _, _, _ -> {:ok, "reviewer"} end
               )

      assert {:ok, before} = Store.load_record(config.store, :agent, config.id)

      other_endpoint = %{gemini([:text, :image]) | base_url: "https://other.invalid"}
      rebound = Fallback.new(models: [first, other_endpoint])

      assert {:error, %{reason: :continuation_model_binding_changed}} =
               ExAgent.resume(%{agent | model: rebound}, ready, continuation: config)

      assert {:ok, ^before} = Store.load_record(config.store, :agent, config.id)

      assert {:error,
              %{
                reason:
                  {:model_request_failed,
                   %RequestError{provider: :fallback, reason: {:unsupported, ^capability}}}
              }} =
               ExAgent.resume(%{agent | model: changed}, ready, continuation: config)

      refute_received :effect
      assert {:ok, ^before} = Store.load_record(config.store, :agent, config.id)
      assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, ready, continuation: config)
      assert_received :effect
      refute_received :effect
    end
  end

  @tag :tmp_dir
  test "direct replay checks current capabilities before consuming the recorded group response",
       %{tmp_dir: dir} do
    path = Path.join(dir, "camera.json")
    first = %Test{label: "recorded"}
    original = Fallback.new(models: [first, gemini([:text, :image])])
    changed = Fallback.new(models: [first, gemini([:text])])
    messages = [Message.new_request([%Part.User{content: "go"}])]
    camera = Tool.new(name: "camera", result_mode: :multimodal)
    {:ok, f} = ExAgent.Fixture.open(path, mode: :record)
    params = %ModelRequestParameters{function_tools: [camera], fixture: f}
    assert {:ok, _, _} = Model.request(original, messages, nil, params)
    assert {:ok, _} = ExAgent.Fixture.close(f)

    {:ok, f} = ExAgent.Fixture.open(path)
    params = %{params | fixture: f}
    error = %RequestError{provider: :fallback, reason: {:unsupported, :image_tool_results}}
    assert {:error, ^error} = Model.request(changed, messages, nil, params)
    assert [{:error, ^error}] = Enum.to_list(Model.request_stream(changed, messages, nil, params))
    assert {:ok, _, _} = Model.request(original, messages, nil, params)
    assert {:ok, %{hits: 1, misses: 0}} = ExAgent.Fixture.close(f)
  end
end
