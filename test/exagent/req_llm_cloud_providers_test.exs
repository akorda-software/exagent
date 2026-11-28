Code.require_file("../support/req_llm_cloud_wire.exs", __DIR__)

defmodule ExAgent.ReqLLMCloudProvidersTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  import ExUnit.CaptureIO

  alias ExAgent.{
    Continuation,
    Message,
    Model,
    ModelRequestParameters,
    RequestError,
    RunError,
    Store,
    Tool
  }

  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Qualification.Probe
  alias ExAgent.Test.{MCPHTTPServer, ReqLLMCloudWire}
  alias Mix.Tasks.Exagent.Qualify

  @azure_chat "azure:gpt-4-turbo"
  @azure_responses "azure:gpt-4o-mini"
  @vertex_gemini "google_vertex:gemini-2.5-flash-lite"
  @vertex_claude "google_vertex:claude-haiku-4-5@20251001"
  @bedrock "amazon_bedrock:global.anthropic.claude-haiku-4-5-20251001-v1:0"
  @rows [
    {@azure_chat, :chat, :chat_tools_v1, :tool},
    {@azure_responses, :responses, :openai_responses_v1, :native},
    {@vertex_gemini, :gemini, :gemini_v1, :tool},
    {@vertex_claude, :messages, :anthropic_messages_v1, :tool},
    {@bedrock, :bedrock, :anthropic_messages_v1, :tool}
  ]
  @schema %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "integer", "minimum" => 1}},
    "required" => ["value"],
    "additionalProperties" => false
  }
  @envelope %{
    "type" => "object",
    "properties" => %{"arguments" => @schema},
    "required" => ["arguments"],
    "additionalProperties" => false
  }
  @args %{"value" => 7}
  @valid ~s({"arguments":{"value":7}})
  @bare ~s({"value":7})
  @truncated ~s({"arguments":{"value":7})
  @missing_object ~s({"arguments":null})
  @duplicate_arguments [
    ~s({"arguments":{"value":9},"arguments":{"value":8}}),
    ~s({"arguments":{"value":9,"value":8}})
  ]
  @invalid_arguments [
    @truncated,
    @bare,
    "",
    "{}",
    "[]",
    "null",
    ~s({"arguments":[]}),
    @missing_object
  ]
  @ids ["callAA001", "callBB002"]
  @token "synthetic-fixture-token"
  @project "fixture-project"
  @region "us-central1"
  @aws_region "us-west-2"
  @recording_path Path.expand("../fixtures/req_llm_cloud_provider_requests.ndjson", __DIR__)
  @external_resource @recording_path
  @recordings Map.new(File.stream!(@recording_path), fn line ->
                %{"model" => model, "mode" => mode, "bodies" => bodies} = Jason.decode!(line)
                {{model, mode}, bodies}
              end)

  setup_all do
    chain = [digest: :sha256, key: :public_key.generate_key({:rsa, 2048, 65_537})]
    config = %{root: chain, intermediates: [], peer: chain}

    %{server_config: tls} =
      :public_key.pkix_test_data(%{server_chain: config, client_chain: config})

    [tls: tls]
  end

  for {spec, wire, profile, output_mode} <- @rows do
    @spec_name spec
    @wire wire
    @profile profile
    @output_mode output_mode

    for mode <- [:buffered, :stream] do
      @mode mode

      test "#{spec} #{mode} preserves the envelope, parallel IDs and terminal", %{tls: tls} do
        batches = [[hd(@ids)], @ids]
        turns = Enum.flat_map(batches, &[tool_turn(calls(&1)), final()])
        {server, url} = serve(@spec_name, @wire, turns, tls)
        model = adapter(@spec_name, url)

        assert model.profile == @profile
        assert Model.profile(model).supports_tools
        assert Model.profile(model).supports_json_schema_output == (@output_mode == :native)
        agent = ExAgent.new(model: model, tools: [effect()], model_settings: [max_tokens: 64])

        for ids <- batches do
          assert {:ok, result} = run(agent, @mode)
          assert %{status: :succeeded, output: "done", tool_calls: count} = result
          assert count == length(ids)

          assert [tool_response, %Message.Response{finish_reason: :stop}] =
                   Enum.filter(result.new_messages, &match?(%Message.Response{}, &1))

          assert tool_response.finish_reason in [:tool_calls, :stop]
          assert Enum.map(Message.Response.tool_calls(tool_response), & &1.tool_call_id) == ids
          assert Enum.map(Probe.returns(result.new_messages), & &1.tool_call_id) == ids
          for id <- ids, do: assert_received({:effect, ^id, @args})
          refute_received {:effect, _, _}
        end

        assert [single, single_return, parallel, parallel_return] = MCPHTTPServer.journal(server)

        for request <- [single, single_return, parallel, parallel_return] do
          assert_route(request, @spec_name, @wire, @mode, "fixture-deployment")
          assert_schema(request, @wire)
        end

        assert_exchange(single_return.json, @wire, hd(batches))
        assert_exchange(parallel_return.json, @wire, @ids)
        assert_recording(@spec_name, @mode, [parallel, parallel_return])
      end
    end

    for delivery <- [:buffered, :stream, :single_delta] do
      @delivery delivery

      test "#{spec} #{delivery} rejects damaged envelopes before either tool runs", %{tls: tls} do
        [first, second] = calls(@ids)
        mode = execution_mode(@delivery)

        turns =
          for bad <- @invalid_arguments,
              do: argument_turn([first, %{second | json: bad}], @delivery)

        {server, url} = serve(@spec_name, @wire, turns, tls)

        agent =
          ExAgent.new(model: adapter(@spec_name, url), tools: [%{effect() | max_retries: 0}])

        for bad <- @invalid_arguments do
          assert {:error,
                  %RunError{reason: {:model_request_failed, %RequestError{reason: reason}}}} =
                   run(agent, mode)

          expected = invalid_arguments_error(@wire, mode, bad)

          assert reason == expected,
                 "expected #{expected} for #{inspect(bad)}, got #{inspect(reason)}"

          refute_received {:effect, _, _}
        end

        assert length(MCPHTTPServer.journal(server)) == length(turns)
      end

      if {wire, delivery} == {:responses, :buffered} do
        test "#{spec} #{delivery} rejects duplicate argument keys before either tool runs", %{
          tls: tls
        } do
          [first, second] = calls(@ids)
          turns = for raw <- @duplicate_arguments, do: tool_turn([first, %{second | json: raw}])
          {server, url} = serve(@spec_name, @wire, turns, tls)
          agent = ExAgent.new(model: adapter(@spec_name, url), tools: [effect()])

          for _ <- @duplicate_arguments do
            assert {:error,
                    %RunError{
                      reason:
                        {:model_request_failed, %RequestError{reason: :invalid_tool_arguments}}
                    }} = run(agent, :buffered)

            refute_received {:effect, _, _}
          end

          assert length(MCPHTTPServer.journal(server)) == length(turns)
        end
      else
        test "#{spec} #{delivery} executes the first occurrence of duplicate argument keys", %{
          tls: tls
        } do
          [first, second] = calls(@ids)

          turns =
            Enum.flat_map(@duplicate_arguments, fn raw ->
              [argument_turn([first, %{second | json: raw}], @delivery), final()]
            end)

          {server, url} = serve(@spec_name, @wire, turns, tls)
          agent = ExAgent.new(model: adapter(@spec_name, url), tools: [effect()])
          [first_id, second_id] = @ids

          for _ <- @duplicate_arguments do
            assert {:ok, %{status: :succeeded, output: "done", tool_calls: 2}} =
                     run(agent, execution_mode(@delivery))

            assert_received {:effect, ^first_id, @args}
            assert_received {:effect, ^second_id, %{"value" => 9}}
            refute_received {:effect, _, _}
          end

          assert length(MCPHTTPServer.journal(server)) == length(turns)
        end
      end
    end

    test "#{spec} a stream without a model terminal authorizes zero effects", %{tls: tls} do
      {server, url} = serve(@spec_name, @wire, [tool_turn(calls(@ids), nil)], tls)
      agent = ExAgent.new(model: adapter(@spec_name, url), tools: [effect()])
      assert {:error, %RunError{}} = run(agent, :stream)
      refute_received {:effect, _, _}
      assert [_] = MCPHTTPServer.journal(server)
    end

    test "qualify runs all seven cases for #{spec}", %{tls: tls} do
      {server, url} = serve(@spec_name, @wire, qualification_turns(@wire, @output_mode), tls)
      switches = qualification_auth(@wire, url)

      json =
        capture_io(fn -> Qualify.run(["--model", @spec_name, "--json", "--yes"] ++ switches) end)

      assert %{
               "profile" => profile,
               "output_mode" => output_mode,
               "status" => "pass",
               "requests" => 10,
               "cases" => cases
             } = Jason.decode!(json)

      assert profile == to_string(@profile)
      assert output_mode == to_string(@output_mode)

      assert Enum.map(cases, &{&1["status"], &1["effects"]}) ==
               for(count <- [1, 2, 1, 0, 0, 0, 0], do: {"pass", count})

      assert length(MCPHTTPServer.journal(server)) == 10
      refute json =~ @token
    end
  end

  test "qualify rejects --base-url for Vertex and Bedrock before HTTP", %{tls: tls} do
    {server, url} = serve(@azure_chat, :chat, [], tls)

    for spec <- [@vertex_gemini, @vertex_claude, @bedrock] do
      assert_raise Mix.Error, ~r/derives its endpoint from account and region/, fn ->
        Qualify.run(["--model", spec, "--base-url", url, "--yes"])
      end
    end

    assert MCPHTTPServer.journal(server) == []
  end

  for {name, spec, wire, changed_route} <- [
        {"azure", @azure_chat, :chat, [deployment: "other-deployment"]},
        {"bedrock", @bedrock, :bedrock, [region: "us-east-1"]}
      ],
      backend <- [:ets, :postgres] do
    @name name
    @spec_name spec
    @wire wire
    @changed_route changed_route
    @backend backend
    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} #{name} approval survives a rebuilt adapter and binds the route", %{
      tls: tls
    } do
      id = hd(@ids)
      {server, url} = serve(@spec_name, @wire, [tool_turn(calls([id])), final()], tls)
      tool = %{effect() | requires_approval: true}
      build = fn model -> ExAgent.new(model: model, tools: [tool]) end
      model = adapter(@spec_name, url)
      store = approval_store(@backend)
      reference = %{"id" => @name <> "-approval", "version" => "1"}

      config = %{
        store: store,
        id: ExAgent.Run.new_id(@name <> "-approval"),
        durability: Store.capabilities(store).durability,
        expires_at: nil,
        lease_ms: 60_000,
        definition: reference,
        policy: reference,
        model_ref: reference,
        model_codec: Adapter.codec()
      }

      assert {:ok, %{status: :paused}} = ExAgent.run(build.(model), "go", continuation: config)
      assert [_] = MCPHTTPServer.journal(server)
      refute_received {:effect, _, _}

      assert {:ok, [%{tool_name: "effect", args: @args} = approval]} =
               Continuation.pending(store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(store, approval, :approve,
                 actor: "operator",
                 authorize: fn actor, :approve, _ -> {:ok, actor} end
               )

      other_route = %{model | provider_options: @changed_route}

      assert {:error, %RunError{reason: :continuation_model_binding_changed}} =
               ExAgent.resume(build.(other_route), ready, continuation: config)

      assert [_] = MCPHTTPServer.journal(server)
      refute_received {:effect, _, _}

      assert {:ok, %{status: :succeeded, output: "done", tool_calls: 1}} =
               ExAgent.resume(build.(adapter(@spec_name, url)), ready, continuation: config)

      assert_received {:effect, ^id, @args}
      refute_received {:effect, _, _}
      assert [_, followup] = MCPHTTPServer.journal(server)
      assert_exchange(followup.json, @wire, [id])
    end
  end

  test "Bedrock InvokeModel binds the effective runtime endpoint without credentials" do
    configure_env("AWS_REGION", "eu-central-1")
    model = adapter(@bedrock, nil)
    endpoint = "https://bedrock-runtime.#{@aws_region}.amazonaws.com/model/#{model_id(@bedrock)}"
    assert {:ok, %{"endpoint" => ^endpoint} = binding} = Model.continuation_binding(model)
    refute Jason.encode!(binding) =~ @token

    rotated = %{model | api_key: "rotated-test-key"}
    assert {:ok, ^binding} = Model.continuation_binding(rotated)

    environment_model = ExAgent.new(model: @bedrock).model
    environment_endpoint = String.replace(endpoint, ".#{@aws_region}.", ".eu-central-1.")

    assert {:ok, %{"endpoint" => ^environment_endpoint}} =
             Model.continuation_binding(environment_model)
  end

  test "Bedrock rejects a missing or invalid instance region at construction" do
    configure_env("AWS_REGION", "eu-central-1")

    for spec <- [@bedrock, "amazon_bedrock:amazon.nova-lite-v1:0"],
        options <- [[], [region: nil], [region: "us-west-2/path"]] do
      assert_raise ArgumentError, ~r/:region.*provider_options/, fn ->
        Adapter.new(model: spec, api_key: @token, provider_options: options)
      end
    end
  end

  test "Bedrock tool preflight rejects unsupported routes and retry keys", %{tls: tls} do
    {server, url} = serve(@bedrock, :bedrock, [], tls)
    model = adapter(@bedrock, nil)
    messages = [Message.new_request([%Message.Part.User{content: "go"}])]
    params = %ModelRequestParameters{function_tools: [effect()]}

    for {invalid, reason} <- [
          {%{model | base_url: url}, {:unsupported_options, :base_url}},
          {%{model | provider_options: [use_converse: true]},
           {:unsupported_options, :provider_options}},
          {%{model | provider_options: [endpoint: :mantle]},
           {:unsupported_options, :provider_options}},
          {%{model | provider_options: [region: "us-west-2/path"]}, {:invalid_option, :region}}
        ] do
      assert {:error, %RequestError{reason: ^reason}} =
               Adapter.validate_resume(invalid, messages, nil, params)
    end

    assert {:error, %RequestError{reason: {:unsupported, :idempotency_transport}}} =
             Adapter.validate_resume(model, messages, nil, %{
               params
               | idempotency_key: "retry-fixture"
             })

    assert MCPHTTPServer.journal(server) == []
  end

  test "Vertex bindings include the derived project, region and model without the token" do
    model = adapter(@vertex_gemini, nil)

    assert {:ok, %{"endpoint" => nil, "routing" => routing} = binding} =
             Model.continuation_binding(model)

    assert routing == %{
             "project_id" => @project,
             "region" => @region,
             "api_model" => model_id(@vertex_gemini)
           }

    refute Jason.encode!(binding) =~ @token

    moved = %{model | provider_options: [project_id: "other-project", region: @region]}
    assert {:ok, other} = Model.continuation_binding(moved)
    refute Model.binding_match?(binding, other)

    rotated = %{model | auth_token: "new-short-lived-token"}
    assert {:ok, ^binding} = Model.continuation_binding(rotated)
  end

  test "Vertex preflight rejects an ignored endpoint override or retry key", %{tls: tls} do
    {server, url} = serve(@vertex_claude, :messages, [], tls)
    model = adapter(@vertex_claude, nil)
    messages = [Message.new_request([%Message.Part.User{content: "go"}])]
    params = %ModelRequestParameters{function_tools: [effect()]}

    assert {:error, %RequestError{reason: {:unsupported_options, :base_url}}} =
             Adapter.validate_resume(%{model | base_url: url}, messages, nil, params)

    assert {:error, %RequestError{reason: {:unsupported, :idempotency_transport}}} =
             Adapter.validate_resume(model, messages, nil, %{
               params
               | idempotency_key: "retry-fixture"
             })

    assert MCPHTTPServer.journal(server) == []
  end

  test "Azure Claude stays outside the OpenAI profiles and old text definitions can be pinned" do
    assert Adapter.new(model: "azure:claude-haiku-4-5").profile == :text_v1

    for {spec, _, _, _} <- @rows do
      assert Adapter.new(model: spec, profile: :text_v1).profile == :text_v1
    end
  end

  defp approval_store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "cloud-providers")
  end

  defp approval_store(:postgres),
    do: Store.scoped({Store.Postgres, ExAgent.TestRepo}, "cloud-providers")

  defp adapter("azure:" <> _ = spec, url) do
    Adapter.new(
      model: spec,
      base_url: url,
      api_key: @token,
      provider_options: [deployment: "fixture-deployment"]
    )
  end

  defp adapter("google_vertex:" <> _ = spec, _url) do
    Adapter.new(
      model: spec,
      auth_token: @token,
      provider_options: [project_id: @project, region: @region]
    )
  end

  defp adapter("amazon_bedrock:" <> _ = spec, _url) do
    Adapter.new(model: spec, api_key: @token, provider_options: [region: @aws_region])
  end

  defp qualification_auth(wire, url) when wire in [:chat, :responses] do
    configure_env("AZURE_OPENAI_API_KEY", @token)
    configure_provider(:azure_api_key, nil)

    case wire do
      :chat ->
        configure_provider(:azure, [])
        configure_env("AZURE_OPENAI_BASE_URL", url)
        []

      :responses ->
        ["--base-url", url]
    end
  end

  defp qualification_auth(:bedrock, _url) do
    configure_provider(:amazon_bedrock_api_key, nil)
    configure_env("AWS_BEARER_TOKEN_BEDROCK", @token)
    configure_env("AWS_REGION", @aws_region)
    []
  end

  defp qualification_auth(_wire, _url) do
    configure_provider(:google_vertex,
      project_id: @project,
      region: @region,
      access_token: @token
    )

    []
  end

  defp configure_env(key, value) do
    previous = System.get_env(key)
    System.put_env(key, value)

    on_exit(fn ->
      if previous, do: System.put_env(key, previous), else: System.delete_env(key)
    end)
  end

  defp configure_provider(key, value) do
    previous = Application.fetch_env(:req_llm, key)
    Application.put_env(:req_llm, key, value)

    on_exit(fn ->
      case previous do
        :error -> Application.delete_env(:req_llm, key)
        {:ok, old} -> Application.put_env(:req_llm, key, old)
      end
    end)
  end

  defp qualification_turns(wire, mode) do
    marker = enveloped(Probe.marker())
    receipt = final(Probe.receipt())
    simple = tool_turn(calls([hd(@ids)], marker, "record_marker"))
    parallel = tool_turn(calls(@ids, marker, "record_marker"))

    truncated = tool_turn(calls([hd(@ids)], truncated_fixture(wire), "record_marker"), :length)

    output =
      case mode do
        :native -> final(Jason.encode!(Probe.output()))
        :tool -> tool_turn(calls(["call_output"], enveloped(Probe.output()), "final_result"))
      end

    [
      simple,
      receipt,
      parallel,
      receipt,
      simple,
      receipt,
      output,
      truncated,
      %{text: "Cancellation starts here.", finish: nil, tail: :hold},
      final("Hello.")
    ]
  end

  # Gemini's SSE argument is an object. Use the incomplete object for the
  # qualification probe so the stock decoder can report a tool delta.
  defp truncated_fixture(:gemini), do: @missing_object
  defp truncated_fixture(_), do: @truncated

  # Object-valued wires can fail in the stock decoder before the envelope guard
  # sees an outer scalar or array. A structurally invalid map reaches the guard.
  defp invalid_arguments_error(wire, :buffered, raw)
       when wire in [:messages, :bedrock] and raw in [@truncated, "", "[]", "null"],
       do: :model_request_failed

  defp invalid_arguments_error(:gemini, :stream, raw) when raw in [@truncated, "", "[]"],
    do: :model_request_failed

  defp invalid_arguments_error(_, _, _), do: :invalid_tool_arguments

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

  defp calls(ids, arguments \\ @valid, name \\ "effect"),
    do: for(id <- ids, do: %{id: id, json: arguments, name: name})

  defp tool_turn(calls, finish \\ :tool), do: %{calls: calls, finish: finish}

  defp argument_turn(calls, delivery),
    do: Map.put(tool_turn(calls), :single_delta, delivery == :single_delta)

  defp final(text \\ "done"), do: %{text: text, finish: :stop}
  defp enveloped(args), do: Jason.encode!(%{"arguments" => args})
  defp model_id(spec), do: spec |> String.split(":", parts: 2) |> List.last()

  defp execution_mode(:buffered), do: :buffered
  defp execution_mode(_), do: :stream

  defp run(agent, :buffered), do: ExAgent.run(agent, "go")

  defp run(agent, :stream) do
    case agent |> ExAgent.run_stream("go") |> Enum.to_list() |> List.last() do
      {:result, result} -> {:ok, result}
      {:error, error} -> {:error, error}
    end
  end

  defp serve(spec, wire, turns, tls) do
    regional? = wire in [:gemini, :messages, :bedrock]
    queue = start_supervised!({Agent, fn -> turns end})

    handler = fn request ->
      case Agent.get_and_update(queue, fn
             [turn | rest] -> {turn, rest}
             [] -> {nil, []}
           end) do
        nil -> {500, [], ""}
        turn -> ReqLLMCloudWire.render(wire, request_mode(request), model_id(spec), turn)
      end
    end

    opts = [owner: self(), handler: handler]
    opts = if regional?, do: Keyword.put(opts, :tls_options, tls), else: opts
    server = start_supervised!({MCPHTTPServer, opts})
    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/openai/v1")
    if regional?, do: proxy_finch(URI.parse(url).port)
    {server, url}
  end

  defp request_mode(request) do
    if request.json["stream"] == true or
         String.ends_with?(request.path, [
           ":streamGenerateContent",
           ":streamRawPredict",
           "/invoke-with-response-stream"
         ]),
       do: :stream,
       else: :buffered
  end

  # Stock streaming uses ReqLLM.Finch even if the app config names another
  # pool. Replace that transport for this synchronous test and restore its
  # supervised child after the test. Its default pool only dials loopback.
  defp proxy_finch(port) do
    :ok = Supervisor.terminate_child(ReqLLM.Supervisor, ReqLLM.Finch)
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(ReqLLM.Supervisor, ReqLLM.Finch) end)

    start_supervised!(
      {Finch,
       name: ReqLLM.Finch,
       pools: %{
         default: [
           protocols: [:http1],
           conn_opts: [
             proxy: {:http, "127.0.0.1", port, []},
             transport_opts: [verify: :verify_none]
           ]
         ]
       }}
    )
  end

  defp assert_route(request, _spec, wire, mode, deployment) when wire in [:chat, :responses] do
    assert request.headers["api-key"] == @token
    assert request.json["model"] == deployment
    assert request.json["stream"] == (mode == :stream)
    path = if wire == :chat, do: "/chat/completions", else: "/responses"
    assert request.path == "/openai/v1" <> path

    if wire == :responses do
      assert request.json["store"] == false
      assert request.json["max_output_tokens"] == 64
      refute Map.has_key?(request.json, "previous_response_id")
    end
  end

  defp assert_route(request, spec, :bedrock, mode, _) do
    assert request.headers["authorization"] == "Bearer " <> @token
    assert request.headers["host"] == "bedrock-runtime.#{@aws_region}.amazonaws.com"
    suffix = if mode == :buffered, do: "/invoke", else: "/invoke-with-response-stream"
    assert request.path == "/model/#{model_id(spec)}" <> suffix
  end

  defp assert_route(request, spec, wire, mode, _) do
    assert request.headers["authorization"] == "Bearer " <> @token
    assert request.headers["host"] == @region <> "-aiplatform.googleapis.com"

    {publisher, verb} =
      case {wire, mode} do
        {:gemini, :buffered} -> {"google", "generateContent"}
        {:gemini, :stream} -> {"google", "streamGenerateContent"}
        {:messages, :buffered} -> {"anthropic", "rawPredict"}
        {:messages, :stream} -> {"anthropic", "streamRawPredict"}
      end

    assert request.path ==
             "/v1/projects/#{@project}/locations/#{@region}/publishers/#{publisher}/models/#{model_id(spec)}:#{verb}"
  end

  defp assert_schema(%{json: body}, :chat) do
    assert [%{"function" => %{"name" => "effect", "parameters" => @envelope}}] = body["tools"]
  end

  defp assert_schema(%{json: body}, :responses) do
    assert [%{"name" => "effect", "parameters" => @envelope, "strict" => true}] = body["tools"]
  end

  defp assert_schema(%{json: body}, wire) when wire in [:messages, :bedrock] do
    assert [%{"name" => "effect", "input_schema" => @envelope}] = body["tools"]
    version = if wire == :messages, do: "vertex-2023-10-16", else: "bedrock-2023-05-31"
    assert body["anthropic_version"] == version
  end

  defp assert_schema(%{json: body}, :gemini) do
    assert [
             %{
               "functionDeclarations" => [
                 %{"name" => "effect", "parametersJsonSchema" => envelope}
               ]
             }
           ] =
             body["tools"]

    # Stock Gemini strips additionalProperties. ExAgent enforces the closed
    # outer envelope on receipt and validates the full logical schema locally.
    expected =
      @envelope
      |> Map.delete("additionalProperties")
      |> update_in(["properties", "arguments"], &Map.delete(&1, "additionalProperties"))

    assert envelope == expected
  end

  defp assert_exchange(body, :chat, ids) do
    assert [assistant] = Enum.filter(body["messages"], &(&1["role"] == "assistant"))

    assert Enum.map(assistant["tool_calls"], &{&1["id"], &1["function"]["arguments"]}) ==
             Enum.map(ids, &{&1, @valid})

    assert for(
             %{"role" => "tool", "tool_call_id" => id, "content" => "receipt"} <- body["messages"],
             do: id
           ) == ids
  end

  defp assert_exchange(body, :responses, ids) do
    assert for(
             %{"type" => "function_call", "call_id" => id, "arguments" => @valid} <- body["input"],
             do: id
           ) == ids

    assert for(
             %{"type" => "function_call_output", "call_id" => id, "output" => "receipt"} <-
               body["input"],
             do: id
           ) == ids
  end

  defp assert_exchange(body, wire, ids) when wire in [:messages, :bedrock] do
    blocks = Enum.flat_map(body["messages"], &List.wrap(&1["content"]))
    input = %{"arguments" => @args}
    assert for(%{"type" => "tool_use", "id" => id, "input" => ^input} <- blocks, do: id) == ids

    assert for(
             %{"type" => "tool_result", "tool_use_id" => id, "content" => "receipt"} <- blocks,
             do: id
           ) == ids
  end

  defp assert_exchange(body, :gemini, ids) do
    parts = Enum.flat_map(body["contents"], & &1["parts"])
    calls = for %{"functionCall" => call} <- parts, do: call
    returns = for %{"functionResponse" => reply} <- parts, do: reply

    assert calls ==
             List.duplicate(%{"name" => "effect", "args" => %{"arguments" => @args}}, length(ids))

    assert returns ==
             List.duplicate(
               %{"name" => "effect", "response" => %{"content" => "receipt"}},
               length(ids)
             )

    assert [%{"thoughtSignature" => signature} | _] =
             Enum.filter(parts, &Map.has_key?(&1, "functionCall"))

    assert signature == ReqLLMCloudWire.gemini_signature()
  end

  defp assert_recording(spec, mode, requests) do
    assert Enum.map(requests, & &1.json) == Map.fetch!(@recordings, {spec, to_string(mode)})
  end
end
