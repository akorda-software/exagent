defmodule ExAgent.ReqLLMHistoryCodecTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message
  alias ExAgent.Message.Part
  alias ExAgent.Models.ReqLLM.HistoryCodec
  alias ReqLLM.{Context, ToolCall}

  @endpoint "https://models.example/v1"
  @route %{"only" => ["provider-a"]}
  @codec "exagent.arguments/1"
  @signature "A+/b==\r\n\u0000é"

  defp target(profile, provider) do
    %{
      profile: profile,
      provider: provider,
      model: "saved-model",
      endpoint: @endpoint,
      routing: nil,
      reasoning_mode: :disabled,
      reasoning_effort: nil,
      catalogue_reasoning?: false,
      tool_profile?: profile != :text_v1,
      input_modalities: []
    }
  end

  defp legacy(version, provider) do
    %{
      "version" => version,
      "provider" => to_string(provider),
      "model" => "saved-model",
      "endpoint" => @endpoint,
      "message_metadata" => %{"id" => "saved-id"},
      "reasoning_details" => []
    }
  end

  defp v5(target, items) do
    Map.merge(legacy(5, target.provider), %{
      "profile" => to_string(target.profile),
      "reasoning_mode" => to_string(target.reasoning_mode),
      "reasoning_effort" => target.reasoning_effort,
      "routing" => target.routing,
      "arguments_codec" => @codec,
      "reasoning" => items
    })
  end

  defp call do
    %Part.ToolCall{
      tool_name: "old_tool",
      tool_call_id: "call-1",
      args: %{"arguments" => %{"value" => 1}},
      metadata: %{"arguments_codec" => @codec}
    }
  end

  defp saved(parts, continuation) do
    prompt = Message.new_request([%Part.User{content: "go"}])
    response = Message.new_response(parts, continuation: continuation)

    returns =
      for %Part.ToolCall{} = c <- parts do
        Message.new_request([
          %Part.ToolReturn{tool_name: c.tool_name, tool_call_id: c.tool_call_id, content: "ok"}
        ])
      end

    {:ok, history} = [prompt, response | returns] |> Message.to_json() |> Message.from_json()
    history
  end

  defp assistant(%Context{messages: messages}), do: Enum.find(messages, &(&1.role == :assistant))

  test "restored v1–v4 histories bind the historical endpoint, routing and catalogue reasoning" do
    chat = target(:chat_tools_v1, :openai)
    router = %{target(:openrouter_chat_tools_v1, :openrouter) | routing: @route}
    codec = %{"arguments_codec" => @codec}

    cases = [
      {legacy(1, :openai), %{target(:text_v1, :openai) | reasoning_mode: :enabled},
       [%Part.Text{content: "hello"}]},
      {Map.merge(legacy(2, :openai), codec), chat, [call()]},
      {Map.merge(legacy(3, :openai), Map.put(codec, "reasoning_mode", "none")),
       %{chat | catalogue_reasoning?: true}, [call()]},
      {Map.merge(
         legacy(4, :openrouter),
         Map.merge(codec, %{"reasoning_mode" => "disabled", "routing" => @route})
       ), router, [call()]}
    ]

    for {continuation, dest, parts} <- cases do
      history = saved(parts, continuation)
      context = HistoryCodec.context!(history, %{dest | reasoning_effort: "high"}, :reject, %{})
      assert assistant(context).metadata == %{id: "saved-id"}

      if dest.tool_profile? do
        assert [wire] = assistant(context).tool_calls
        assert Jason.decode!(wire.function.arguments) == %{"arguments" => call().args}

        assert {:req_llm_adapter, {:continuation_mismatch, :mode}} =
                 catch_throw(
                   HistoryCodec.context!(
                     history,
                     %{dest | catalogue_reasoning?: !dest.catalogue_reasoning?},
                     :reject,
                     %{}
                   )
                 )
      end

      assert {:req_llm_adapter, {:continuation_mismatch, :target}} =
               catch_throw(HistoryCodec.context!(history, %{dest | endpoint: nil}, :reject, %{}))

      if dest.routing do
        assert {:req_llm_adapter, {:continuation_mismatch, :routing}} =
                 catch_throw(HistoryCodec.context!(history, %{dest | routing: %{}}, :reject, %{}))
      end
    end
  end

  test "v5 replays typed provider items from JSON and strips stateless response ids" do
    for {profile, provider, items} <- [
          {:anthropic_messages_v1, :anthropic,
           [
             %{"kind" => "anthropic_thinking", "text" => "original", "signature" => @signature},
             %{"kind" => "anthropic_redacted", "data" => @signature}
           ]},
          {:openai_responses_v1, :openai,
           [
             %{
               "kind" => "responses_reasoning",
               "id" => "r1",
               "encrypted_content" => @signature,
               "summary" => []
             },
             %{
               "kind" => "responses_reasoning",
               "id" => "r2",
               "encrypted_content" => nil,
               "summary" => []
             }
           ]}
        ] do
      dest = %{target(profile, provider) | reasoning_mode: :enabled, reasoning_effort: "high"}
      cont = Map.put(v5(dest, items), "message_metadata", %{"response_id" => "private"})

      history =
        saved([%Part.Thinking{content: "edited"}, %Part.Text{content: "answer"}, call()], cont)

      message = HistoryCodec.context!(history, dest, :reject, %{}) |> assistant()
      assert [%{text: "answer"}] = message.content
      assert message.metadata == %{}

      case provider do
        :anthropic ->
          assert [
                   %{text: "original", signature: @signature},
                   %{provider_data: %{"data" => @signature}}
                 ] =
                   message.reasoning_details

        :openai ->
          assert [%{signature: @signature, provider_data: %{"id" => "r1"}}] =
                   message.reasoning_details
      end

      changed = %{dest | reasoning_effort: "low"}

      assert {:req_llm_adapter, {:continuation_mismatch, :mode}} =
               catch_throw(HistoryCodec.context!(history, changed, :reject, %{}))

      portable = HistoryCodec.context!(history, changed, :portable, %{}) |> assistant()
      assert [%{text: "answer"}] = portable.content
      assert portable.reasoning_details in [nil, []]
      assert [wire] = portable.tool_calls
      assert ToolCall.metadata(wire) == %{}
      assert Jason.decode!(wire.function.arguments) == %{"arguments" => call().args}
    end
  end

  test "Gemini signatures survive persistence byte for byte and only accompany intact content" do
    dest = %{target(:gemini_v1, :google) | reasoning_mode: :enabled}
    thought = %Part.Thinking{content: "reason", signature: @signature}
    text = %Part.Text{content: "answer", metadata: %{"thought_signature" => "T+/="}}
    call = %{call() | metadata: Map.put(call().metadata, "thought_signature", "C+/=")}
    parts = [thought, text, call]

    items =
      for {index, signature, content} <- [
            {0, @signature, "reason"},
            {1, "T+/=", "answer"},
            {2, "C+/=", nil}
          ] do
        %{
          "kind" => "gemini_signature",
          "part_index" => index,
          "thought_signature" => signature,
          "content_sha256" =>
            if(content, do: Base.encode16(:crypto.hash(:sha256, content), case: :lower))
        }
      end

    assert HistoryCodec.gemini_items!(parts, :enabled) == items
    cont = v5(dest, items)

    native = fn parts ->
      saved(parts, cont) |> HistoryCodec.context!(dest, :reject, %{}) |> assistant()
    end

    message = native.(parts)
    assert [%{signature: @signature, text: "reason"}] = message.reasoning_details
    assert [%{metadata: %{thought_signature: "T+/="}}] = message.content
    assert [wire] = message.tool_calls
    assert ToolCall.metadata(wire)[:thought_signature] == "C+/="

    edited = native.([%{thought | content: "rewritten"}, %{text | content: "edited"}, call])
    assert edited.reasoning_details == []
    assert [%{text: "edited", metadata: %{}}] = edited.content
    refute Map.has_key?(hd(edited.content).metadata, :thought_signature)

    assert {:req_llm_adapter, :invalid_history} =
             catch_throw(native.([%{thought | signature: @signature <> " "}, text, call]))

    unsigned = call()

    assert {:req_llm_adapter, :invalid_history} =
             catch_throw(
               HistoryCodec.context!(saved([unsigned], v5(dest, [])), dest, :reject, %{})
             )

    assert {:req_llm_adapter, {:unsupported, :response_part}} =
             catch_throw(HistoryCodec.gemini_items!([unsigned], :enabled))
  end

  test "matching empty Gemini signatures cannot authorize native replay" do
    dest = %{target(:gemini_v1, :google) | reasoning_mode: :enabled}
    call = %{call() | metadata: Map.put(call().metadata, "thought_signature", "")}

    items = [
      %{
        "kind" => "gemini_signature",
        "part_index" => 0,
        "thought_signature" => "",
        "content_sha256" => nil
      }
    ]

    assert {:req_llm_adapter, :invalid_history} =
             catch_throw(
               HistoryCodec.context!(saved([call], v5(dest, items)), dest, :reject, %{})
             )

    assert {:req_llm_adapter, {:unsupported, :response_part}} =
             catch_throw(HistoryCodec.gemini_items!([call], :enabled))
  end

  test "both policies enforce the R1.2 history markers and object arguments before stock projection" do
    dest = target(:chat_tools_v1, :openai)
    cont = v5(dest, [])

    for {policy, target} <- [{:reject, dest}, {:portable, %{dest | endpoint: nil}}] do
      for {part, continuation, reason} <- [
            {call(), Map.put(cont, "arguments_codec", nil), {:unsupported, :tool_history_codec}},
            {%{call() | metadata: %{}}, cont, {:unsupported, :tool_history_codec}},
            {%{call() | args: "raw"}, cont, :invalid_tool_history}
          ] do
        assert {:req_llm_adapter, ^reason} =
                 catch_throw(
                   HistoryCodec.context!(saved([part], continuation), target, policy, %{})
                 )
      end
    end

    history = saved([%{call() | metadata: %{}}], nil)
    context = HistoryCodec.context!(history, dest, :portable, %{"other_tool" => %{}})

    assert [
             %{role: :system},
             %{role: :user},
             %{role: :assistant, tool_calls: [wire]},
             %{role: :tool}
           ] = context.messages

    assert Jason.decode!(wire.function.arguments) == %{"arguments" => call().args}
  end

  test "native and portable replay preserve the separate argument codecs after JSON restore" do
    dest = target(:chat_tools_v1, :openai)

    raw = %{
      call()
      | tool_call_id: "raw_1",
        args: %{"value" => 7},
        metadata: %{"arguments_codec" => "exagent.raw_arguments/1"}
    }

    valid = %{call() | args: %{"value" => 8}}

    for {continuation, target, policy} <- [
          {v5(dest, []), dest, :reject},
          {v5(dest, []), %{dest | endpoint: nil}, :portable},
          {nil, dest, :portable}
        ] do
      history = saved([raw, valid], continuation)
      assert [%Message.Request{}, %Message.Response{parts: [^raw, ^valid]} | _] = history
      projected = HistoryCodec.context!(history, target, policy, %{})

      assert Enum.map(assistant(projected).tool_calls, & &1.function.arguments) ==
               [~s({"value":7}), ~s({"arguments":{"value":8}})]
    end
  end

  test "plain Chat thinking survives saved history and is omitted from native and portable requests" do
    dest = target(:chat_tools_v1, :vllm)
    foreign = %{dest | endpoint: "https://other.example/v1"}
    thinking = %Part.Thinking{content: "Consider the available tools."}
    text = %Part.Text{content: "Looked up the value."}
    history = saved([thinking, text, call()], v5(dest, []))

    assert [_, %Message.Response{parts: [^thinking, ^text, %Part.ToolCall{}]}, _] = history

    assert {:req_llm_adapter, {:continuation_mismatch, :target}} =
             catch_throw(HistoryCodec.context!(history, foreign, :reject, %{}))

    for {target, policy} <- [{dest, :reject}, {foreign, :portable}] do
      assert %{
               content: [%{type: :text, text: "Looked up the value."}],
               tool_calls: [%{id: "call-1", function: %{arguments: args}}],
               reasoning_details: details
             } = history |> HistoryCodec.context!(target, policy, %{}) |> assistant()

      assert Jason.decode!(args) == %{"arguments" => call().args}
      assert details in [nil, []]
    end
  end

  test "native Chat history still rejects signed thinking and opaque details" do
    dest = target(:chat_tools_v1, :vllm)
    continuation = v5(dest, [])

    detail = %{
      "text" => nil,
      "signature" => @signature,
      "encrypted" => true,
      "provider" => "vllm",
      "format" => "opaque",
      "index" => 0,
      "provider_data" => %{}
    }

    for {parts, binding} <- [
          {[%Part.Thinking{content: "signed", signature: @signature}, call()], continuation},
          {[call()], Map.put(continuation, "reasoning_details", [detail])}
        ] do
      assert {:req_llm_adapter, {:unsupported, :request_part}} =
               catch_throw(HistoryCodec.context!(saved(parts, binding), dest, :reject, %{}))
    end
  end
end
