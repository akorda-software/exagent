defmodule ExAgent.CapabilityAnswersTest do
  # K4/K5 cut 10: a capability can answer for the model ({:skip, response}),
  # recover a failed request ({:recover, response}) and deny a tool call
  # ({:skip, {:deny, message}}) without widening any authority.
  use ExUnit.Case, async: true

  alias ExAgent.Coordination.Composition
  alias ExAgent.{Permissions, RunError, Store, Tool}
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Models.Test

  defmodule Cached do
    use ExAgent.Capability
    defstruct [:answer]

    def before_model_request(%{answer: answer}, _req, _ctx), do: {:skip, answer}
  end

  defmodule Fallback do
    use ExAgent.Capability
    defstruct [:owner]

    def on_model_request_error(cap, reason, _req, _ctx) do
      send(cap.owner, {:error_hook, reason})

      {:recover,
       %Response{
         finish_reason: :stop,
         parts: [%Part.Text{content: "fallback"}],
         model_name: "fallback"
       }}
    end
  end

  defmodule ReadOnly do
    use ExAgent.Capability
    defstruct message: "Read-only session."

    def before_tool_call(cap, _call, _ctx), do: {:skip, {:deny, cap.message}}
  end

  # Appends a part to whatever answer reaches the after-model stage.
  defmodule Extend do
    use ExAgent.Capability
    defstruct part: %Part.ToolCall{tool_name: "effect", tool_call_id: "added", args: %{}}

    def after_model_request(cap, %Response{parts: parts} = response, _req, _ctx),
      do: {:ok, %{response | parts: parts ++ [cap.part]}}
  end

  defmodule SkipFirst do
    use ExAgent.Capability

    def before_model_request(_cap, req, _ctx),
      do:
        if(req.step == 1,
          do: {:skip, %Response{finish_reason: :stop, parts: [%Part.Text{content: "cached"}]}},
          else: {:ok, req}
        )
  end

  # A provider failure whose partial response reports `usage`.
  defmodule PartialFailure do
    @behaviour ExAgent.Model
    defstruct [:usage]

    def request(model, _messages, _settings, _params) do
      partial = %Response{parts: [%Part.Text{content: "part"}], usage: model.usage}
      {:error, %ExAgent.RequestError{provider: :test, reason: :down, partial_response: partial}}
    end

    def model_name(_), do: "partial"
    def system(_), do: "test"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
  end

  defmodule Trace do
    use ExAgent.Capability
    def after_model_request(_cap, response, _req, ctx), do: tag(ctx, :after_model, response)
    def before_tool_call(_cap, call, ctx), do: tag(ctx, :before_tool, call)

    defp tag(ctx, phase, value) do
      send(ctx.deps.owner, {:hook, phase})
      {:ok, value}
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "capability-answers")}
  end

  defp answer(text), do: %Response{finish_reason: :stop, parts: [%Part.Text{content: text}]}

  defp observed(name) do
    owner = self()
    ref = make_ref()
    events = for stage <- [:start, :stop, :exception], do: [:exagent, :model, :request, stage]

    :telemetry.attach_many(
      "answers-#{inspect(ref)}",
      events,
      &__MODULE__.forward/4,
      {owner, name}
    )

    on_exit(fn -> :telemetry.detach("answers-#{inspect(ref)}") end)
  end

  def forward(event, _measurements, %{agent: name} = meta, {owner, name}),
    do: send(owner, {:telemetry, List.last(event), meta})

  def forward(_event, _measurements, _meta, _config), do: :ok

  defp never_called do
    owner = self()

    %Test{
      script: [
        fn _, _ ->
          send(owner, :model_called)
          "model"
        end
      ]
    }
  end

  defp effect(owner) do
    Tool.new(
      name: "effect",
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object", "properties" => %{}},
      call: fn _ ->
        send(owner, :effect_ran)
        "done"
      end
    )
  end

  defp call,
    do: {:tool_calls, [%Part.ToolCall{tool_name: "effect", tool_call_id: "c1", args: %{}}]}

  defp returns(messages),
    do: for(%Request{parts: parts} <- messages, %Part.ToolReturn{} = p <- parts, do: p)

  defp config(store, id),
    do: %{
      store: store,
      id: id,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "capability-answers", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test-model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

  describe "{:skip, response} before the model" do
    test "answers the step without a request, with explicit zero usage" do
      observed("skipper")

      agent =
        ExAgent.new(
          name: "skipper",
          model: never_called(),
          capabilities: [Trace, %Cached{answer: answer("cached")}]
        )

      assert {:ok, result} = ExAgent.run(agent, "hi", deps: %{owner: self()})
      assert %{output: "cached", request_count: 0} = result
      assert [%Request{}, %Response{usage: usage, finish_reason: :stop}] = result.messages
      assert usage == Usage.sum([])
      assert {usage.input_tokens, usage.output_tokens} == {0, 0}
      assert {result.usage.input_tokens, result.usage.output_tokens} == {0, 0}

      # The answer takes the model's path: after-model hooks still run.
      assert_received {:hook, :after_model}
      refute_received :model_called
      refute_received {:telemetry, _, _}
    end

    test "rejects an answer with tool calls or provider continuation before any IO" do
      bad = [
        {answer(<<255>>), {:invalid_field, :parts}},
        {Map.delete(answer("missing field"), :timestamp), :invalid_return},
        {%{answer("x") | timestamp: Map.delete(DateTime.utc_now(), :hour)},
         {:invalid_field, :timestamp}},
        {Map.put(answer("unknown field"), :extra, true), :invalid_return},
        {%{answer("x") | parts: [%Part.Text{content: "x"} | :bad]}, {:invalid_field, :parts}},
        {%Response{parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "c", args: %{}}]},
         {:invalid_field, :parts}},
        # Thinking without the provider's continuation is foreign history.
        {%Response{parts: [%Part.Thinking{content: "t"}, %Part.Text{content: "x"}]},
         {:invalid_field, :parts}},
        {%{answer("x") | continuation: %{"items" => []}}, {:invalid_field, :continuation}},
        {%{answer("x") | payload_omitted: ExAgent.Retention.marker(:response, 5000, 1000)},
         {:invalid_field, :payload_omitted}},
        {%{answer("x") | finish_reason: :length}, {:invalid_field, :finish_reason}},
        {%{answer("x") | finish_reason: :cancelled}, {:invalid_field, :finish_reason}},
        {%{answer("x") | finish_reason: nil}, {:invalid_field, :finish_reason}},
        {:cached, :invalid_return}
      ]

      for {response, reason} <- bad do
        agent = ExAgent.new(model: never_called(), capabilities: [%Cached{answer: response}])

        assert {:error,
                %RunError{reason: {:capability_failed, Cached, :before_model_request, ^reason}}} =
                 ExAgent.run(agent, "hi")
      end

      refute_received :model_called
    end

    test "stays text only through later hooks, for a skip and a recover" do
      owner = self()
      failing = %Test{script: [fn _, _ -> raise "provider down" end]}

      for supplier <- [%Cached{answer: answer("cached")}, %Fallback{owner: owner}],
          part <- [nil, %Part.Thinking{content: "added thought"}, %Part.Text{content: <<255>>}] do
        extend = if part, do: %Extend{part: part}, else: %Extend{}

        agent =
          ExAgent.new(model: failing, tools: [effect(owner)], capabilities: [extend, supplier])

        assert {:error,
                %RunError{
                  reason:
                    {:capability_failed, Extend, :after_model_request, {:invalid_field, :parts}}
                }} = ExAgent.run(agent, "hi")
      end

      refute_received :effect_ran
    end

    test "a text answer is portable history for the next provider request" do
      parent = self()

      transport = fn request ->
        send(parent, {:wire, Jason.decode!(IO.iodata_to_binary(request.body))})

        body = %{
          "id" => "answers-1",
          "model" => "answers",
          "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5},
          "choices" => [
            %{
              "index" => 0,
              "message" => %{"role" => "assistant", "content" => "from provider"},
              "finish_reason" => "stop"
            }
          ]
        }

        {request,
         Req.Response.new(
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: Jason.encode!(body)
         )}
      end

      model =
        ExAgent.Models.ReqLLM.new(
          model: %{
            provider: :openai,
            id: "answers",
            extra: %{wire: %{protocol: "openai_chat"}},
            capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}}
          },
          api_key: "synthetic-answers-key",
          base_url: "https://fixture.invalid/v1",
          profile: :chat_tools_v1,
          http_options: [adapter: ExAgent.Test.ReqTransport.bind(transport)]
        )

      retry_first = fn output, ctx ->
        if ctx.run_step == 1, do: raise(ExAgent.ModelRetry, message: "again"), else: {:ok, output}
      end

      agent =
        ExAgent.new(
          model: model,
          capabilities: [SkipFirst],
          output_validators: [retry_first],
          output_retries: 1
        )

      assert {:ok, %{output: "from provider", request_count: 1}} = ExAgent.run(agent, "hi")
      assert_received {:wire, %{"messages" => messages}}
      assert Enum.any?(messages, &(&1["role"] == "assistant" and inspect(&1) =~ "cached"))
    end

    test "is unsupported in a durable run", %{store: store} do
      agent =
        ExAgent.new(model: never_called(), capabilities: [%Cached{answer: answer("cached")}])

      assert {:error, %RunError{reason: {:unsupported, {:capability_skip, :continuation}}}} =
               ExAgent.run(agent, "hi", continuation: config(store, "skip"))

      refute_received :model_called
    end
  end

  describe "{:recover, response} on a model failure" do
    test "answers for a failed request and keeps its unknown usage" do
      observed("recovering")
      failing = %Test{script: [fn _, _ -> raise "provider down" end]}

      agent =
        ExAgent.new(name: "recovering", model: failing, capabilities: [%Fallback{owner: self()}])

      assert {:ok, %{output: "fallback", request_count: 1, usage_status: :unknown} = result} =
               ExAgent.run(agent, "hi")

      assert_received {:error_hook, {:model_request_failed, %ExAgent.RequestError{}}}
      assert %Response{usage: nil, model_name: "fallback"} = List.last(result.messages)

      # The request's own telemetry still reports its failure.
      assert_received {:telemetry, :start, _}
      assert_received {:telemetry, :exception, %{reason: %{type: _}}}
      refute_received {:telemetry, :stop, _}
    end

    test "keeps the failed request's accounting checks" do
      fallback = [%Fallback{owner: self()}]
      failing = %Test{script: [fn _, _ -> raise "provider down" end]}
      limits = %ExAgent.UsageLimits{total_tokens_limit: 1_000}

      # Strict accounting cannot bill an unreported request, recovered or not.
      agent = ExAgent.new(model: failing, usage_limits: limits, capabilities: fallback)

      assert {:error, %RunError{reason: {:accounting_unavailable, _, :missing}}} =
               ExAgent.run(agent, "hi")

      invalid = %PartialFailure{usage: %Usage{input_tokens: -5, output_tokens: 1}}
      agent = ExAgent.new(model: invalid, capabilities: fallback)
      assert {:error, %RunError{reason: :invalid_model_usage}} = ExAgent.run(agent, "hi")

      # A valid partial report is kept and the answer recovers.
      valid = %PartialFailure{usage: %Usage{input_tokens: 5, output_tokens: 1}}
      agent = ExAgent.new(model: valid, capabilities: fallback)
      assert {:ok, %{output: "fallback", usage: usage}} = ExAgent.run(agent, "hi")
      assert {usage.input_tokens, usage.output_tokens} == {5, 1}
    end

    test "never sees a deadline" do
      slow = %Test{script: [fn _, _ -> Process.sleep(1_000) && "late" end]}
      agent = ExAgent.new(model: slow, capabilities: [%Fallback{owner: self()}])
      deadline = System.monotonic_time(:millisecond) + 200

      assert {:error, %RunError{reason: :deadline_exceeded}} =
               ExAgent.run(agent, "hi", deadline: deadline)

      refute_received {:error_hook, _}
    end

    test "is unsupported in a durable run", %{store: store} do
      failing = %Test{script: [fn _, _ -> raise "provider down" end]}
      agent = ExAgent.new(model: failing, capabilities: [%Fallback{owner: self()}])

      assert {:error, %RunError{reason: {:unsupported, {:capability_recover, :continuation}}}} =
               ExAgent.run(agent, "hi", continuation: config(store, "recover"))
    end
  end

  describe "{:skip, {:deny, message}} before a tool" do
    test "denies without the approver, the tool or later hooks" do
      owner = self()

      agent =
        ExAgent.new(
          model: %Test{script: [call(), "understood"]},
          tools: [effect(owner)],
          capabilities: [%ReadOnly{}, Trace]
        )

      assert {:ok, %{output: "understood"} = result} =
               ExAgent.run(agent, "go",
                 deps: %{owner: owner},
                 permissions: Permissions.new!(rules: [{"effect", :ask}]),
                 approve: fn _ ->
                   send(owner, :approver_called)
                   :approve
                 end
               )

      assert [%Part.ToolReturn{status: :denied, content: "Read-only session."}] =
               returns(result.messages)

      refute_received :approver_called
      refute_received :effect_ran
      refute_received {:hook, :before_tool}
    end

    test "rejects an empty or oversized message" do
      for message <- ["", String.duplicate("a", 4097), :no] do
        agent =
          ExAgent.new(
            model: %Test{script: [call(), "unused"]},
            tools: [effect(self())],
            capabilities: [%ReadOnly{message: message}]
          )

        assert {:error,
                %RunError{
                  reason:
                    {:capability_failed, ReadOnly, :before_tool_call, {:invalid_field, :message}}
                }} = ExAgent.run(agent, "go")
      end

      refute_received :effect_ran
    end

    test "settles a durable run's call without an effect", %{store: store} do
      owner = self()

      agent =
        ExAgent.new(
          model: %Test{script: [call(), "understood"]},
          tools: [effect(owner)],
          capabilities: [%ReadOnly{}]
        )

      assert {:ok, %{output: "understood"} = result} =
               ExAgent.run(agent, "go", continuation: config(store, "deny"))

      assert [%Part.ToolReturn{status: :denied}] = returns(result.messages)
      refute_received :effect_ran
    end

    test "is recorded as capability_denied in a durable composition", %{store: store} do
      owner = self()

      step = %{
        id: "A",
        agent:
          ExAgent.new(
            model: %Test{script: [call(), "understood"]},
            tools: [effect(owner)],
            capabilities: [%ReadOnly{}]
          ),
        definition: %{id: "leaf", version: "1"},
        policy: %{id: "policy", version: "1"},
        model_ref: %{id: "model", version: "1"},
        output_ref: %{id: "output", version: "1"},
        model_codec: %{
          dump: fn m -> {:ok, %{"index" => m.index}} end,
          load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
        }
      }

      definition = Composition.new(id: "denied", version: "1", steps: [step])

      config = %{
        store: store,
        id: "composition",
        policy: %{"id" => "policy", "version" => "1"},
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 60_000
      }

      assert {:ok, %{output: "understood"}} =
               Composition.run(definition, "go", continuation: config)

      refute_received :effect_ran
      {:ok, record} = Store.load_record(store, :agent, "composition")
      [batch] = Map.values(record["execution"]["progress"]["runtime"]["tool_batches"])
      call = batch["calls"]["c1"]

      assert %{"kind" => "host", "phase" => "unprepared", "reason" => "capability_denied"} =
               call["source"]

      assert {:ok, [%Request{parts: [%Part.ToolReturn{status: :denied} = part]}]} =
               ExAgent.Message.from_json(call["result"])

      assert part.content == "Read-only session."
    end
  end
end
