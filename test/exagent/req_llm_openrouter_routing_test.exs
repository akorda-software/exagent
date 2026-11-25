defmodule ExAgent.ReqLLMOpenRouterRoutingTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Message, Model, ModelSettings, ModelRequestParameters, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Models.ReqLLM, as: Adapter

  defp model(
         opts \\ [],
         usage_for_request \\ fn _ -> %{"prompt_tokens" => 1, "completion_tokens" => 1} end
       ) do
    owner = self()
    {text_reply, opts} = Keyword.pop(opts, :fixture_text)
    counter = start_supervised!({Agent, fn -> 0 end}, id: make_ref())

    transport = fn request ->
      n = Agent.get_and_update(counter, &{&1, &1 + 1})
      send(owner, {:http, n, Jason.decode!(IO.iodata_to_binary(request.body))})

      message =
        if n == 0 and is_nil(text_reply),
          do: %{
            "role" => "assistant",
            "tool_calls" => [
              %{
                "id" => "routed-call",
                "type" => "function",
                "function" => %{
                  "name" => "effect",
                  "arguments" => Jason.encode!(%{"arguments" => %{"value" => 7}})
                }
              }
            ]
          },
          else: %{"role" => "assistant", "content" => text_reply || "done"}

      body = %{
        "id" => "fixture",
        "model" => "routed-fixture",
        "choices" => [
          %{
            "index" => 0,
            "message" => message,
            "finish_reason" => if(message["tool_calls"], do: "tool_calls", else: "stop")
          }
        ],
        "usage" => usage_for_request.(n)
      }

      {request,
       Req.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(body)
       )}
    end

    Adapter.new(
      Keyword.merge(
        [
          model: %{
            provider: :openrouter,
            id: "routed-fixture",
            capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}},
            extra: %{wire: %{protocol: "openai_chat"}}
          },
          api_key: "synthetic",
          base_url: "https://fixture.invalid/v1",
          profile: :openrouter_chat_tools_v1,
          provider_options: [
            openrouter_provider: %{order: ["decart"], only: ["decart"], allow_fallbacks: false},
            app_title: "fixture"
          ],
          http_options: [adapter: ExAgent.Test.ReqTransport.bind(transport)]
        ],
        opts
      )
    )
  end

  test "provider cost takes precedence over catalogue pricing at tool admission" do
    pricing = %{
      currency: "USD",
      components: [
        %{id: "token.input", kind: "token", unit: "token", per: 1_000_000, rate: 1.0},
        %{id: "token.output", kind: "token", unit: "token", per: 1_000_000, rate: 2.0}
      ]
    }

    limits = %ExAgent.UsageLimits{accounting: :estimated, request_limit: 2, max_budget_cents: 5}

    for {charge, cents} <- [{0.125, 12.5}, {0.0, 0.0}, {nil, 0.2}] do
      tokens = %{"prompt_tokens" => 1000, "completion_tokens" => 500}
      first_usage = if is_nil(charge), do: tokens, else: Map.put(tokens, "cost", charge)

      adapter =
        model([], fn
          0 -> first_usage
          _ -> %{"prompt_tokens" => 0, "completion_tokens" => 0}
        end)

      priced = %{adapter | model: Map.put(adapter.model, :pricing, pricing)}
      agent = ExAgent.new(model: priced, tools: [tool()], usage_limits: limits)
      outcome = ExAgent.run(agent, "issue receipt")
      assert_received {:http, 0, _}

      result =
        if cents > limits.max_budget_cents do
          assert {:error,
                  %{reason: {:usage_limit_exceeded, :budget_cents, ^cents}, partial: partial}} =
                   outcome

          partial
        else
          assert {:ok, %{status: :succeeded} = complete} = outcome
          assert_received {:effect, %{"value" => 7}}
          assert_received {:http, 1, _}
          complete
        end

      assert result.usage.accounting["cost"]["quality"] == "estimated"
      assert_in_delta result.usage.accounting["cost"]["subtotal_cents"], cents, 0.000001

      # The second turn's zero input and output is unknown, never zero, so a
      # run that reached it has only a known subtotal, not an exact cost.
      if cents > limits.max_budget_cents,
        do: assert_in_delta(result.cost_cents, cents, 0.000001),
        else: assert(result.cost_cents == nil and result.cost_status == :unknown)

      refute_received {:effect, _}
      refute_received {:http, _, _}
    end
  end

  defp tool do
    owner = self()

    Tool.new(
      name: "effect",
      parameters_json_schema: %{
        type: "object",
        properties: %{value: %{type: "integer"}},
        required: ["value"],
        additionalProperties: false
      },
      call: fn _ctx, args ->
        send(owner, {:effect, args})
        "receipt"
      end
    )
  end

  test "OpenRouter resolves a named map branch through the stock envelope" do
    schema = tool().parameters_json_schema
    adapter = model()

    assert_raise ArgumentError, ~r/native/, fn ->
      ExAgent.new(model: adapter, output: schema, output_mode: :native)
    end

    agent =
      ExAgent.new(model: adapter, output: [ExAgent.Output.tool(schema, name: "effect"), :text])

    assert {:ok, %{output: %{"value" => 7}, output_name: "effect"}} = ExAgent.run(agent, "go")
    assert_receive {:http, 0, %{"tools" => [_]}}

    prompted =
      ExAgent.new(
        model: model(fixture_text: ~s({"value":7})),
        output: schema,
        output_mode: :prompted
      )

    assert {:ok, %{output: %{"value" => 7}}} = ExAgent.run(prompted, "go")
    assert_receive {:http, 0, body}
    refute body["tools"]
    assert inspect(body["messages"]) =~ "matches this JSON Schema"
  end

  test "explicit stock OpenRouter routing survives the full envelope loop and tool history" do
    agent = ExAgent.new(model: model(), tools: [tool()], model_settings: [max_tokens: 200])
    assert {:ok, result} = ExAgent.run(agent, "go")
    assert result.output == "done" and result.request_count == 2
    assert_receive {:effect, %{"value" => 7}}
    refute_receive {:effect, _}, 0

    for n <- 0..1 do
      assert_receive {:http, ^n, body}

      assert body["provider"] == %{
               "order" => ["decart"],
               "only" => ["decart"],
               "allow_fallbacks" => false
             }

      assert body["model"] == "routed-fixture"

      assert body["tools"] |> hd() |> get_in(["function", "parameters", "required"]) == [
               "arguments"
             ]
    end

    assert Message.from_json(Message.to_json(result.messages)) == {:ok, result.messages}
  end

  @tag :job_notice
  test "OpenRouter: a restored job notice keeps its host name and user role" do
    notice = %Part.JobNotice{
      job_id: "job_fixture",
      tool_name: ~s(lookup "résumé"),
      status: :failed
    }

    agent = ExAgent.new(model: model(fixture_text: "Observed"))
    server = start_supervised!({ExAgent.Server, agent: agent})
    :ok = ExAgent.Test.ReqTransport.allow(server)
    assert {:ok, %{output: "Observed", messages: messages}} = ExAgent.Server.chat(server, notice)

    assert {:ok, [%Message.Request{parts: [^notice]}, %Message.Response{}] = restored} =
             messages |> Message.to_json() |> Message.from_json()

    assert {:ok, %{output: "Observed"}} =
             ExAgent.run(agent, "Carry on", message_history: restored)

    assert_receive {:http, 0, first}
    assert_receive {:http, 1, replay}
    wire = %{"role" => "user", "name" => "exagent_host", "content" => Part.JobNotice.text(notice)}
    assert first["messages"] == [wire]
    assert [^wire, %{"role" => "assistant"}, %{"role" => "user"}] = replay["messages"]
  end

  test "prompt_cache marks the system prefix and the newest message on every request" do
    agent =
      ExAgent.new(
        model: model(prompt_cache: [ttl: "1h"]),
        tools: [tool()],
        instructions: "Stable instructions."
      )

    assert {:ok, %{output: "done"} = result} = ExAgent.run(agent, "go")
    control = %{"type" => "ephemeral", "ttl" => "1h"}

    for n <- 0..1 do
      assert_receive {:http, ^n, body}

      marked =
        for {message, index} <- Enum.with_index(body["messages"]),
            is_list(message["content"]),
            Enum.any?(message["content"], &(&1["cache_control"] == control)),
            do: index

      last_system =
        body["messages"]
        |> Enum.with_index()
        |> Enum.filter(fn {message, _} -> message["role"] == "system" end)
        |> List.last()
        |> elem(1)

      assert marked == [last_system, length(body["messages"]) - 1]
    end

    assert {:ok, binding} = Model.continuation_binding(model(prompt_cache: true))
    assert {:ok, ^binding} = Model.continuation_binding(model())
    assert Message.from_json(Message.to_json(result.messages)) == {:ok, result.messages}
  end

  test "prompt_cache rejects options the provider cannot honour at construction" do
    for cache <- [[key: "tenant"], [ttl: "2h"], [ttl: "5m", ttl: "1h"]] do
      assert_raise ArgumentError, ~r/:prompt_cache: expected .* for :openrouter/, fn ->
        model(prompt_cache: cache)
      end
    end

    # The request keeps the check as a guard for a struct changed after `new/1`.
    for {cache, reason} <- [
          {[key: "tenant"], {:unsupported_options, :prompt_cache}},
          {[ttl: "2h"], {:invalid_option, :prompt_cache}}
        ] do
      changed = %{model() | prompt_cache: cache}

      assert {:error, %ExAgent.RunError{reason: {:model_request_failed, error}}} =
               ExAgent.run(ExAgent.new(model: changed), "go")

      assert error.reason == reason
    end

    assert_raise ArgumentError, ~r/^invalid Models.ReqLLM option :prompt_cache/, fn ->
      model(prompt_cache: :yes)
    end

    refute_receive {:http, _, _}, 0
  end

  test "reasoning none routes without a duplicate budget or temperature" do
    m = model(reasoning_mode: :disabled)

    m =
      put_in(m.model.capabilities.reasoning, %{
        enabled: true,
        effort: %{supported: true, values: ["none"]},
        thinking: %{disable_supported: true}
      })

    assert {:ok, _} =
             ExAgent.run(
               ExAgent.new(model: m, tools: [tool()], model_settings: [max_tokens: 128]),
               "go"
             )

    assert_receive {:http, 0, body}
    assert body["reasoning_effort"] == "none"
    assert body["max_tokens"] == 128
    refute Map.has_key?(body, "max_completion_tokens")
    refute Map.has_key?(body, "temperature")
    assert {:ok, binding} = Model.continuation_binding(m)
    refute Jason.encode!(binding) =~ "synthetic"

    assert Model.continuation_binding(%{
             m
             | provider_options: [openrouter_provider: %{only: ["io-net"]}]
           }) != {:ok, binding}
  end

  test "ordinary routed executions bind routing before IO and reject rerouted history" do
    m = model()
    other = %{m | provider_options: [openrouter_provider: %{only: ["io-net"]}]}
    assert {:ok, binding} = Model.continuation_binding(m)
    assert is_map(binding)
    assert Model.continuation_binding(other) != {:ok, binding}
    refute Jason.encode!(binding) =~ "synthetic"

    assert {:ok, result} = ExAgent.run(ExAgent.new(model: m, tools: [tool()]), "go")
    for n <- 0..1, do: assert_receive({:http, ^n, _})
    assert_receive {:effect, _}
    assert Message.from_json(Message.to_json(result.messages)) == {:ok, result.messages}

    assert {:error, %ExAgent.RequestError{reason: {:continuation_mismatch, :routing}}} =
             Model.validate_resume(
               other,
               result.messages,
               %ModelSettings{},
               %ModelRequestParameters{function_tools: [tool()]}
             )

    refute_receive {:http, _, _}, 0
    refute_receive {:effect, _}, 0
  end

  test "old Chat and unqualified OpenRouter profiles remain closed" do
    assert_raise ArgumentError, ~r/declares profile :openrouter_chat_tools_v1/, fn ->
      model(profile: :chat_tools_v1)
    end

    assert {:error, %ExAgent.RequestError{}} =
             Model.request(
               model(profile: :text_v1),
               [],
               %ModelSettings{},
               %ModelRequestParameters{
                 function_tools: [tool()]
               }
             )

    # OpenRouter has no native output profile.
    native = model([])

    assert {:error, _} =
             Model.request(native, [], %ModelSettings{}, %ModelRequestParameters{
               output_mode: :native,
               output_object: %{json_schema: %{type: "object"}}
             })

    refute_receive {:http, _, _}, 0
    refute_receive {:effect, _}, 0
  end

  test "routing is bounded and cannot carry unrelated wire settings" do
    for options <- [
          [openrouter_provider: %{model: "other"}],
          [openrouter_provider: %{only: []}],
          [openrouter_provider: %{only: [1]}],
          [openrouter_provider: %{allow_fallbacks: "false"}],
          [openrouter_provider: %{only: List.duplicate("x", 33)}],
          [openrouter_provider: %{only: [String.duplicate("x", 129)]}],
          [openrouter_provider: %{only: ["decart"]}, reasoning_effort: :none],
          [openrouter_provider: %{only: ["decart"]}, store: true]
        ] do
      assert {:error, _} =
               Model.request(
                 model(provider_options: options),
                 [],
                 %ModelSettings{},
                 %ModelRequestParameters{function_tools: [tool()]}
               )
    end

    refute_receive {:http, _, _}, 0
  end
end
