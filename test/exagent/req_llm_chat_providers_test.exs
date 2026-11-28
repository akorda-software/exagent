defmodule ExAgent.ReqLLMChatProvidersTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Message, Model, RequestError, RunError, Store, Tool}
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Test.MCPHTTPServer

  @models [
    ollama: "llama3.3",
    lmstudio: "qwen/qwen3-coder-30b",
    vllm: "fixture-local",
    groq: "llama-3.3-70b-versatile",
    deepseek: "deepseek-flash",
    mistral: "devstral-medium-latest",
    xai: "grok-4-fast-non-reasoning"
  ]
  @schema %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "integer", "minimum" => 1}},
    "required" => ["value"],
    "additionalProperties" => false
  }
  @arguments %{"value" => 7}
  @enveloped ~s({"arguments":{"value":7}})
  @argument_models @models ++ [openai: "fixture-openai-chat"]
  @duplicate_arguments [
    ~s({"arguments":{"value":9},"arguments":{"value":8}}),
    ~s({"arguments":{"value":9,"value":8}})
  ]
  @invalid_arguments [
    ~s({"arguments":{"value":7}),
    ~s({"value":7}),
    "",
    "{}",
    "[]",
    "null",
    ~s({"arguments":[]}),
    ~s({"arguments":null})
  ]
  @tool_ids ["callAA001", "callBB002"]
  @recording_path Path.expand("../fixtures/req_llm_chat_provider_requests.ndjson", __DIR__)
  @external_resource @recording_path
  @recordings Map.new(File.stream!(@recording_path), fn line ->
                %{"provider" => provider, "mode" => mode, "bodies" => bodies} =
                  Jason.decode!(line)

                {{provider, mode}, bodies}
              end)

  for {provider, id} <- @models, mode <- [:buffered, :stream] do
    @provider provider
    @id id
    @mode mode

    test "#{provider} #{mode} keeps the envelope, distinct calls and terminal" do
      for ids <- [Enum.take(@tool_ids, 1), @tool_ids] do
        completion = {:tools, Enum.map(ids, &{&1, @enveloped}), "tool_calls"}
        {server, url} = serve(@mode, @id, [completion, :done])
        model = adapter(@provider, @id, url)

        assert model.profile == :chat_tools_v1
        assert %{supports_tools: true, supports_json_schema_output: false} = Model.profile(model)

        agent = ExAgent.new(model: model, tools: [effect()], model_settings: [max_tokens: 64])
        result = run(agent, @mode)

        assert %{status: :succeeded, output: "done", tool_calls: count} = result
        assert count == length(ids)

        assert [
                 %Message.Response{finish_reason: :tool_calls, parts: calls},
                 %Message.Response{finish_reason: :stop}
               ] = Enum.filter(result.new_messages, &match?(%Message.Response{}, &1))

        assert Enum.map(calls, & &1.tool_call_id) == ids

        for id <- ids do
          assert_received {:effect, ^id, @arguments}
        end

        refute_received {:effect, _, _}

        assert [initial, followup] = MCPHTTPServer.journal(server)
        assert_tool_request(initial, @provider, @mode)
        assert_tool_request(followup, @provider, @mode)

        assert [assistant] = Enum.filter(followup.json["messages"], &(&1["role"] == "assistant"))

        assert Enum.map(assistant["tool_calls"], &{&1["id"], &1["function"]["arguments"]}) ==
                 Enum.map(ids, &{&1, @enveloped})

        returns = Enum.filter(followup.json["messages"], &(&1["role"] == "tool"))

        assert Enum.map(returns, &{&1["tool_call_id"], &1["content"]}) ==
                 Enum.map(ids, &{&1, "receipt"})

        if length(ids) == 2 do
          assert_recording(@provider, @mode, [initial, followup])
        end
      end
    end
  end

  for {provider, id} <- @argument_models, delivery <- [:buffered, :stream, :single_delta] do
    @provider provider
    @id id
    @delivery delivery

    test "#{provider} #{delivery} rejects malformed arguments before either tool runs" do
      [valid_id, invalid_id] = @tool_ids

      replies =
        for broken <- @invalid_arguments do
          {:tools, [{valid_id, @enveloped}, {invalid_id, broken}], "tool_calls"}
        end

      {server, url} = serve(@delivery, @id, replies)
      agent = ExAgent.new(model: adapter(@provider, @id, url), tools: [effect()])

      for broken <- @invalid_arguments do
        assert {:error, %RunError{reason: {:model_request_failed, %RequestError{reason: reason}}}} =
                 ExAgent.run(agent, "go", stream_text: @delivery != :buffered)

        assert reason == :invalid_tool_arguments, "unexpected result for #{inspect(broken)}"
        refute_received {:effect, _, _}
      end

      assert length(MCPHTTPServer.journal(server)) == length(replies)
    end

    test "#{provider} #{delivery} executes the first occurrence of duplicate argument keys" do
      [first, second] = @tool_ids

      replies =
        Enum.flat_map(@duplicate_arguments, fn arguments ->
          [{:tools, [{first, @enveloped}, {second, arguments}], "tool_calls"}, :done]
        end)

      {server, url} = serve(@delivery, @id, replies)
      agent = ExAgent.new(model: adapter(@provider, @id, url), tools: [effect()])

      for _ <- @duplicate_arguments do
        assert {:ok, %{status: :succeeded, output: "done", tool_calls: 2}} =
                 ExAgent.run(agent, "go", stream_text: @delivery != :buffered)

        assert_received {:effect, ^first, @arguments}
        assert_received {:effect, ^second, %{"value" => 9}}
        refute_received {:effect, _, _}
      end

      assert length(MCPHTTPServer.journal(server)) == length(replies)
    end
  end

  for {provider, id} <- @models do
    @provider provider
    @id id

    test "#{provider} stream without a model finish cannot authorize a tool" do
      reply = {:tools, [{hd(@tool_ids), @enveloped}], nil}
      {server, url} = serve(:stream, @id, [reply])
      agent = ExAgent.new(model: adapter(@provider, @id, url), tools: [effect()])

      assert {:error, %RunError{reason: {:incomplete_response, nil}}} =
               ExAgent.run(agent, "go", stream_text: true)

      assert [_] = MCPHTTPServer.journal(server)
      refute_received {:effect, _, _}
    end
  end

  test "Cerebras stock drops a constraint inside the mandatory envelope" do
    spec = %{
      provider: :cerebras,
      id: "fixture-cerebras",
      capabilities: %{tools: %{enabled: true}}
    }

    assert Adapter.new(model: spec).profile == :text_v1

    assert_raise ArgumentError, ~r/does not support tools/, fn ->
      ExAgent.new(model: spec, tools: [effect()])
    end

    outer = envelope()

    upstream =
      ReqLLM.Tool.new!(
        name: "effect",
        description: "Fixture effect",
        parameter_schema: outer,
        callback: fn _ -> flunk("stock must not invoke the tool") end
      )

    for mode <- [:buffered, :stream] do
      {server, url} = serve(mode, spec.id, [:done])
      opts = [base_url: url, api_key: "synthetic", tools: [upstream], max_retries: 0]

      assert {:ok, %{finish_reason: :stop}} = stock_request(mode, spec, opts)
      assert [request] = MCPHTTPServer.journal(server)
      assert request.path == "/v1/chat/completions"
      assert [tool] = request.json["tools"]

      assert tool["function"]["parameters"] ==
               update_in(
                 outer,
                 ["properties", "arguments", "properties", "value"],
                 &Map.delete(&1, "minimum")
               )

      assert_recording(:cerebras, mode, [request])
    end
  end

  test "one-line Ollama uses the configured stock endpoint without credentials" do
    id = hd(@tool_ids)

    {server, url} =
      serve(:buffered, "llama3.3", [{:tools, [{id, @enveloped}], "tool_calls"}, :done])

    previous = Application.fetch_env(:req_llm, :ollama)
    Application.put_env(:req_llm, :ollama, base_url: url)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:req_llm, :ollama, value)
        :error -> Application.delete_env(:req_llm, :ollama)
      end
    end)

    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      agent = ExAgent.new(model: "ollama:llama3.3", tools: [effect()])
      assert %Adapter{profile: :chat_tools_v1, credentials: :environment} = agent.model

      assert {:ok, %{output: "done", tool_calls: 1, new_messages: messages}} =
               ExAgent.run(agent, "go")

      assert {:ok, %{"endpoint" => ^url}} = Model.continuation_binding(agent.model)

      assert [first, last] = Enum.filter(messages, &match?(%Message.Response{}, &1))
      assert first.continuation["endpoint"] == url
      assert last.continuation["endpoint"] == url
    end)

    assert_received {:effect, ^id, @arguments}
    assert [initial, followup] = MCPHTTPServer.journal(server)
    assert_tool_request(initial, :ollama, :buffered)
    assert_tool_request(followup, :ollama, :buffered)
  end

  test "the local default leaves explicitly unsupported models and non-Chat wires out" do
    model = %{provider: :ollama, id: "fixture-local"}
    disabled = Map.put(model, :capabilities, %{tools: %{enabled: false}})
    assert Adapter.new(model: disabled).profile == :chat_tools_v1
    refute Model.profile(Adapter.new(model: disabled)).supports_tools

    other_wire = Map.put(model, :extra, %{wire: %{protocol: "openai_responses"}})
    assert Adapter.new(model: other_wire).profile == :text_v1
    refute Model.profile(Adapter.new(model: other_wire)).supports_tools

    assert Adapter.new(model: model, profile: :text_v1).profile == :text_v1
  end

  test "unqualified reasoning can still use the previous text profile" do
    spec = "lmstudio:openai/gpt-oss-20b"

    assert_raise ArgumentError, ~r/cannot turn reasoning off/, fn ->
      Adapter.new(model: spec)
    end

    assert %{profile: :text_v1, reasoning_mode: :enabled} =
             Adapter.new(model: spec, profile: :text_v1)
  end

  for backend <- [:ets, :postgres] do
    @backend backend
    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} Ollama approval resumes a persisted tool call once" do
      id = hd(@tool_ids)

      {server, url} =
        serve(:buffered, "llama3.3", [
          {:tools, [{id, @enveloped}], "tool_calls"},
          :done
        ])

      tool = %{effect() | requires_approval: true}
      build = fn -> ExAgent.new(model: adapter(:ollama, "llama3.3", url), tools: [tool]) end
      store = approval_store(@backend)
      reference = %{"id" => "local-approval", "version" => "1"}

      config = %{
        store: store,
        id: "ollama-approval",
        durability: Store.capabilities(store).durability,
        expires_at: nil,
        lease_ms: 60_000,
        definition: reference,
        policy: reference,
        model_ref: reference,
        model_codec: Adapter.codec()
      }

      assert {:ok, %{status: :paused}} = ExAgent.run(build.(), "go", continuation: config)
      assert [_] = MCPHTTPServer.journal(server)
      refute_received {:effect, _, _}

      assert {:ok, [%{tool_name: "effect", args: @arguments} = approval]} =
               Continuation.pending(store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(store, approval, :approve,
                 actor: "operator",
                 authorize: fn actor, :approve, _ -> {:ok, actor} end
               )

      assert {:ok, %{status: :succeeded, output: "done", tool_calls: 1}} =
               ExAgent.resume(build.(), ready, continuation: config)

      assert_received {:effect, ^id, @arguments}
      refute_received {:effect, _, _}
      assert [_, followup] = MCPHTTPServer.journal(server)

      assert [%{"tool_call_id" => ^id}] =
               Enum.filter(followup.json["messages"], &(&1["role"] == "tool"))
    end
  end

  defp approval_store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "chat-providers")
  end

  defp approval_store(:postgres),
    do: Store.scoped({Store.Postgres, ExAgent.TestRepo}, "chat-providers")

  defp adapter(:openai, id, url) do
    spec = %{
      provider: :openai,
      id: id,
      capabilities: %{tools: %{enabled: true}},
      extra: %{wire: %{protocol: "openai_chat"}}
    }

    Adapter.new(model: spec, base_url: url, api_key: "synthetic")
  end

  defp adapter(provider, id, url) do
    # Ollama and vLLM IDs are not present in the stock catalogue. The inline
    # descriptor avoids ReqLLM's unlisted-model warning without adding capabilities.
    spec =
      if provider in [:ollama, :vllm],
        do: %{provider: provider, id: id},
        else: "#{provider}:#{id}"

    opts = [model: spec, base_url: url]
    Adapter.new(if provider == :ollama, do: opts, else: [api_key: "synthetic"] ++ opts)
  end

  defp effect do
    owner = self()

    Tool.new(
      name: "effect",
      description: "Fixture effect",
      parameters_json_schema: @schema,
      call: fn ctx, args ->
        send(owner, {:effect, ctx.tool_call_id, args})
        "receipt"
      end
    )
  end

  defp run(agent, :buffered) do
    assert {:ok, result} = ExAgent.run(agent, "go")
    result
  end

  defp run(agent, :stream) do
    events = Enum.to_list(ExAgent.run_stream(agent, "go"))
    assert [{:result, result}] = Enum.filter(events, &match?({:result, _}, &1))
    assert {:result, ^result} = List.last(events)
    result
  end

  defp assert_tool_request(request, provider, mode) do
    assert request.path == "/v1/chat/completions"
    assert request.json["stream"] == (mode == :stream)

    assert [%{"function" => %{"name" => "effect", "parameters" => parameters}}] =
             request.json["tools"]

    assert parameters == envelope()

    if provider == :ollama, do: refute(Map.has_key?(request.headers, "authorization"))
    if provider == :deepseek, do: assert(request.json["thinking"] == %{"type" => "disabled"})
  end

  defp envelope do
    %{
      "type" => "object",
      "properties" => %{"arguments" => @schema},
      "required" => ["arguments"],
      "additionalProperties" => false
    }
  end

  defp stock_request(:buffered, spec, opts), do: ReqLLM.generate_text(spec, "go", opts)

  defp stock_request(:stream, spec, opts) do
    with {:ok, stream} <- ReqLLM.stream_text(spec, "go", opts) do
      ReqLLM.StreamResponse.process_stream(stream)
    end
  end

  defp serve(mode, id, replies) do
    queue = start_supervised!({Agent, fn -> replies end}, id: make_ref())

    handler = fn _request ->
      reply = Agent.get_and_update(queue, fn [next | rest] -> {next, rest} end)
      response(mode, id, reply)
    end

    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler}, id: make_ref())
    {server, String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/v1")}
  end

  defp response(:buffered, id, reply) do
    {fields, finish} =
      case reply do
        :done -> {%{"content" => "done"}, "stop"}
        {:tools, calls, finish} -> {%{"tool_calls" => Enum.map(calls, &wire_call/1)}, finish}
      end

    message = Map.put(fields, "role", "assistant")

    body = %{
      "id" => "fixture",
      "model" => id,
      "choices" => [
        %{"index" => 0, "message" => message, "finish_reason" => finish}
      ]
    }

    {200, [{"content-type", "application/json"}], Jason.encode!(body)}
  end

  defp response(delivery, id, reply) do
    {deltas, finish} =
      case reply do
        :done ->
          {[%{"content" => "done"}], "stop"}

        {:tools, calls, finish} ->
          {tool_deltas(delivery, calls), finish}
      end

    events = Enum.map(deltas, &frame(id, &1, nil))
    events = if finish, do: events ++ [frame(id, %{}, finish)], else: events
    {:stream, events ++ ["data: [DONE]\n\n"], :close}
  end

  defp tool_deltas(:single_delta, calls) do
    Enum.with_index(calls, fn call, index ->
      %{"tool_calls" => [Map.put(wire_call(call), "index", index)]}
    end)
  end

  defp tool_deltas(:stream, calls) do
    starts =
      Enum.with_index(calls, fn {id, _}, index ->
        Map.put(wire_call({id, :fragmented}), "index", index)
      end)

    fragments =
      Enum.flat_map(Enum.with_index(calls), fn {{_, arguments}, index} ->
        {prefix, rest} = String.split_at(arguments, 8)

        for piece <- [prefix, rest] do
          %{"tool_calls" => [%{"index" => index, "function" => %{"arguments" => piece}}]}
        end
      end)

    [%{"tool_calls" => starts} | fragments]
  end

  defp wire_call({id, arguments}) do
    function = %{"name" => "effect"}

    function =
      if arguments == :fragmented, do: function, else: Map.put(function, "arguments", arguments)

    %{"id" => id, "type" => "function", "function" => function}
  end

  defp frame(id, delta, finish) do
    payload = %{
      "id" => "fixture",
      "model" => id,
      "choices" => [
        %{"index" => 0, "delta" => delta, "finish_reason" => finish}
      ]
    }

    "data: " <> Jason.encode!(payload) <> "\n\n"
  end

  defp assert_recording(provider, mode, requests) do
    expected = Map.fetch!(@recordings, {to_string(provider), to_string(mode)})
    assert Enum.map(requests, & &1.json) == expected
  end
end
