defmodule ExAgent.ReqLLMPricingTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Message, Model, ModelRequestParameters, ModelSettings, RequestError}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Fallback
  alias ExAgent.Models.ReqLLM, as: Adapter
  alias ExAgent.Test.MCPHTTPServer

  @luna "openai:gpt-6-luna"
  @fable "anthropic:claude-fable-5-2"

  test "Responses bills the returned tier even when the request chose a different one" do
    for {returned, cents} <- [
          {"flex", 0.005},
          {"default", 0.01},
          {"priority", 0.02},
          {"fast", 0.02}
        ] do
      model = buffered(@luna, responses(returned), service_tier: :flex)
      assert {:ok, %{usage: usage}, _} = request(model)
      assert_received {:wire, "/v1/responses", %{"service_tier" => "flex", "store" => false}, _}
      assert Usage.service_tier(usage) == returned
      assert_in_delta usage.accounting["cost"]["subtotal_cents"], cents, 0.0001
    end
  end

  test "Flex requires a catalogue mapping for the selected model and API" do
    assert %Adapter{} = Adapter.new(model: "openai:gpt-5.4", service_tier: "flex")

    chat_only = %{
      provider: :openai,
      id: "custom-flex",
      extra: %{
        wire: %{protocol: "openai_responses"},
        experimental: %{
          "modes" => %{
            "flex" => %{
              "supported" => true,
              "apis" => ["chat_completions"],
              "provider" => %{"body" => %{"service_tier" => "flex"}}
            }
          }
        }
      }
    }

    for spec <- ["openai:gpt-4", "openai:gpt-6.2-astra", chat_only], tier <- [:flex, "flex"] do
      assert_raise ArgumentError, ~r/:service_tier.*eligible.*Flex/, fn ->
        Adapter.new(model: spec, service_tier: tier)
      end
    end

    for tier <- [:flex, "flex"] do
      base = buffered("openai:gpt-4", chat_response("gpt-4"))
      model = %{base | service_tier: tier}
      messages = [Message.new_request([%Message.Part.User{content: "ok"}])]
      settings = %ModelSettings{max_tokens: 64}
      params = %ModelRequestParameters{}

      error =
        {:error, %RequestError{provider: :req_llm, reason: {:invalid_option, :service_tier}}}

      assert request(model) == error
      assert Model.validate_resume(model, messages, settings, params) == error

      literal = %Adapter{model: "openai:gpt-4", service_tier: tier}
      assert Enum.to_list(Model.request_stream(literal, messages, settings, params)) == [error]
      assert request(literal) == error
    end

    refute_received {:wire, _, _, _}
  end

  test "a Flex 429 falls through to Standard with the same C7 binding and one usage report" do
    handler = fn
      %{json: %{"service_tier" => "flex"}} ->
        body = %{"error" => %{"code" => "resource_unavailable", "message" => "Flex unavailable"}}
        {429, [{"content-type", "application/json"}], Jason.encode!(body)}

      %{json: %{"service_tier" => "default"}} ->
        {200, [{"content-type", "application/json"}], Jason.encode!(responses("default"))}
    end

    server = start_supervised!({MCPHTTPServer, owner: self(), handler: handler})
    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/v1")
    opts = [model: @luna, api_key: "fixture", base_url: url]
    flex = Adapter.new([service_tier: :flex] ++ opts)
    standard = Adapter.new([service_tier: :default] ++ opts)
    fallback = Fallback.new(models: [flex, standard], max_retries: 0, retry_statuses: [429])

    assert {:ok, binding} = Model.continuation_binding(flex)
    assert {:ok, ^binding} = Model.continuation_binding(standard)
    assert {:ok, _} = Model.continuation_binding(fallback)

    agent = ExAgent.new(model: fallback, model_settings: [max_tokens: 64])

    assert {:ok, %{output: "ok", request_count: 1, usage_status: :partial, usage: usage}} =
             ExAgent.run(agent, "ok")

    assert [%{json: %{"service_tier" => "flex"}}, %{json: %{"service_tier" => "default"}}] =
             MCPHTTPServer.journal(server)

    assert Usage.service_tier(usage) == "default"
    assert usage.input_tokens == 500
    assert usage.output_tokens == 100

    assert usage.accounting["cost"]["cents"] == nil
  end

  test "an absent, automatic or unrecognized billed tier cannot settle a tier-dependent cost" do
    for returned <- [nil, "auto", "new_tier"], requested <- [nil, "priority"] do
      model = buffered(@luna, responses(returned), service_tier: requested)
      assert {:ok, %{usage: usage}, _} = request(model)
      assert Usage.service_tier(usage) == if(returned == "new_tier", do: returned)

      assert %{"availability" => "partial", "cents" => nil, "subtotal_cents" => nil} =
               usage.accounting["cost"]
    end
  end

  test "a run reports unresolved cost coverage for a response whose tier is missing" do
    model = buffered(@luna, responses(nil), service_tier: :priority)
    agent = ExAgent.new(model: model, model_settings: [max_tokens: 64])
    assert {:ok, %{output: "ok", cost_cents: nil, usage: usage}} = ExAgent.run(agent, "ok")

    assert %{"availability" => "partial", "cents" => nil, "subtotal_cents" => nil} =
             usage.accounting["cost"]
  end

  test "Chat Completions sends its preference and keeps a tier-independent price" do
    model = buffered("openai:gpt-4", chat_response("gpt-4"), service_tier: :default)
    assert {:ok, %{usage: usage}, _} = request(model)

    assert_received {:wire, "/v1/chat/completions", %{"service_tier" => "default"}, _}
    assert Usage.service_tier(usage) == nil
    assert Usage.estimated_cost(usage) > 0
  end

  test "Chat Completions forwards the 30-minute cache policy for eligible models" do
    spec = %{provider: :openai, id: "gpt-5.6", extra: %{wire: %{protocol: "openai_chat"}}}
    response = chat_response("gpt-5.6")

    baseline = buffered(spec, response, profile: :text_v1)
    model = buffered(spec, response, profile: :text_v1, prompt_cache: [ttl: "30m"])
    assert Model.continuation_binding(model) == Model.continuation_binding(baseline)
    assert {:ok, %{usage: %{input_tokens: 100}}, _} = request(model, %ModelSettings{})

    assert_received {:wire, "/v1/chat/completions",
                     %{"prompt_cache_options" => %{"mode" => "implicit", "ttl" => "30m"}}, _}

    assert_raise ArgumentError, ~r/:prompt_cache/, fn ->
      Adapter.new(model: spec, profile: :text_v1, prompt_cache: [ttl: "12h"])
    end
  end

  test "Responses passes the cache TTL and cache key without changing the continuation binding" do
    response = responses("default", 100)
    base = buffered(@luna, response)
    assert {:ok, binding} = Model.continuation_binding(base)

    for ttl <- ["30m", "12h"] do
      model =
        buffered(@luna, response, service_tier: "auto", prompt_cache: [key: "cache", ttl: ttl])

      assert {:ok, ^binding} = Model.continuation_binding(model)
      assert {:ok, %{usage: usage}, _} = request(model)

      assert_received {:wire, "/v1/responses",
                       %{
                         "service_tier" => "auto",
                         "prompt_cache_key" => "cache",
                         "prompt_cache_options" => %{"mode" => "implicit", "ttl" => ^ttl}
                       }, _}

      assert usage.details["cache_creation_input_tokens"] == 100

      case ttl do
        "30m" ->
          assert_in_delta usage.accounting["cost"]["subtotal_cents"], 0.01025, 0.0001

        "12h" ->
          assert %{"availability" => "partial", "subtotal_cents" => nil} =
                   usage.accounting["cost"]
      end
    end
  end

  test "streaming preserves the billed tier from stock metadata" do
    events = [
      sse("response.output_text.delta", %{"item_id" => "msg_fixture", "delta" => "ok"}),
      sse("response.completed", %{"response" => responses("default")})
    ]

    server =
      start_supervised!(
        {MCPHTTPServer, owner: self(), handler: fn _ -> {:stream, events, nil} end}
      )

    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "/v1")
    model = Adapter.new(model: @luna, api_key: "fixture", base_url: url, service_tier: :priority)

    assert {:ok, %{usage: usage}} =
             ExAgent.run(ExAgent.new(model: model), "ok", stream_text: true)

    assert Usage.service_tier(usage) == "default"

    assert [%{json: %{"service_tier" => "priority", "stream" => true}}] =
             MCPHTTPServer.journal(server)
  end

  defp sse(type, fields),
    do: "event: #{type}\ndata: #{Jason.encode!(Map.put(fields, "type", type))}\n\n"

  test "validates unsupported pricing options and the Anthropic version before dispatch" do
    for {spec, opts, field} <- [
          {@luna, [service_tier: "unrecognized"], "service_tier"},
          {@fable, [service_tier: "priority"], "service_tier"},
          {@fable, [prompt_cache: [ttl: "12h"]], "prompt_cache"},
          {@fable, [provider_options: [anthropic_version: "2026-10-21"]], "anthropic_version"}
        ] do
      assert_raise ArgumentError, ~r/#{field}/, fn -> Adapter.new([model: spec] ++ opts) end
    end

    for speed <- [nil, "fast"] do
      assert_raise ArgumentError,
                   ~r/unknown or duplicate Models.ReqLLM options: \[:speed\]/,
                   fn ->
                     Adapter.new(model: @fable, speed: speed)
                   end
    end

    base = buffered(@fable, %{})
    future = %{base | provider_options: [anthropic_version: "2026-10-21"]}

    assert {:error, %RequestError{reason: {:invalid_option, :anthropic_version}}} =
             request(future, %ModelSettings{max_tokens: 64, temperature: 1.0})

    refute_received {:wire, _, _, _}
  end

  test "the qualified Anthropic version and returned tier use the stock Messages codec" do
    response = %{
      "id" => "msg_fixture",
      "type" => "message",
      "role" => "assistant",
      "model" => "claude-haiku-5-5",
      "content" => [%{"type" => "text", "text" => "ok"}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 100, "output_tokens" => 10, "service_tier" => "standard"}
    }

    model =
      buffered("anthropic:claude-haiku-5-5", response,
        reasoning_mode: :disabled,
        provider_options: [anthropic_version: "2023-06-01"]
      )

    assert {:ok, %{usage: usage}, _} = request(model)
    assert Usage.service_tier(usage) == "standard"
    assert_received {:wire, "/v1/messages", _, ["2023-06-01"]}
  end

  test "history encoding preserves a confirmed tier and legacy histories still restore" do
    legacy = Usage.qualify(%Usage{input_tokens: 10, output_tokens: 5})
    usage = Usage.with_service_tier(legacy, "flex")

    assert {:ok, [response]} =
             [Message.new_response([], usage: usage)] |> Message.to_json() |> Message.from_json()

    assert response.usage == usage
    assert Usage.to_map(usage)["accounting"]["service_tier"] == "flex"
    assert Usage.service_tier(Usage.from_map!(Usage.to_map(legacy))) == nil
    assert Usage.service_tier(Usage.for_export(usage)) == "flex"
    assert Usage.service_tier(Usage.add(usage, usage)) == "flex"

    assert Usage.service_tier(Usage.add(usage, Usage.with_service_tier(legacy, "priority"))) ==
             nil

    assert Usage.service_tier(Usage.add(usage, legacy)) == nil
  end

  defp buffered(spec, body, opts \\ []) do
    owner = self()

    transport =
      ExAgent.Test.ReqTransport.bind(fn req ->
        send(owner, {
          :wire,
          req.url.path,
          Jason.decode!(IO.iodata_to_binary(req.body)),
          Req.Request.get_header(req, "anthropic-version")
        })

        {req, Req.Response.new(status: 200, body: body)}
      end)

    Adapter.new([model: spec, api_key: "fixture", http_options: [adapter: transport]] ++ opts)
  end

  defp request(model, settings \\ %ModelSettings{max_tokens: 64}),
    do:
      Model.request(
        model,
        [Message.new_request([%Message.Part.User{content: "ok"}])],
        settings,
        %ModelRequestParameters{}
      )

  defp chat_response(model) do
    %{
      "id" => "chat_fixture",
      "model" => model,
      "choices" => [
        %{
          "index" => 0,
          "message" => %{"role" => "assistant", "content" => "ok"},
          "finish_reason" => "stop"
        }
      ],
      "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 10}
    }
  end

  defp responses(tier, writes \\ 0) do
    %{
      "id" => "resp_fixture",
      "status" => "completed",
      "model" => "gpt-6-luna",
      "output" => [
        %{
          "type" => "message",
          "id" => "msg_fixture",
          "role" => "assistant",
          "status" => "completed",
          "content" => [%{"type" => "output_text", "text" => "ok"}]
        }
      ],
      "usage" => %{
        "input_tokens" => 500,
        "output_tokens" => 100,
        "input_tokens_details" => %{"cached_tokens" => 0, "cache_write_tokens" => writes}
      }
    }
    |> then(fn body -> if tier, do: Map.put(body, "service_tier", tier), else: body end)
  end
end
