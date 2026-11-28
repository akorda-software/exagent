defmodule ExAgent.ReqLLMBedrockTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias ExAgent.{Message, ModelRequestParameters, RequestError, Tool}
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Test.ReqTransport
  alias ReqLLM.Providers.AmazonBedrock

  @id "anthropic.claude-3-haiku-20240307-v1:0"
  @model "amazon_bedrock:" <> @id
  @region "us-west-2"
  @provider_options [
    use_converse: true,
    region: @region,
    access_key_id: "TESTACCESS",
    secret_access_key: "fixture-secret"
  ]
  @schema %{
    "type" => "object",
    "properties" => %{"arguments" => %{"type" => "object"}},
    "required" => ["arguments"],
    "additionalProperties" => false
  }

  # AWS Converse, ToolUseBlock and ToolResultBlock. The adapter replaces only
  # HTTP delivery, after stock constructs the regional URL and signs the body.
  # https://docs.aws.amazon.com/bedrock/latest/APIReference/API_runtime_Converse.html
  defp request(response, context \\ "use echo", status \\ 200) do
    assert Code.ensure_loaded?(AWSAuth.Req)
    owner = self()

    transport =
      ReqTransport.bind(fn req ->
        send(
          owner,
          {:wire, req.url, Req.Request.get_header(req, "authorization"), Jason.decode!(req.body)}
        )

        {req,
         Req.Response.new(
           status: status,
           headers: [{"content-type", "application/json"}],
           body: response
         )}
      end)

    tool =
      ReqLLM.Tool.new!(
        name: "echo",
        description: "Echo",
        parameter_schema: @schema,
        callback: fn _ -> flunk("unexpected effect") end
      )

    ReqLLM.generate_text(@model, context,
      provider_options: @provider_options,
      tools: [tool],
      max_retries: 0,
      json_repair: false,
      req_http_options: [adapter: transport]
    )
  end

  defp turn(
         blocks,
         stop \\ "tool_use",
         usage \\ %{inputTokens: 7, outputTokens: 2, totalTokens: 9}
       ) do
    Jason.encode!(%{
      output: %{message: %{role: "assistant", content: blocks}},
      stopReason: stop,
      usage: usage,
      metrics: %{latencyMs: 1}
    })
  end

  defp call(id, input), do: %{toolUse: %{toolUseId: id, name: "echo", input: input}}

  defp wire do
    assert_receive {:wire, url, [signature], payload}
    assert url.host == "bedrock-runtime.us-west-2.amazonaws.com"
    assert url.path == "/model/#{@id}/converse"

    assert signature =~
             ~r/^AWS4-HMAC-SHA256 Credential=TESTACCESS\/\d{8}\/us-west-2\/bedrock\/aws4_request,/

    payload
  end

  test "a single enveloped call and its matching result survive the signed stock round trip" do
    args = %{"text" => "ok"}
    input = %{"arguments" => args}
    assert {:ok, response} = request(turn([call("id-1", input)]))

    assert [%{"toolSpec" => %{"inputSchema" => %{"json" => @schema}}}] =
             wire()["toolConfig"]["tools"]

    assert response.finish_reason == :tool_calls
    assert [tool_call] = ReqLLM.Response.tool_calls(response)
    assert Envelope.decode!(tool_call) == {args, "exagent.arguments/1"}
    assert tool_call.id == "id-1"
    assert %{input_tokens: 7, output_tokens: 2} = ReqLLM.Response.usage(response)

    context =
      ReqLLM.Context.append(
        response.context,
        ReqLLM.Context.tool_result(tool_call.id, "echo", "ok")
      )

    assert {:ok, final} = request(turn([%{text: "done"}], "end_turn"), context)
    assert final.finish_reason == :stop
    assert ReqLLM.Response.text(final) == "done"

    assert [
             _,
             %{
               "role" => "assistant",
               "content" => [%{"toolUse" => %{"toolUseId" => "id-1", "input" => ^input}}]
             },
             %{
               "role" => "user",
               "content" => [
                 %{"toolResult" => %{"toolUseId" => "id-1", "content" => [%{"text" => "ok"}]}}
               ]
             }
           ] = wire()["messages"]
  end

  test "Converse loses a duplicate envelope key, a distinct ID and server ownership" do
    block = call("id-1", %{"arguments" => %{}})
    valid = turn([block])

    malformed =
      String.replace(
        valid,
        ~s("input":{"arguments":{}),
        ~s("input":{"arguments":{},"arguments":{})
      )

    assert malformed != valid

    assert {:ok, control} = request(valid)
    assert [expected] = ReqLLM.Response.tool_calls(control)
    assert Envelope.decode!(expected) == {%{}, "exagent.arguments/1"}

    for body <- [
          malformed,
          turn([block, put_in(block.toolUse.toolUseId, "id-2")]),
          turn([put_in(block, [:toolUse, :type], "server_tool_use")])
        ] do
      assert {:ok, response} = request(body)
      assert ReqLLM.Response.tool_calls(response) == [expected]
      assert response.provider_meta == control.provider_meta
      assert response.message == control.message
    end
  end

  test "missing or incomplete inputs and terminal length cannot authorize a tool" do
    for input <- [nil, ~s({"arguments":{)] do
      assert {:ok, response} = request(turn([call("id-1", input)]))
      assert [tool_call] = ReqLLM.Response.tool_calls(response)

      assert catch_throw(Envelope.decode!(tool_call)) ==
               {:req_llm_adapter, :invalid_tool_arguments}
    end

    for input <- [%{}, %{"arguments" => nil}] do
      assert {:ok, response} = request(turn([call("id-1", input)]))
      assert [tool_call] = ReqLLM.Response.tool_calls(response)
      assert Envelope.decode!(tool_call) == {input, "exagent.raw_arguments/1"}
    end

    for reason <- ["max_tokens", "model_context_window_exceeded"] do
      assert {:ok, response} = request(turn([call("id-1", %{"arguments" => %{}})], reason))
      assert response.finish_reason == :length
    end
  end

  test "ConverseStream produces identical public chunks for server-owned and local tools" do
    assert Code.ensure_loaded?(AWSAuth.EventStream)
    {:ok, model} = ReqLLM.model(@model)
    {:ok, context} = ReqLLM.Context.normalize("go")

    assert {:ok, req} =
             AmazonBedrock.attach_stream(
               model,
               context,
               [provider_options: @provider_options],
               ReqLLM.Finch
             )

    assert req.host == "bedrock-runtime.us-west-2.amazonaws.com"
    assert req.path == "/model/#{@id}/converse-stream"

    assert Enum.any?(req.headers, fn {key, value} ->
             String.downcase(key) == "authorization" and
               String.starts_with?(value, "AWS4-HMAC-SHA256 ")
           end)

    # The AWS EventStream encoder supplies frame lengths, header types and CRCs.
    # Only stock parses and decodes the bytes.
    headers =
      Enum.map_join(
        [
          {":message-type", "event"},
          {":event-type", "contentBlockStart"},
          {":content-type", "application/json"}
        ],
        fn {k, v} ->
          AWSAuth.EventStream.encode_string_header(k, v)
        end
      )

    chunks = fn tool ->
      data = Jason.encode!(%{contentBlockIndex: 0, start: %{toolUse: tool}})
      frame = AWSAuth.EventStream.encode_message(headers, data)
      assert {:ok, [event], ""} = AmazonBedrock.parse_stream_protocol(frame, "")
      AmazonBedrock.decode_stream_event(event, model, AmazonBedrock.init_stream_state(model))
    end

    local = %{toolUseId: "id-1", name: "echo"}
    assert {[%ReqLLM.StreamChunk{type: :tool_call, name: "echo"}], _} = control = chunks.(local)
    assert chunks.(Map.put(local, :type, "server_tool_use")) == control
  end

  test "HTTP 400 input length is classifiable but unrelated validation and quota errors remain generic" do
    for {status, msg, reason} <- [
          {400, "Input is too long for requested model.", :context_overflow},
          {400, "Malformed input request.", :model_request_failed},
          {429, "Too many requests.", :model_request_failed}
        ] do
      assert {:error, %{status: ^status} = error} =
               request(Jason.encode!(%{message: msg}), "go", status)

      assert {^reason, nil} = Adapter.ContextOverflow.classify(error, :amazon_bedrock)
    end
  end

  test "buffered Bedrock text keeps a missing token dimension unknown" do
    # Nova uses Converse even for text. The stock formatter fills omitted
    # input/output fields with zero without publishing presence flags.
    body = turn([%{text: "done"}], "end_turn", %{inputTokens: 7})

    transport =
      ReqTransport.bind(fn req ->
        assert String.ends_with?(req.url.path, "/converse")
        assert req.url.host == "bedrock-runtime.#{@region}.amazonaws.com"

        {req,
         Req.Response.new(
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: body
         )}
      end)

    model =
      Adapter.new(
        model: "amazon_bedrock:amazon.nova-lite-v1:0",
        api_key: "fixture",
        provider_options: [region: @region],
        http_options: [adapter: transport]
      )

    messages = [Message.new_request([%Message.Part.User{content: "go"}])]
    assert {:ok, response, _} = Adapter.request(model, messages, nil, %ModelRequestParameters{})
    assert response.usage.input_tokens == 7
    assert response.usage.output_tokens == nil
    assert response.usage.accounting["quality"] == "normalized"
    assert response.usage.accounting["availability"]["output"] == "unavailable"
  end

  test "ExAgent rejects Bedrock Converse tools before transport, effect, stream or resume" do
    model =
      Adapter.new(
        model: "amazon_bedrock:amazon.nova-lite-v1:0",
        api_key: "fixture",
        provider_options: [region: @region],
        http_options: [adapter: ReqTransport.bind(fn _ -> flunk("unexpected HTTP") end)]
      )

    tool = Tool.new(name: "echo", call: fn _, _ -> flunk("unexpected effect") end)
    assert model.profile == :text_v1
    refute Adapter.profile(model).supports_tools

    assert_raise ArgumentError,
                 ~r/Bedrock Converse.*merge parallel calls.*#amazon-bedrock-converse/,
                 fn ->
                   ExAgent.new(model: model, tools: [tool])
                 end

    messages = [Message.new_request([%Message.Part.User{content: "go"}])]
    params = %ModelRequestParameters{function_tools: [tool]}

    assert {:error, %RequestError{reason: {:unsupported, :tools}}} =
             Adapter.request(model, messages, nil, params)

    assert {:error, %RequestError{reason: {:unsupported, :tools}}} =
             Adapter.validate_resume(model, messages, nil, params)

    assert {:error, %RequestError{reason: {:unsupported, :streaming}}} =
             Adapter.request_stream(model, messages, nil, params)

    assert {:ok, nil} = Adapter.continuation_binding(model)
  end
end
