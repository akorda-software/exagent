defmodule ExAgent.ContextOverflowTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log
  alias ExAgent.{Compaction, Guardrail, Message, RequestError, Tool}
  alias ExAgent.Message.{Part, Response, Usage}
  alias ExAgent.Models.{Fallback, ReqLLM}
  alias ExAgent.Test.MCPHTTPServer

  @router %{
    provider: :openrouter,
    id: "fixture/plain",
    capabilities: %{tools: %{enabled: true}, reasoning: %{enabled: false}},
    extra: %{wire: %{protocol: "openai_chat"}}
  }
  @fixtures [
    {:openai, "openai:gpt-5.5",
     %{
       "code" => "context_length_exceeded",
       "message" => "private fixture",
       "usage" => %{"prompt_tokens" => 17}
     }},
    {:anthropic, "anthropic:claude-sonnet-4-5",
     %{
       "type" => "invalid_request_error",
       "message" => "prompt is too long: 22 tokens > 20 maximum"
     }},
    {:google, "google:gemini-3.5-flash-lite",
     %{
       "code" => 400,
       "status" => "INVALID_ARGUMENT",
       "message" =>
         "The input token count (22) exceeds the maximum number of tokens allowed (20)."
     }},
    {:openrouter, @router,
     %{
       "code" => 400,
       "message" =>
         "This endpoint's maximum context length is 20 tokens. However, you requested 22 tokens."
     }}
  ]

  for {provider, spec, detail} <- @fixtures do
    @tag provider: provider, spec: spec, detail: detail
    test "#{provider} input-window rejection is typed and unrelated 400s stay generic", c do
      for {detail, expected} <- [
            {c.detail, :context_overflow},
            {%{
               "code" => 400,
               "type" => "invalid_request_error",
               "status" => "INVALID_ARGUMENT",
               "message" =>
                 "Invalid schema: 'input token count exceeds the maximum number of tokens' is not a field."
             }, :model_request_failed}
          ] do
        server =
          start_supervised!(
            {MCPHTTPServer,
             owner: self(),
             handler: fn _ ->
               {400, [{"content-type", "application/json"}], Jason.encode!(%{"error" => detail})}
             end},
            id: make_ref()
          )

        url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")
        model = ReqLLM.new(model: c.spec, base_url: url, api_key: "synthetic")

        for stream <- [false, true] do
          assert {:error,
                  %{
                    reason:
                      {:model_request_failed,
                       %RequestError{
                         reason: ^expected,
                         provider: provider,
                         status: 400,
                         body: nil
                       }},
                    partial: partial
                  }} =
                   ExAgent.run(ExAgent.new(model: model), "hello", stream_text: stream)

          assert provider == c.provider
          assert partial.request_count == 1
          expected_input = if c.provider == :openai and expected == :context_overflow, do: 17
          assert partial.usage_status == if(expected_input, do: :partial, else: :unknown)
          assert partial.usage.input_tokens == expected_input
          assert partial.usage.output_tokens == nil
        end
      end
    end
  end

  defmodule Script do
    @behaviour ExAgent.Model
    defstruct [:owner, :items, index: 0]
    def model_name(_), do: "script"
    def system(_), do: "fixture"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
    def validate_resume(_, _, _, _), do: :ok

    def request(model, messages, _, _) do
      send(model.owner, {:sent, model.index, messages})
      next = %{model | index: model.index + 1}

      case Enum.fetch!(model.items, model.index) do
        {:error, report} ->
          partial = if report, do: %Response{parts: [], usage: report}

          {:error,
           %RequestError{
             provider: :test,
             status: 400,
             reason: :context_overflow,
             partial_response: partial,
             model: next
           }}

        callback when is_function(callback, 1) ->
          {:ok, callback.(messages), next}

        response ->
          {:ok, response, next}
      end
    end

    def request_stream(model, messages, settings, params) do
      case Enum.fetch!(model.items, model.index) do
        {:emit, event} ->
          send(model.owner, {:sent, model.index, messages})

          [
            event,
            {:error,
             %RequestError{
               provider: :test,
               status: 400,
               reason: :context_overflow,
               partial_response: %Response{
                 parts: [],
                 usage: %Usage{input_tokens: 3, output_tokens: nil}
               }
             }}
          ]

        _ ->
          case request(model, messages, settings, params) do
            {:ok, response, next} -> [{:response, response, next}]
            error -> [error]
          end
      end
    end
  end

  defp policy, do: {Compaction.ClearToolResults, [threshold_tokens: 0, keep_recent: 0]}

  defp summary,
    do:
      {Compaction.Summary, [threshold_tokens: 0, keep_recent: 0, summarize: fn _ -> "short" end]}

  defp history, do: [Message.new_request([%Part.User{content: String.duplicate("old ", 300)}])]

  defp answer,
    do: %Response{
      parts: [%Part.Text{content: "done"}],
      finish_reason: :stop,
      usage: %Usage{input_tokens: 5, output_tokens: 2}
    }

  defp agent(items, opts), do: ExAgent.new([model: %Script{owner: self(), items: items}] ++ opts)

  test "Gemini rejection settles the reported total and qualifies sparse dimensions" do
    detail = %{
      "status" => "INVALID_ARGUMENT",
      "message" => "The input token count (40) exceeds the maximum number of tokens allowed (18)."
    }

    classify = fn report ->
      {:context_overflow, partial} =
        ReqLLM.ContextOverflow.classify(
          %{status: 400, response_body: Map.put(detail, "usageMetadata", report)},
          :google
        )

      partial.usage
    end

    counts = %{
      "promptTokenCount" => 11,
      "candidatesTokenCount" => 7,
      "thoughtsTokenCount" => 3,
      "cachedContentTokenCount" => 4,
      "totalTokenCount" => 21
    }

    report = classify.(counts)

    assert %{input_tokens: 11, output_tokens: 10, reasoning_tokens: 3, cache_read_tokens: 4} ==
             Usage.available_measurements(report)

    sparse = classify.(Map.take(counts, ["candidatesTokenCount", "totalTokenCount"]))
    assert sparse.output_tokens == 7 and sparse.input_tokens == nil
    assert sparse.accounting["availability"]["output"] == "partial"
    assert Usage.available_measurements(sparse) == %{}

    start_supervised!(
      {ExAgent.RateLimiter,
       name: __MODULE__,
       clock: fn -> 0 end,
       limits: %{"fixture" => [tpm: 1000, default_output_tokens: 1]}}
    )

    assert {:error, %{partial: %{request_count: 1}}} =
             ExAgent.run(agent([{:error, sparse}], rate_limiter: __MODULE__), "now")

    deadline = System.monotonic_time(:millisecond) + 1000

    assert {:error, {:rate_limited, "fixture", 60_000}} =
             ExAgent.RateLimiter.reserve(__MODULE__, {"fixture", "script"}, 980, 0, deadline)

    assert {:ok, permit} =
             ExAgent.RateLimiter.reserve(__MODULE__, {"fixture", "script"}, 979, 0, deadline)

    ExAgent.RateLimiter.finish(permit, :unused)
  end

  test "nested fallback routes usage-only rejections and accounts every leaf once" do
    primary = agent([{:error, %Usage{input_tokens: 17, output_tokens: nil}}], []).model
    next = agent([{:error, %Usage{input_tokens: 4, output_tokens: 0}}], []).model
    backup = agent([answer()], []).model
    group = fn models -> Fallback.new(models: models, retry_statuses: [400], max_retries: 0) end

    for stream <- [false, true] do
      model = group.([group.([primary, next]), backup])

      assert {:ok, %{output: "done", request_count: 1, usage: usage, usage_status: :partial}} =
               ExAgent.run(ExAgent.new(model: model), "go", stream_text: stream)

      assert {usage.input_tokens, usage.output_tokens} == {26, 2}
      assert usage.accounting["availability"]["input"] == "available"
      assert usage.accounting["availability"]["output"] == "partial"
    end
  end

  test "a refused backup keeps the preceding leaf's bill" do
    start_supervised!({ExAgent.RateLimiter, name: __MODULE__, limits: %{"test" => [tpm: 1]}})
    primary = agent([{:error, %Usage{input_tokens: 17, output_tokens: nil}}], []).model

    group =
      Fallback.new(
        models: [primary, %ExAgent.Models.Test{label: "backup"}],
        max_retries: 0,
        retry_statuses: [400]
      )

    for stream <- [false, true] do
      assert {:error, %{reason: {:rate_limited, "test", :infinity}, partial: partial}} =
               ExAgent.run(ExAgent.new(model: group, rate_limiter: __MODULE__), "go",
                 stream_text: stream
               )

      assert partial.request_count == 1
      assert {partial.usage.input_tokens, partial.usage.output_tokens} == {17, nil}
    end
  end

  test "a steered run clears a subsequent tool result while preserving its signed prefix" do
    owner = self()
    handle_opts = [on_steering: fn h -> send(owner, {:handle, h}) end]

    read =
      Tool.new(
        name: "read",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ -> String.duplicate("data ", 500) end
      )

    call = fn id ->
      %Response{
        parts: [%Part.ToolCall{tool_name: "read", tool_call_id: id, args: %{}}],
        finish_reason: :tool_calls
      }
    end

    first = fn _ ->
      send(owner, {:first, self()})

      receive do
        :release ->
          response = call.("a")

          %{
            response
            | parts: [%Part.Thinking{content: "reason", signature: "signature"} | response.parts]
          }
      end
    end

    agent =
      agent([first, call.("b"), {:error, nil}, answer()],
        tools: [read],
        context_overflow: policy()
      )

    run = Task.async(fn -> ExAgent.run(agent, "go", handle_opts) end)
    assert_receive {:handle, handle}, 5000
    assert_receive {:first, pid}, 5000
    correction = Task.async(fn -> ExAgent.Steering.correct(handle, "narrow the search") end)
    await_correction(handle.pid, System.monotonic_time(:millisecond) + 5000)
    send(pid, :release)
    assert {:ok, %{step: 2}} = Task.await(correction)
    assert {:ok, %{request_count: 4, output: "done"}} = Task.await(run)
    assert_receive {:sent, 3, retry}

    assert for(%Part.User{content: text} <- Message.parts(retry), do: text) == [
             "go",
             "narrow the search"
           ]

    assert for(%Part.ToolReturn{content: text} <- Message.parts(retry), do: text) ==
             [String.duplicate("data ", 500), "[Earlier tool result cleared]"]
  end

  defp await_correction(pid, deadline) do
    if :sys.get_state(pid).pending == [] do
      assert System.monotonic_time(:millisecond) < deadline
      Process.sleep(1)
      await_correction(pid, deadline)
    end
  end

  for stream <- [false, true] do
    @tag stream: stream
    test "the retry in stream=#{stream} preserves history, effects and partial accounting", %{
      stream: stream
    } do
      owner = self()
      payload = String.duplicate("original", 256)

      tool =
        Tool.new(
          name: "write",
          parameters_json_schema: %{"type" => "object"},
          call: fn _, _ ->
            send(owner, :wrote)
            payload
          end
        )

      call = %Response{
        parts: [%Part.ToolCall{tool_call_id: "w", tool_name: "write", args: %{}}],
        finish_reason: :tool_calls,
        usage: %Usage{input_tokens: 1, output_tokens: 1}
      }

      report = %Usage{input_tokens: 17, output_tokens: nil}

      guard =
        Guardrail.output("output", fn "done" ->
          send(owner, :checked)
          :ok
        end)

      agent =
        agent([call, {:error, report}, answer()],
          tools: [tool],
          capabilities: [guard],
          context_overflow: policy()
        )

      ref =
        :telemetry_test.attach_event_handlers(self(), [
          [:exagent, :compaction, :stop],
          [:exagent, :model, :request, :start]
        ])

      assert {:ok, result} = ExAgent.run(agent, "write", stream_text: stream)
      assert result.request_count == 3 and result.run_step == 2
      assert result.usage.input_tokens == 23 and result.usage.output_tokens == 3
      assert result.usage_status == :partial
      assert_receive {:sent, 1, original}
      assert_receive {:sent, 2, retry}
      assert Enum.any?(Message.parts(original), &match?(%Part.ToolReturn{content: ^payload}, &1))

      assert Enum.any?(
               Message.parts(result.messages),
               &match?(%Part.ToolReturn{content: ^payload}, &1)
             )

      assert Enum.any?(
               Message.parts(retry),
               &match?(%Part.ToolReturn{content: "[Earlier tool result cleared]"}, &1)
             )

      assert_receive :wrote
      refute_received :wrote
      assert_receive :checked

      assert_receive {[:exagent, :compaction, :stop], ^ref, %{estimated_tokens_saved: n},
                      %{reason: :context_overflow, status: :compacted}}
                     when n > 0

      ids =
        for _ <- 1..3 do
          assert_receive {[:exagent, :model, :request, :start], ^ref, _, %{model_request_id: id}}
          id
        end

      assert length(Enum.uniq(ids)) == 3
    end
  end

  test "a second rejection ends the run with one recovery event" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:exagent, :compaction, :stop]])
    agent = agent([{:error, nil}, {:error, nil}], context_overflow: summary())
    events = Enum.to_list(ExAgent.run_stream(agent, "now", message_history: history()))

    assert [
             {:context_compacted,
              %{step: 1, estimated_tokens_saved: n, reason: :context_overflow}}
           ] =
             Enum.filter(events, &match?({:context_compacted, _}, &1))

    assert n > 0
    assert_receive {[:exagent, :compaction, :stop], ^ref, _, _}
    refute_received {[:exagent, :compaction, :stop], ^ref, _, _}

    assert {:error,
            %{
              reason: {:model_request_failed, %RequestError{reason: :context_overflow}},
              partial: %{request_count: 2}
            }} = List.last(events)
  end

  test "Summary pins the actual active prompt and final-step reminder on retry" do
    agent =
      agent([{:error, nil}, answer()],
        context_overflow: summary(),
        max_steps: 1,
        on_max_steps: :final
      )

    assert {:ok, %{output: "done"}} =
             ExAgent.run(agent, "actual question", message_history: history())

    assert_receive {:sent, 0, original}
    assert_receive {:sent, 1, retry}
    assert Enum.take(retry, -2) == Enum.take(original, -2)
    assert [%{parts: [%Part.User{content: "actual question"}]}, _notice] = Enum.take(retry, -2)
  end

  test "TPM settles a complete rejection report and estimates the smaller retry" do
    long = history()
    estimated = Compaction.estimate_tokens(long)

    start_supervised!(
      {ExAgent.RateLimiter,
       name: __MODULE__,
       limits: %{"fixture" => [tpm: estimated + 24, default_output_tokens: 8, concurrency: 1]}}
    )

    # Full initial reservation plus another full reservation cannot fit. Even
    # after settling the rejection, retrying at the original size cannot fit.
    report = %Usage{input_tokens: 160, output_tokens: 0}

    agent =
      agent([{:error, report}, answer()], context_overflow: summary(), rate_limiter: __MODULE__)

    assert {:ok,
            %{
              usage_status: :complete,
              usage: %{input_tokens: 165, output_tokens: 2},
              request_count: 2
            }} =
             ExAgent.run(agent, "now",
               message_history: long,
               deadline: System.monotonic_time(:millisecond) + 4000
             )
  end

  test "committed text, thinking and tool argument previews prevent recovery" do
    for event <- [
          {:text_delta, "first"},
          {:thinking_delta, "thought"},
          {:tool_call_delta, %{index: 0, name: "write", fragment: "{"}}
        ] do
      agent = agent([{:emit, event}], context_overflow: summary())

      events =
        Enum.to_list(
          ExAgent.run_stream(agent, "now", message_history: history(), tool_call_deltas: true)
        )

      type = elem(event, 0)
      assert [{^type, _}] = Enum.filter(events, &(elem(&1, 0) == type))
      refute Enum.any?(events, &match?({:context_compacted, _}, &1))

      assert {:error,
              %{
                reason: {:model_request_failed, %RequestError{reason: :context_overflow}},
                partial: %{request_count: 1, pending_response: pending}
              }} = List.last(events)

      assert pending.usage.input_tokens == 3
      if type == :text_delta, do: assert([%Part.Text{content: "first"}] = pending.parts)

      if type == :thinking_delta,
        do: assert(Enum.any?(pending.parts, &match?(%Part.Thinking{content: "thought"}, &1)))
    end
  end

  test "unshrinkable prompts keep the rejection; a limit can refuse a second admission" do
    assert_raise ArgumentError, fn -> agent([], context_overflow: true) end
    assert_raise ArgumentError, fn -> agent([], context_overflow: {Compaction.Summary, []}) end

    assert {:error,
            %{
              reason: {:model_request_failed, %RequestError{reason: :context_overflow}},
              partial: %{request_count: 1}
            }} =
             ExAgent.run(agent([{:error, nil}], context_overflow: summary()), "only prompt")

    opts = [context_overflow: summary(), usage_limits: %ExAgent.UsageLimits{request_limit: 1}]

    assert {:error,
            %{reason: {:usage_limit_exceeded, :request_limit, 1}, partial: %{request_count: 1}}} =
             ExAgent.run(agent([{:error, nil}], opts), "now", message_history: history())
  end

  test "retry needs a fresh rate permit and honors fallback routing first" do
    start_supervised!({ExAgent.RateLimiter, name: __MODULE__, limits: %{"fixture" => [rpm: 1]}})

    agent =
      agent([{:error, nil}, answer()], context_overflow: summary(), rate_limiter: __MODULE__)

    assert {:error, %{reason: {:rate_limited, "fixture", wait}, partial: %{request_count: 1}}} =
             ExAgent.run(agent, "now",
               message_history: history(),
               deadline: System.monotonic_time(:millisecond) + 4000
             )

    assert is_integer(wait)

    group =
      Fallback.new(
        models: [agent.model, %ExAgent.Models.Test{label: "backup"}],
        max_retries: 0,
        retry_statuses: [400]
      )

    assert {:ok, %{output: "backup", request_count: 1}} =
             ExAgent.run(%{agent | model: group, rate_limiter: nil}, "now",
               message_history: history()
             )
  end

  test "Frame3 rejects automatic overflow recovery before creating a model intent" do
    start_supervised!({ExAgent.Store.ETS, name: __MODULE__})
    store = ExAgent.Store.scoped({ExAgent.Store.ETS, __MODULE__}, "overflow")
    ref = %{"id" => "fixture", "version" => "1"}

    cfg = %{
      store: store,
      id: "root",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn model, _ -> {:ok, model} end}
    }

    assert {:error,
            %{reason: {:unsupported, :context_overflow_recovery}, partial: %{request_count: 0}}} =
             ExAgent.run(agent([answer()], context_overflow: policy()), "go", continuation: cfg)

    refute_received {:sent, _, _}
    assert {:error, :not_found} = ExAgent.Store.load_record(store, :agent, "root")
    child = agent([answer()], context_overflow: policy())

    delegate =
      ExAgent.Coordination.delegation_tool(child,
        continuation: Map.take(cfg, [:definition, :policy, :model_ref, :model_codec])
      )

    assert {:error, %{reason: {:unsupported, :context_overflow_recovery}}} =
             ExAgent.run(agent([answer()], tools: [delegate]), "go", continuation: cfg)

    refute_received {:sent, _, _}
    assert {:error, :not_found} = ExAgent.Store.load_record(store, :agent, "root")
  end
end
