defmodule ExAgent.ClassifierTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Classifier, Continuation, Eval, RateLimiter, Store, Tool, UsageLimits}
  alias ExAgent.Coordination.Flow
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test
  alias ExAgent.Test.MCPHTTPServer

  defmodule Adapter do
    @behaviour ExAgent.Classifier
    defstruct [:callback]

    @impl true
    def identity(_), do: {"test_classifier", "decision"}
    @impl true
    def classify(adapter, input, request), do: adapter.callback.(input, request)
  end

  @labels %{"allow" => "Suitable input", "block" => "Unsuitable input"}

  test "stock OpenAI Decisions makes one choice request and qualifies missing and explicit zero usage" do
    {server, url} = serve()
    classifier = stock(url)

    assert {:ok, %{label: "allow", confidence: 0.8, usage: usage}} =
             Classifier.classify(classifier, "review this")

    assert usage.input_tokens == 8
    assert usage.output_tokens == 0
    assert usage.accounting["quality"] == "normalized"

    assert [%{path: "/v1/decisions", json: request}] = MCPHTTPServer.journal(server)
    assert [%{"name" => "classification", "type" => "choice"}] = request["questions"]

    :ok = MCPHTTPServer.handler(server, fn _ -> decision(%{"input_tokens" => 3}) end)

    assert {:ok, %{usage: %{input_tokens: 3, output_tokens: nil}}} =
             Classifier.classify(classifier, %{"text" => "another example"})

    :ok = MCPHTTPServer.handler(server, fn _ -> decision(%{}) end)

    assert {:ok, %{usage: %{input_tokens: nil, output_tokens: nil} = usage}} =
             Classifier.classify(classifier, "missing counts")

    assert Usage.estimated_cost(usage) == nil
  end

  test "refusal is a failed classification with usage and no provider content" do
    {server, url} = serve()

    :ok =
      MCPHTTPServer.handler(server, fn _ ->
        json(%{
          model: "gpt-6-luna",
          answers: [%{name: "classification", type: "refusal", reason: "private detail"}],
          usage: %{input_tokens: 8, output_tokens: 0}
        })
      end)

    assert {:error, %{reason: :refused, usage: %{input_tokens: 8}} = error} =
             Classifier.classify(stock(url), "private input")

    refute inspect(error) =~ "private"
    assert length(MCPHTTPServer.journal(server)) == 1
  end

  test "stock Gemini Decisions uses JSON state and preserves its explicit output zero" do
    {server, url} = serve()

    :ok =
      MCPHTTPServer.handler(server, fn _ ->
        json(%{
          answers: %{
            classification: %{
              type: "choice",
              choice: "block",
              confidence: 0.9,
              probabilities: %{allow: 0.1, block: 0.9}
            }
          },
          usage: %{total_input_tokens: 9, total_output_tokens: 0, total_tokens: 9}
        })
      end)

    adapter =
      Classifier.ReqLLM.new("google:gemini-decision-1",
        api_key: "local-fixture",
        base_url: url <> "/v1beta"
      )

    classifier = Classifier.new(adapter: adapter, labels: @labels)

    assert {:ok, %{label: "block", confidence: 0.9, usage: usage}} =
             Classifier.classify(classifier, %{text: "example"})

    assert {usage.input_tokens, usage.output_tokens} == {9, 0}
    assert [%{path: "/v1beta/decisions", json: request}] = MCPHTTPServer.journal(server)
    assert Jason.decode!(request["input"]) == %{"text" => "example"}
  end

  test "configuration, input and TPM policy reject before dispatch" do
    {server, url} = serve()
    name = {:via, Registry, {ExAgent.Test.ReqTransport.Registry, make_ref()}}
    quota = start_supervised!({RateLimiter, name: name, limits: %{"openai" => [tpm: 8]}})

    assert_raise ArgumentError, ~r/:labels/, fn ->
      Classifier.new(
        adapter: Classifier.ReqLLM.new("openai:gpt-6-luna"),
        labels: %{"allow" => "a"}
      )
    end

    assert_raise ArgumentError, ~r/:max_retries/, fn ->
      Classifier.ReqLLM.new("openai:gpt-6-luna", max_retries: 2)
    end

    assert {:error, %{reason: :input_limit, usage: nil}} =
             Classifier.classify(stock(url, max_input_bytes: 3), "long")

    assert {:error, %{reason: :invalid_input, usage: nil}} =
             Classifier.classify(stock(url), %{data: self()})

    assert {:error, %{reason: :token_estimate_required, usage: nil}} =
             Classifier.classify(stock(url, rate_limiter: quota), "bounded")

    assert MCPHTTPServer.journal(server) == []
  end

  test "custom adapter results are validated without retaining arbitrary response data" do
    classifier =
      custom(fn _input, request ->
        assert request.labels == @labels
        assert request.timeout > 0
        {:ok, struct(Classifier.Result, label: "forged", usage: reported_usage())}
      end)

    assert {:error, %{reason: :invalid_response, usage: %{input_tokens: 7}}} =
             Classifier.classify(classifier, "check")
  end

  test "timeout retires the caller-owned classifier task and leaves usage unknown" do
    owner = self()

    classifier =
      custom(
        fn _, _ ->
          send(owner, {:classifier_worker, self()})
          Process.sleep(:infinity)
        end,
        timeout: 200
      )

    assert {:error, %{reason: :result_unconfirmed, usage: %{input_tokens: nil}}} =
             Classifier.classify(classifier, "check")

    assert_received {:classifier_worker, worker}
    refute Process.alive?(worker)
  end

  @tag :wall_clock
  test "a late classification cannot supply a decision even if the caller was descheduled" do
    owner = self()

    classifier =
      custom(
        fn _, request ->
          send(owner, {:classifying, self(), request.timeout})

          receive do
            :finish -> choice("allow")
          end
        end,
        timeout: 200
      )

    caller = Task.async(fn -> Classifier.classify(classifier, "check") end)
    assert_receive {:classifying, worker, remaining}, 1_000
    monitor = Process.monitor(worker)
    true = :erlang.suspend_process(caller.pid)

    try do
      Process.sleep(remaining + 10)
      send(worker, :finish)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 1_000
    after
      :erlang.resume_process(caller.pid)
    end

    assert {:error, %Classifier.Error{reason: :deadline_exceeded, usage: usage}} =
             Task.await(caller)

    assert %{input_tokens: 7, output_tokens: 0} = usage
  end

  test "only a complete classifier result with declared fields can supply a decision" do
    {:ok, result} = choice("allow")

    for malformed <- [
          Map.put(result, :raw, "private"),
          Map.delete(result, :confidence),
          Map.delete(result, :label)
        ] do
      classifier = custom(fn _, _ -> {:ok, malformed} end)

      assert {:error, %Classifier.Error{reason: :invalid_response, usage: usage} = error} =
               Classifier.classify(classifier, "check")

      assert %{input_tokens: 7, output_tokens: 0} = usage
      refute inspect(error) =~ "private"
    end
  end

  test "classifier guardrails share request accounting in run and stream" do
    classifier = custom(fn _, _ -> choice("allow") end)
    guard = Classifier.guardrail(classifier, :input, "entry", allow: ["allow"])
    agent = ExAgent.new(model: %Test{script: ["done"]}, capabilities: [guard])

    assert {:ok, result} = ExAgent.run(agent, "start")
    assert result.request_count == 2
    assert result.usage.input_tokens == 7
    assert result.usage_status == :partial

    assert {:result, streamed} =
             agent |> ExAgent.run_stream("start") |> Enum.to_list() |> List.last()

    assert streamed.request_count == 2
    assert streamed.usage == result.usage

    assert {:error, %{reason: {:usage_limit_exceeded, :requests, 1}, partial: partial}} =
             ExAgent.run(agent, "start", usage_limits: %UsageLimits{request_limit: 1})

    assert partial.request_count == 1
    assert partial.usage.input_tokens == 7
  end

  test "classifier tool calls use the same live request accounting as guards" do
    classifier =
      custom(fn
        "inspect", _ ->
          choice("allow")

        "refuse", _ ->
          {:error, struct(Classifier.Error, reason: :refused, usage: reported_usage())}
      end)

    script = [
      call("classify", %{"text" => "inspect"}),
      call("classify", %{"text" => "refuse"}),
      "done"
    ]

    model = %Test{script: script, usage: %Usage{input_tokens: 1, output_tokens: 1}}
    agent = ExAgent.new(model: model, tools: [Classifier.tool(classifier)])

    for runner <- [
          fn -> ExAgent.run(agent, "start") end,
          fn ->
            assert {:result, result} = Enum.at(ExAgent.run_stream(agent, "start"), -1)
            {:ok, result}
          end
        ] do
      assert {:ok,
              %{request_count: 5, usage_status: :complete, usage: %{input_tokens: 17}} = result} =
               runner.()

      assert [7, 7] == Enum.map(tool_returns(result), & &1.usage.input_tokens)
    end
  end

  test "a timed out live classifier tool leaves an unknown portion of usage" do
    owner = self()

    classifier =
      custom(
        fn _, _ ->
          send(owner, :classification_started)
          Process.sleep(:infinity)
        end,
        timeout: 200
      )

    model = %Test{
      script: [call("classify", %{"text" => "inspect"})],
      usage: %Usage{input_tokens: 1, output_tokens: 1}
    }

    agent = ExAgent.new(model: model, tools: [Classifier.tool(classifier)])

    assert {:error,
            %{
              reason: {:tool_execution_failed, "classify", :result_unconfirmed},
              partial: %{request_count: 2, usage_status: :partial, usage: %{input_tokens: 1}}
            }} = ExAgent.run(agent, "start")

    assert_received :classification_started
  end

  test "a live classifier tool cannot spend more than the shared request limit" do
    owner = self()

    classifier =
      custom(fn _, _ ->
        send(owner, :classifier_dispatched)
        choice("allow")
      end)

    model = %Test{script: [call("classify", %{"text" => "inspect"}), "done"]}
    agent = ExAgent.new(model: model, tools: [Classifier.tool(classifier)])

    assert {:error,
            %{reason: {:usage_limit_exceeded, :requests, 1}, partial: %{request_count: 1}}} =
             ExAgent.run(agent, "start", usage_limits: %UsageLimits{request_limit: 1})

    refute_received :classifier_dispatched
  end

  test "a strict input budget rejects a normalized provider guard before IO" do
    {server, url} = serve()
    guard = Classifier.guardrail(stock(url), :input, "entry", allow: ["allow"])
    agent = ExAgent.new(model: %Test{script: ["done"]}, capabilities: [guard])
    limits = %UsageLimits{input_tokens_limit: 10}

    assert {:error,
            %{
              reason: {:capability_failed, ExAgent.Guardrail, :input, reason},
              partial: %{request_count: 0}
            }} =
             ExAgent.run(agent, "start", usage_limits: limits)

    assert reason == {:accounting_unavailable, "input", :normalized_only}
    assert MCPHTTPServer.journal(server) == []
  end

  test "classifier stream windows block provisional channels and share request accounting" do
    owner = self()

    classifier =
      custom(fn input, _ ->
        send(owner, {:window, input})
        choice(if input =~ "deny", do: "block", else: "allow")
      end)

    guard =
      Classifier.guardrail(classifier, :stream, "window",
        input: fn %{text: text, commentary: commentary} -> text <> commentary end,
        allow: ["allow"],
        max_bytes: 64,
        max_ms: 1_000
      )

    response =
      ExAgent.Message.new_response([%ExAgent.Message.Part.Text{content: "deny"}],
        finish_reason: :stop
      )

    model = %Test{script: [Test.stream([text_delta: "deny"], {:finish, response})]}
    agent = ExAgent.new(model: model, capabilities: [guard])

    assert {:error, %{reason: {:guardrail_tripped, "window", :stream, nil}}} =
             ExAgent.run(agent, "start")

    assert_received {:window, "deny"}

    events = ExAgent.run_stream(agent, "start", stream_text: true) |> Enum.to_list()

    assert {:error, %{partial: %{request_count: 2, usage: %{input_tokens: 7}}}} =
             List.last(events)

    assert_received {:window, "deny"}
    refute Enum.any?(events, &match?({:text_delta, _}, &1))

    config = continuation()

    assert {:error, {:unsupported, {:guardrail, :stream, :classifier_continuation}}} =
             ExAgent.Server.start_link(
               agent: agent,
               store: config.store,
               namespace: config.store.namespace,
               agent_id: config.id,
               continuation: Map.drop(config, [:id, :store])
             )

    assert {:error, :not_found} = Continuation.get(config.store, config.id)
  end

  test "invalid classifier guard stages list the accepted stages" do
    classifier = custom(fn _, _ -> choice("allow") end)

    assert_raise ArgumentError, ~r/:input, :stream, :output, :tool_input or :tool_output/, fn ->
      Classifier.guardrail(classifier, :unknown, "check", allow: ["allow"])
    end
  end

  test "tool classifier guards require a projector before they can dispatch a tool" do
    owner = self()

    classifier =
      custom(fn value, _ ->
        send(owner, {:classified, value})
        choice("block")
      end)

    write =
      Tool.new(
        name: "write",
        call: fn _, _ ->
          send(owner, :wrote)
          "private"
        end
      )

    for {stage, projector, projected} <- [
          {:tool_input, & &1.args, %{}},
          {:tool_output, & &1.content, "private"}
        ] do
      assert_raise ArgumentError, ~r/:input/, fn ->
        Classifier.guardrail(classifier, stage, "review", allow: ["allow"])
      end

      guard =
        Classifier.guardrail(classifier, stage, "review", allow: ["allow"], input: projector)

      agent =
        ExAgent.new(
          model: %Test{script: [call("write", %{})]},
          tools: [write],
          capabilities: [guard]
        )

      assert {:error, %{reason: {:guardrail_tripped, "review", ^stage, nil}, partial: partial}} =
               ExAgent.run(agent, "go")

      assert_received {:classified, ^projected}

      if stage == :tool_output do
        assert_received :wrote
        assert [%ToolReturn{status: :succeeded, content_withheld: true}] = tool_returns(partial)
      else
        refute_received :wrote
      end
    end
  end

  test "a final output guard fails closed on classification failure and retains known usage" do
    classifier =
      custom(fn "candidate", _ ->
        {:error, struct(Classifier.Error, reason: :refused, usage: reported_usage())}
      end)

    guard = Classifier.guardrail(classifier, :output, "delivery", allow: ["allow"])
    agent = ExAgent.new(model: %Test{script: ["candidate"]}, capabilities: [guard])

    assert {:error,
            %{
              reason: {:capability_failed, ExAgent.Guardrail, :output, :refused},
              partial: %{request_count: 2, usage: %{input_tokens: 7}}
            }} =
             ExAgent.run(agent, "start")
  end

  test "a blocking classifier never dispatches the main model or leaks its label into the tripwire" do
    guard =
      Classifier.guardrail(custom(fn _, _ -> choice("block") end), :input, "entry",
        allow: ["allow"]
      )

    agent = ExAgent.new(model: %Test{script: ["done"]}, capabilities: [guard])

    assert {:error, %{reason: {:guardrail_tripped, "entry", :input, nil}, partial: partial}} =
             ExAgent.run(agent, "start")

    assert partial.request_count == 1
    assert partial.usage.input_tokens == 7

    config = continuation()

    assert {:error, %{reason: {:unsupported, {:guardrail, :input, :classifier_continuation}}}} =
             ExAgent.run(agent, "start", continuation: config)

    assert {:error, :not_found} = Store.load_record(config.store, :agent, config.id)
  end

  test "Eval classifiers carry grading usage and fail a refusal even at a zero threshold" do
    classifier =
      custom(fn
        "target output", _ ->
          choice("allow")

        "refuse", _ ->
          {:error, struct(Classifier.Error, reason: :refused, usage: reported_usage())}
      end)

    evaluator =
      Classifier.evaluator(classifier, "acceptance",
        input: & &1.output,
        pass: ["allow"],
        version: "1"
      )

    assert {:error, {:model_request_failed, %ExAgent.RequestError{provider: :fixture}}} =
             evaluator.fun.(%{fixture: :attached})

    agent = ExAgent.new(model: %Test{script: ["target output"]})
    report = Eval.run(agent, [Eval.Case.new("case", "start")], evaluators: [evaluator])
    assert [%{scores: [%{passed: true}], grading: %{input_tokens: 7}}] = report.results

    refusing = %{agent | model: %Test{script: ["refuse"]}}

    report =
      Eval.run(refusing, [Eval.Case.new("case", "start")],
        evaluators: [%{evaluator | threshold: 0.0}]
      )

    assert [
             %{
               scores: [%{passed: false, error: true, reason: reason}],
               grading: %{input_tokens: 7}
             }
           ] =
             report.results

    assert reason =~ "refused"
  end

  test "a Flow routes on a confirmed host label and certifies the chosen branch's classifier tool" do
    classifier = custom(fn _, _ -> choice("block") end)
    assert {:ok, decision} = Classifier.classify(classifier, "start")
    config = continuation()
    {server, url} = serve()

    reviewer =
      ExAgent.new(
        model: %Test{script: [call("classify", %{"text" => "inspect"}), "review"]},
        tools: [Classifier.tool(stock(url))]
      )

    flow =
      Flow.new(
        id: "classifier_route",
        version: "1",
        kind: :router,
        select: Classifier.selector(%{"allow" => "main", "block" => "review"}),
        select_version: "1",
        steps: [
          step("main", config, ExAgent.new(model: %Test{script: ["main"]})),
          step("review", config, reviewer)
        ]
      )

    opts = [
      continuation: Map.take(config, [:store, :id, :durability, :expires_at, :lease_ms, :policy])
    ]

    assert {:ok, routed} = Flow.run(flow, %{"label" => decision.label}, opts)
    assert [%{id: "main", status: :not_started}, %{id: "review", output: "review"}] = routed.steps
    assert routed.usage.input_tokens == 8
    assert {:ok, restored} = Flow.resume(flow, routed.continuation, opts)
    assert restored.steps == routed.steps
    assert restored.usage == routed.usage
    assert length(MCPHTTPServer.journal(server)) == 1

    selector = Classifier.selector(%{"allow" => "main"})
    assert {:error, :no_classifier_route} = selector.(%{"label" => "unknown"})
  end

  for backend <- [:ets, :postgres, :segments] do
    @backend backend
    if backend != :ets, do: @tag(:postgres)

    test "C7 #{@backend}: classifier tool preserves usage through an approval without replay" do
      {server, url} = serve()
      config = continuation(@backend)
      review = Tool.new(name: "review", requires_approval: true, call: fn _, _ -> "reviewed" end)
      script = [call("classify", %{"text" => "inspect"}), call("review", %{}), "done"]

      agent =
        ExAgent.new(model: %Test{script: script}, tools: [Classifier.tool(stock(url)), review])

      opts = [continuation: config]

      assert {:ok, %{status: :paused} = paused} = ExAgent.run(agent, "start", opts)
      assert paused.usage.input_tokens == 8
      assert [%ToolReturn{content: %{"label" => "allow"}}] = tool_returns(paused)

      assert {:ok, [pending]} = Continuation.pending(config.store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(config.store, pending, :approve,
                 actor: :host,
                 authorize: fn :host, :approve, _ -> {:ok, "human"} end
               )

      assert {:ok, %{output: "done"} = result} = ExAgent.resume(agent, ready, opts)
      assert result.usage.input_tokens == 8
      assert length(MCPHTTPServer.journal(server)) == 1
    end
  end

  test "C7 keeps an unreported classifier charge unknown after label reconciliation" do
    {server, url} = serve()
    :ok = MCPHTTPServer.handler(server, fn _ -> :disconnect end)
    config = continuation()
    script = [call("classify", %{"text" => "inspect"}), "done"]
    model = %Test{script: script, usage: %Usage{input_tokens: 1, output_tokens: 1}}
    agent = ExAgent.new(model: model, tools: [Classifier.tool(stock(url))])

    assert {:error,
            %{
              reason: {:tool_execution_failed, "classify", :result_unconfirmed},
              partial: %{usage_status: :partial, usage: %{input_tokens: 1}}
            }} = ExAgent.run(agent, "start", continuation: config)

    assert {:ok, %{status: :uncertain, effects: effects, record_id: id, revision: revision}} =
             Continuation.get(config.store, config.id)

    assert [%{kind: :tool, status: :unknown, effect_id: effect}] =
             Enum.filter(effects, &(&1.kind == :tool))

    evidence = %{"status" => "succeeded", "data" => %{"label" => "allow", "confidence" => nil}}

    assert {:ok, %{status: :ready, continuation: ready}} =
             Continuation.reconcile(config.store, config.id, effect, evidence,
               record_id: id,
               revision: revision,
               operation_id: "confirmed-label",
               actor: :host,
               authorize: fn :host, :reconcile, _ -> {:ok, "human"} end
             )

    assert {:ok, %{output: "done", usage_status: :partial, usage: %{input_tokens: 2}}} =
             ExAgent.resume(agent, ready, continuation: config)

    assert length(MCPHTTPServer.journal(server)) == 1
  end

  defp custom(callback, opts \\ []) do
    Classifier.new(
      [adapter: %Adapter{callback: callback}, labels: @labels, instructions: "Check suitability"] ++
        opts
    )
  end

  defp stock(url, opts \\ []) do
    adapter =
      Classifier.ReqLLM.new("openai:gpt-6-luna",
        api_key: "local-fixture",
        base_url: url <> "/v1"
      )

    Classifier.new([adapter: adapter, labels: @labels, instructions: "Check suitability"] ++ opts)
  end

  defp choice(label), do: {:ok, struct(Classifier.Result, label: label, usage: reported_usage())}
  defp reported_usage, do: %Usage{input_tokens: 7, output_tokens: 0}

  defp call(name, args),
    do: {:tool_calls, [%ToolCall{tool_name: name, tool_call_id: name, args: args}]}

  defp tool_returns(result) do
    for message <- result.new_messages, %ToolReturn{} = part <- message.parts, do: part
  end

  defp serve do
    pid = start_supervised!({MCPHTTPServer, owner: self(), handler: fn _ -> decision() end})
    {pid, String.replace_suffix(MCPHTTPServer.url(pid), "/mcp", "")}
  end

  defp decision(usage \\ %{"input_tokens" => 8, "output_tokens" => 0}) do
    json(%{
      model: "gpt-6-luna",
      answers: [
        %{
          name: "classification",
          type: "choice",
          choice: "allow",
          confidence: 0.8,
          probabilities: [
            %{value: "allow", probability: 0.8},
            %{value: "block", probability: 0.2}
          ]
        }
      ],
      usage: usage
    })
  end

  defp json(value), do: {200, [{"content-type", "application/json"}], Jason.encode!(value)}

  defp continuation(backend \\ :ets) do
    {store, durability} = store(backend)

    %{
      store: store,
      durability: durability,
      id: "classifier",
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "classifier", "version" => "1"},
      policy: %{"id" => "review", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp store(:ets) do
    name = __MODULE__.Snapshots
    start_supervised!({Store.ETS, name: name})
    {Store.scoped({Store.ETS, name}, "classifier"), :ephemeral}
  end

  defp store(:postgres),
    do:
      {Store.scoped({Store.Postgres, ExAgent.TestRepo}, ExAgent.Run.new_id("classifier")),
       :durable}

  defp store(:segments) do
    repo = ExAgent.TestRepo
    table = ExAgent.Run.new_id("classifier") |> String.replace("-", "_")
    :ok = Store.Postgres.migrate(repo, table)

    for stmt <- Store.Postgres.migration_sql(:up, version: 3, table: table),
        do: repo.query!(stmt, [], log: false)

    on_exit(fn ->
      for version <- [4, 2, 1],
          stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: repo.query!(stmt, [], log: false)
    end)

    {Store.scoped({Store.Postgres, {repo, table: table, segments: true}}, "classifier"), :durable}
  end

  defp step(id, config, agent) do
    config
    |> Map.take([:definition, :policy, :model_ref, :model_codec])
    |> Map.merge(%{
      id: id,
      agent: agent,
      output_ref: %{"id" => "text", "version" => "1"}
    })
  end
end
