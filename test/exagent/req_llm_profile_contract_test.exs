defmodule ExAgent.ReqLLMProfileContractTest do
  # K7.1 and K7.2: one reasoning vocabulary, one continuation rule, one total
  # timeout, `profile: :auto`, binding v2 and one-line credentials. Offline:
  # every request goes to a loopback fixture or is rejected before IO.
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Message, Model, ModelRequestParameters, RequestError, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Fallback
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Test.MCPHTTPServer

  @chat %{
    provider: :openai,
    id: "contract-chat",
    capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}},
    extra: %{wire: %{protocol: "openai_chat"}}
  }
  @none_chat %{
    @chat
    | capabilities: %{
        tools: %{enabled: true},
        reasoning: %{
          enabled: true,
          effort: %{supported: true, values: ["none", "low"]},
          thinking: %{supported: true, disable_supported: true}
        }
      }
  }
  @routed %{@none_chat | provider: :openrouter, id: "fixture/routed"}
  @plain_routed %{@chat | provider: :openrouter, id: "fixture/plain"}
  # Routing as configured and as bound or sent (JSON).
  @route %{only: ["p1"], allow_fallbacks: false}
  @route_json %{"only" => ["p1"], "allow_fallbacks" => false}

  defmodule Answer do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:value, :integer)
    end

    def changeset(data, attrs), do: Ecto.Changeset.cast(data, attrs, [:value])
  end

  defmodule Counts do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:counts, {:map, :integer})
    end

    def changeset(data, attrs), do: Ecto.Changeset.cast(data, attrs, [:counts])
  end

  defp tool do
    owner = self()

    Tool.new(
      name: "effect",
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{"value" => %{"type" => "integer"}},
        "additionalProperties" => false
      },
      call: fn ctx, args ->
        send(owner, {:effect, ctx.tool_call_id, args})
        "receipt"
      end
    )
  end

  defp adapter(spec, opts \\ []),
    do:
      Adapter.new(
        Keyword.merge(
          [model: spec, api_key: "synthetic", base_url: "https://fixture.invalid/v1"],
          opts
        )
      )

  defp prompt(text \\ "go"), do: Message.new_request([%Part.User{content: text}])
  defp params, do: %ModelRequestParameters{function_tools: [tool()]}

  # An OpenAI Chat compatible endpoint: tool calls first if scripted, then text.
  defp chat_server(replies \\ []) do
    owner = self()
    queue = start_supervised!({Agent, fn -> replies end}, id: make_ref())

    handler = fn request ->
      send(owner, {:wire, request.path, request.json, request.headers})

      case Agent.get_and_update(queue, fn
             [next | rest] -> {next, rest}
             [] -> {:text, []}
           end) do
        :hold ->
          :hold

        :text ->
          completion(%{"role" => "assistant", "content" => "continued"}, "stop", request)

        {:text, content} ->
          completion(%{"role" => "assistant", "content" => content}, "stop", request)

        {:call, args} ->
          completion(
            %{
              "role" => "assistant",
              "content" => nil,
              "tool_calls" => [
                %{
                  "id" => "call_1",
                  "type" => "function",
                  "function" => %{
                    "name" => "effect",
                    "arguments" => Jason.encode!(%{"arguments" => args})
                  }
                }
              ]
            },
            "tool_calls",
            request
          )
      end
    end

    server = start_supervised!({MCPHTTPServer, owner: owner, handler: handler}, id: make_ref())
    String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/v1")
  end

  defp completion(message, finish, request) do
    if request.json["stream"] do
      frame = fn delta, reason ->
        "data: " <>
          Jason.encode!(%{
            "id" => "chat",
            "model" => request.json["model"],
            "choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => reason}]
          }) <> "\n\n"
      end

      {200, [{"content-type", "text/event-stream"}],
       frame.(%{"role" => "assistant", "content" => message["content"]}, nil) <>
         frame.(%{}, finish) <> "data: [DONE]\n\n"}
    else
      {200, [{"content-type", "application/json"}],
       Jason.encode!(%{
         "id" => "chat",
         "model" => request.json["model"],
         "choices" => [%{"index" => 0, "message" => message, "finish_reason" => finish}],
         "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 2, "total_tokens" => 7}
       })}
    end
  end

  defp wires do
    receive do
      {:wire, path, json, headers} -> [{path, json, headers} | wires()]
    after
      0 -> []
    end
  end

  defp assert_mismatch(result, class) do
    assert {:error,
            %RequestError{reason: {:continuation_mismatch, ^class}, status: nil, transport: nil}} =
             result
  end

  # --- K7.1 -------------------------------------------------------------------

  test "Fallback skips routing and mode mismatches without a request to those candidates" do
    url = chat_server()
    route = [openrouter_provider: @route]
    base = adapter(@routed, base_url: url, provider_options: route)
    assert base.reasoning_mode == :disabled
    assert {:ok, response, _} = Model.request(base, [prompt()], nil, %ModelRequestParameters{})
    assert [_] = wires()
    {:ok, history} = Message.from_json(Message.to_json([prompt(), response]))

    other_route =
      adapter(@routed, base_url: url, provider_options: [openrouter_provider: %{only: ["p2"]}])

    other_mode =
      adapter(@routed, base_url: url, provider_options: route, reasoning_mode: :enabled)

    assert_mismatch(Model.validate_resume(other_route, history, nil, params()), :routing)
    assert_mismatch(Model.validate_resume(other_mode, history, nil, params()), :mode)
    assert :ok = Model.validate_resume(base, history, nil, params())

    ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :model, :retry]])
    fallback = Fallback.new(models: [other_route, other_mode, base])

    assert {:ok, %{output: "continued", request_count: 1}} =
             ExAgent.run(ExAgent.new(model: fallback), "next", message_history: history)

    assert [{_, json, _}] = wires()
    assert json["provider"] == @route_json
    refute Map.has_key?(json, "reasoning")
    refute_receive {[:exagent, :model, :retry], ^ref, _, _}, 0

    # With no compatible candidate, the first mismatch returns before IO.
    none_compatible = ExAgent.new(model: Fallback.new(models: [other_route, other_mode]))

    assert {:error, %ExAgent.RunError{reason: {:model_request_failed, error}}} =
             ExAgent.run(none_compatible, "next", message_history: history)

    assert {:continuation_mismatch, :routing} == error.reason
    assert wires() == []
  end

  test "2.x continuations v1, v3 and v4 replay with their configuration and report a changed mode" do
    url = chat_server()

    call = %Part.ToolCall{
      tool_name: "effect",
      args: %{"value" => 1},
      tool_call_id: "call_1",
      metadata: %{"arguments_codec" => "exagent.arguments/1"}
    }

    returned =
      Message.new_request([
        %Part.ToolReturn{tool_name: "effect", content: "receipt", tool_call_id: "call_1"}
      ])

    # The exact shapes the 2.3.0 writer stored, read back from JSON.
    legacy = fn version, provider, model, extra, parts ->
      continuation =
        Map.merge(
          %{
            "version" => version,
            "provider" => provider,
            "model" => model,
            "endpoint" => url,
            "message_metadata" => %{},
            "reasoning_details" => []
          },
          extra
        )

      response = Message.new_response(parts, continuation: continuation)
      {:ok, history} = Message.from_json(Message.to_json([prompt(), response]))
      history
    end

    codec = %{"arguments_codec" => "exagent.arguments/1"}
    text = [%Part.Text{content: "hello"}]

    cases = [
      # v1: the text profile never bound a mode.
      {legacy.(1, "openai", "contract-text", %{}, text),
       adapter(Map.delete(@chat, :extra) |> Map.put(:id, "contract-text"), base_url: url), nil},
      # v3: OpenAI Chat with reasoning off through `none`.
      {legacy.(3, "openai", "contract-chat", Map.put(codec, "reasoning_mode", "none"), [call]),
       adapter(@none_chat, base_url: url),
       adapter(put_in(@none_chat.capabilities.reasoning.enabled, false), base_url: url)},
      # v4: OpenRouter, its routing and mode bound.
      {legacy.(
         4,
         "openrouter",
         "fixture/routed",
         Map.merge(codec, %{"reasoning_mode" => "none", "routing" => @route_json}),
         [call]
       ), adapter(@routed, base_url: url, provider_options: [openrouter_provider: @route]),
       adapter(@routed,
         base_url: url,
         provider_options: [openrouter_provider: @route],
         reasoning_mode: :enabled
       )}
    ]

    for {history, same, changed} <- cases do
      history =
        if match?([_, %{parts: [%Part.ToolCall{} | _]}], history),
          do: history ++ [returned],
          else: history

      tools = if same.profile == :text_v1, do: %ModelRequestParameters{}, else: params()
      assert :ok = Model.validate_resume(same, history, nil, tools)
      if changed, do: assert_mismatch(Model.validate_resume(changed, history, nil, tools), :mode)
      assert {:ok, _, _} = Model.request(same, history, nil, tools)
      assert [{_, json, _}] = wires()

      if same.profile != :text_v1 do
        assert [%{"function" => function}] =
                 Enum.find_value(
                   json["messages"],
                   &(&1["role"] == "assistant" && &1["tool_calls"])
                 )

        assert Jason.decode!(function["arguments"]) == %{"arguments" => %{"value" => 1}}
      end
    end
  end

  test "a 2.x text conversation on an id that now selects Responses keeps its text profile on request" do
    # 2.x resolved "openai:gpt-4o-mini" without a tool profile and wrote v1,
    # with the configured base URL (none) as its endpoint.
    continuation = %{
      "version" => 1,
      "provider" => "openai",
      "model" => "gpt-4o-mini",
      "endpoint" => nil,
      "message_metadata" => %{},
      "reasoning_details" => []
    }

    response = Message.new_response([%Part.Text{content: "hi"}], continuation: continuation)
    {:ok, history} = Message.from_json(Message.to_json([prompt(), response, prompt("again")]))
    none = %ModelRequestParameters{}

    assert %Adapter{profile: :openai_responses_v1} =
             auto = adapter("openai:gpt-4o-mini", base_url: nil)

    assert_mismatch(Model.validate_resume(auto, history, nil, none), :target)
    assert :ok = Model.validate_resume(%{auto | foreign_history: :portable}, history, nil, none)

    text = adapter("openai:gpt-4o-mini", base_url: nil, profile: :text_v1)
    assert :ok = Model.validate_resume(text, history, nil, none)
  end

  test "a response without continuation is native only as text, in every profile" do
    text = [prompt(), Message.new_response([%Part.Text{content: "hi"}]), prompt("again")]

    calls = [
      prompt(),
      Message.new_response([
        %Part.ToolCall{tool_name: "effect", args: %{"value" => 1}, tool_call_id: "c1"}
      ]),
      Message.new_request([
        %Part.ToolReturn{tool_name: "effect", content: "ok", tool_call_id: "c1"}
      ])
    ]

    models = [
      chat_tools_v1: adapter(@chat),
      openrouter_chat_tools_v1: adapter(@plain_routed),
      openai_responses_v1: adapter("openai:gpt-4o-mini"),
      anthropic_messages_v1:
        adapter("anthropic:claude-sonnet-4-5", base_url: "https://fixture.invalid"),
      text_v1: adapter(Map.delete(@chat, :extra))
    ]

    for {profile, model} <- models do
      assert model.profile == profile

      assert :ok == Model.validate_resume(model, text, nil, %ModelRequestParameters{}),
             "#{profile}"

      # The text profile takes no tools; its history check is the same.
      tools = if profile == :text_v1, do: %ModelRequestParameters{}, else: params()
      assert_mismatch(Model.validate_resume(model, calls, nil, tools), :target)
      portable = %{model | foreign_history: :portable}

      if profile == :text_v1 do
        assert {:error, %RequestError{reason: {:unsupported, :request_part}}} =
                 Model.validate_resume(portable, calls, nil, tools)
      else
        assert :ok = Model.validate_resume(portable, calls, nil, tools)
      end
    end
  end

  test "a slow transport fails with the same RequestError buffered and streamed" do
    errors =
      for stream? <- [false, true] do
        url = chat_server([:hold])

        model =
          adapter(@chat, base_url: url, total_timeout: 300, http_options: [receive_timeout: 5000])

        agent = ExAgent.new(model: model, tools: [tool()])

        assert {:error,
                %ExAgent.RunError{reason: {:model_request_failed, %RequestError{} = error}}} =
                 ExAgent.run(agent, "go", stream_text: stream?)

        assert [_] = wires()
        refute_receive {:effect, _, _}, 0
        Map.take(error, [:provider, :reason, :status, :transport, :retry_after_ms])
      end

    assert [%{reason: {:timeout, :total}} = buffered, streamed] = errors
    assert buffered == streamed
  end

  # --- K7.2 -------------------------------------------------------------------

  test "profile :auto resolves from the catalogue offline and never from the model name" do
    # Any IO through this instance fails the test.
    flunking = fn _ -> flunk("model construction performed IO") end

    for one_line? <- [true, false] do
      model =
        if one_line?,
          do: "openai:gpt-5.5",
          else:
            Adapter.new(
              model: "openai:gpt-5.5",
              api_key: "synthetic",
              http_options: [adapter: ExAgent.Test.ReqTransport.bind(flunking)]
            )

      agent = ExAgent.new(model: model, tools: [tool()])
      assert %Adapter{profile: :openai_responses_v1, reasoning_mode: :enabled} = agent.model
      assert Model.profile(agent.model).supports_tools

      assert {:ok, %{"version" => 2, "profile" => "openai_responses_v1"}} =
               Model.continuation_binding(agent.model)
    end

    # Only the provider and the wire ReqLLM declares select a profile: a name
    # that looks like another family selects nothing.
    looks_anthropic = %{
      provider: :openai,
      id: "claude-sonnet-x",
      capabilities: %{tools: %{enabled: true}}
    }

    assert %Adapter{profile: :text_v1} = adapter(looks_anthropic)

    assert %Adapter{profile: :openrouter_chat_tools_v1} =
             adapter(%{@plain_routed | id: "openai/gpt-5.5"})

    assert_raise ArgumentError,
                 ~r/"openai:claude-sonnet-x" \(profile :text_v1\) does not support tools/,
                 fn ->
                   ExAgent.new(model: adapter(looks_anthropic), tools: [tool()])
                 end

    assert_raise ArgumentError, ~r/declares profile :text_v1, not :anthropic_messages_v1/, fn ->
      adapter(looks_anthropic, profile: :anthropic_messages_v1)
    end

    # ReqLLM's own normalization declares the Responses wire for the OpenAI ids
    # it routes there; the profile follows the wire stock will call.
    assert %Adapter{profile: :openai_responses_v1} =
             adapter(%{
               provider: :openai,
               id: "gpt-5.5-custom",
               capabilities: %{tools: %{enabled: true}}
             })
  end

  test "Anthropic native output needs the catalogue's json.schema and an expressible schema" do
    for model <- ["anthropic:claude-sonnet-4-5", adapter("anthropic:claude-sonnet-4-5")] do
      assert %ExAgent{} = ExAgent.new(model: model, output: Answer, output_mode: :native)
    end

    # A catalogue entry without json.schema cannot take output_config.format.
    plain = %{
      provider: :anthropic,
      id: "claude-fixture",
      capabilities: %{tools: %{enabled: true}}
    }

    assert_raise ArgumentError,
                 ~r/\(profile :anthropic_messages_v1\) does not support output_mode :native; use :tool/,
                 fn ->
                   ExAgent.new(model: adapter(plain), output: Answer, output_mode: :native)
                 end

    # Dynamic keys have no constrained-decoding form: the definition fails.
    assert_raise ArgumentError, ~r/cannot express the output schema .*additionalProperties/, fn ->
      ExAgent.new(model: "anthropic:claude-sonnet-4-5", output: Counts, output_mode: :native)
    end

    assert %ExAgent{} =
             ExAgent.new(model: "openai:gpt-4o-mini", output: Counts, output_mode: :native)
  end

  test "a C7 run paused with a 2.x binding v1 resumes without mismatch" do
    table = :"#{__MODULE__}.Store"
    start_supervised!({ExAgent.Store.ETS, name: table})
    store = ExAgent.Store.scoped({ExAgent.Store.ETS, table}, "contract")

    config = %{
      store: store,
      id: "conversation",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "contract", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "contract-model", "version" => "1"},
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn model, %{} -> {:ok, model} end}
    }

    url = chat_server([{:call, %{"value" => 7}}, :text])
    model = adapter(@chat, base_url: url)
    agent = ExAgent.new(model: model, tools: [tool()])
    opts = [continuation: config, permissions: ExAgent.Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent, "go", opts)
    refute_receive {:effect, _, _}, 0

    # Rewrite the stored binding to the bytes 2.3.0 wrote for this configuration.
    key = {"contract", :agent, "conversation"}
    {:ok, physical} = Continuation.Record.key(key)
    [{^physical, bytes}] = :ets.lookup(table, physical)
    {:ok, record} = Continuation.Record.decode(bytes, key)
    path = ["execution", "progress", "runtime", "model_binding"]

    assert %{"version" => 2, "profile" => "chat_tools_v1", "reasoning_mode" => "disabled"} =
             get_in(record, path)

    v1 = %{
      "version" => 1,
      "adapter" => "req_llm",
      "provider" => "openai",
      "model" => "contract-chat",
      "endpoint" => url,
      "tool_profile" => "chat_tools_v1",
      "output_profile" => nil,
      "reasoning_mode" => nil
    }

    {:ok, bytes} = Continuation.Record.encode(put_in(record, path, v1), key)
    :ets.insert(table, {physical, bytes})

    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    assert get_in(record, path) == v1
    {:ok, [request]} = Continuation.pending(store, "conversation")

    {:ok, %{record: approved}} =
      Continuation.decide(store, request, :approve,
        actor: :host,
        authorize: fn :host, _, _ -> {:ok, "operator"} end,
        diagnostics: true
      )

    reference = %{paused.continuation | revision: approved["revision"]}

    # The v1 record still binds its target: another endpoint or profile is a
    # mismatch before any claim.
    for changed <- [
          adapter(@chat, base_url: "https://other.invalid/v1"),
          adapter(@chat, base_url: url, profile: :text_v1)
        ] do
      assert {:error, _} = ExAgent.resume(%{agent | model: changed}, reference, opts)

      assert {:ok, %{record: ^approved}} =
               Continuation.get(store, "conversation", diagnostics: true)
    end

    assert {:ok, %{status: :succeeded, output: "continued", tool_calls: 1}} =
             ExAgent.resume(agent, reference, opts)

    assert_receive {:effect, "call_1", %{"value" => 7}}
    refute_receive {:effect, _, _}, 0
  end

  # The continuation preflight, like each request, sends prompted output as text.
  test "a C7 run with prompted output resumes through the adapter's preflight" do
    table = :"#{__MODULE__}.Prompted"
    start_supervised!({ExAgent.Store.ETS, name: table})
    store = ExAgent.Store.scoped({ExAgent.Store.ETS, table}, "contract")

    config = %{
      store: store,
      id: "prompted",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "contract", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "contract-model", "version" => "1"},
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn model, %{} -> {:ok, model} end}
    }

    url = chat_server([{:call, %{"value" => 7}}, {:text, ~s({"value":8})}])

    agent =
      ExAgent.new(
        model: adapter(@chat, base_url: url),
        tools: [tool()],
        output: Answer,
        output_mode: :prompted
      )

    opts = [continuation: config, permissions: ExAgent.Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent, "go", opts)
    {:ok, [request]} = Continuation.pending(store, "prompted")

    {:ok, %{revision: revision}} =
      Continuation.decide(store, request, :approve,
        actor: :host,
        authorize: fn :host, _, _ -> {:ok, "operator"} end
      )

    reference = %{paused.continuation | revision: revision}

    assert {:ok, %{status: :succeeded, output: %Answer{value: 8}}} =
             ExAgent.resume(agent, reference, opts)

    assert [{_, one, _}, {_, two, _}] = wires()

    for payload <- [one, two] do
      refute Map.has_key?(payload, "response_format")
      assert inspect(payload["messages"]) =~ "matches this JSON Schema"
    end
  end

  test "the one-line form reads the provider key per request and never stores it" do
    url = chat_server()
    base = String.replace_suffix(url, "/v1", "")
    previous = {Application.fetch_env(:req_llm, :anthropic), System.get_env("ANTHROPIC_API_KEY")}

    on_exit(fn ->
      case previous do
        {{:ok, config}, _} -> Application.put_env(:req_llm, :anthropic, config)
        {:error, _} -> Application.delete_env(:req_llm, :anthropic)
      end

      case elem(previous, 1) do
        nil -> System.delete_env("ANTHROPIC_API_KEY")
        key -> System.put_env("ANTHROPIC_API_KEY", key)
      end
    end)

    Application.put_env(:req_llm, :anthropic, base_url: base)
    System.delete_env("ANTHROPIC_API_KEY")

    # Construction needs no key and reads none.
    agent = ExAgent.new(model: "anthropic:claude-sonnet-4-5")
    assert %Adapter{api_key: nil, auth_token: nil, credentials: :environment} = agent.model
    assert {:ok, binding} = Model.continuation_binding(agent.model)

    assert {:error,
            %ExAgent.RunError{
              reason:
                {:model_request_failed,
                 %RequestError{
                   reason: :missing_credentials,
                   body: %{"env_var" => "ANTHROPIC_API_KEY"}
                 }}
            }} = ExAgent.run(agent, "go")

    assert wires() == []

    for key <- ["env-key-one", "env-key-two"] do
      System.put_env("ANTHROPIC_API_KEY", key)
      # The stock Messages decoder needs a Messages body; the header is what counts.
      _ = ExAgent.run(agent, "go")
      assert [{"/v1/messages", _, headers}] = wires()
      assert headers["x-api-key"] == key
      refute inspect(agent) =~ key
      refute Jason.encode!(binding) =~ key
      assert Model.continuation_binding(agent.model) == {:ok, binding}
    end

    # An instance built explicitly never falls back to the environment.
    explicit = Adapter.new(model: "anthropic:claude-sonnet-4-5")
    assert explicit.credentials == :instance

    assert {:error, %RequestError{reason: :missing_credentials}} =
             Model.request(explicit, [prompt()], nil, %ModelRequestParameters{})

    assert wires() == []
  end
end
