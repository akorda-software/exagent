defmodule ExAgent.EvalCaptureTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias ExAgent.{
    Continuation,
    Eval,
    Fixture,
    Guardrail,
    Message,
    Retention,
    RunError,
    Server,
    Store,
    Tool
  }

  alias ExAgent.Eval.{Capture, Case}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Test.DocumentationSnippet
  alias Mix.Tasks.Exagent.Eval, as: EvalTask
  alias Mix.Tasks.Exagent.Eval.Capture, as: CaptureTask

  @input "private customer prompt"
  @argument "private order identifier"
  @edited "private reviewed identifier"
  @receipt "private tool receipt"
  @draft "private model answer"
  @answer "private incorrect application output"
  @actor "private review actor"
  @call "private provider call ID"
  @prior "private previous turn"
  @instruction "private system instruction"
  @usage "private usage label"
  @denial "private reviewer message"
  @ledger_error :private_ledger_unavailable
  @provider_reply "resp_private_draft"

  for {backend, durability, tag} <- [{:ets, :ephemeral, :ets}, {:postgres, :durable, :postgres}],
      failure <- [:output_guardrail, :tool_failure] do
    @tag tag
    @tag :tmp_dir
    test "captures a failed #{backend} run after #{failure}", %{tmp_dir: dir} do
      store =
        case unquote(backend) do
          :ets -> :ets
          :postgres -> {Store.Postgres, ExAgent.TestRepo}
        end

      scope = Store.scoped(store, ExAgent.Run.new_id("capture-source"))
      capture_failed(dir, scope, unquote(durability), unquote(failure))
    end
  end

  for {backend, durability} <- [{:ets, :ephemeral}, {:postgres, :durable}] do
    @tag backend
    test "retained failure evidence follows the documented lifecycle on #{backend}" do
      namespace = ExAgent.Run.new_id("capture-lifecycle")
      backend = if unquote(backend) == :ets, do: :ets, else: {Store.Postgres, ExAgent.TestRepo}
      scope = Store.scoped(backend, namespace)
      config = continuation(scope, unquote(durability))
      lookup = %{tool(fn _ -> @receipt end) | requires_approval: false}

      call = %Part.ToolCall{
        tool_name: lookup.name,
        tool_call_id: @call,
        args: %{"id" => @argument}
      }

      failed = [{:tool_calls, [call]}, @draft]

      agent =
        ExAgent.new(
          model: %Test{script: failed ++ ["accepted"] ++ failed ++ failed},
          tools: [lookup],
          capabilities: [refund_guard(@draft)]
        )

      settings = Map.drop(config, [:store, :id])
      opts = [agent: agent, namespace: namespace, store: scope, agent_id: config.id]
      enabled = Keyword.put(opts, :continuation, Map.put(settings, :retain_failed_turn, true))
      server = start_supervised!({Server, enabled})
      fields = ["execution", "progress", "failure_evidence"]

      assert {:error, %RunError{}} = Server.chat(server, @input)
      assert {:ok, %{record: before}} = Continuation.get(scope, config.id, diagnostics: true)
      evidence = get_in(before, fields)
      assert Enum.all?([@input, @receipt, @argument, @draft], &(Jason.encode!(evidence) =~ &1))
      assert {:ok, []} = Server.history(server)
      assert {:ok, plain} = Continuation.get(scope, config.id, timeline: true)
      refute Map.has_key?(plain, :record)

      stop_supervised!({:exagent_server, config.id})
      server = start_supervised!({Server, Keyword.put(opts, :continuation, settings)})
      assert {:ok, %{record: ^before}} = Continuation.get(scope, config.id, diagnostics: true)
      assert {:ok, []} = Server.history(server)
      assert {:ok, %{output: "accepted"}} = Server.chat(server, "Next")
      assert {:ok, after_next} = Store.load_record(scope, :agent, config.id)
      refute Enum.any?([@input, @receipt, @argument, @draft], &(Jason.encode!(after_next) =~ &1))

      stop_supervised!({:exagent_server, config.id})
      server = start_supervised!({Server, enabled})
      assert {:error, %RunError{}} = Server.chat(server, @input)

      assert {:ok, %{record: failed_again}} =
               Continuation.get(scope, config.id, diagnostics: true)

      assert is_map(get_in(failed_again, fields))

      snippet =
        DocumentationSnippet.block(
          "docs/guides/durability-and-approvals.md",
          "### Reset history after a failed turn"
        )

      assert {false, bindings} = DocumentationSnippet.eval(snippet, server: server)
      after_reset = Keyword.fetch!(bindings, :record)
      journal = Jason.encode!(after_reset["execution"]["effects"])
      assert Enum.all?([@input, @receipt, @argument], &(journal =~ &1))
      refute Jason.encode!(after_reset) =~ @draft
      assert {:ok, []} = Server.history(server)

      assert {:error, %RunError{}} = Server.chat(server, @input)
      assert {:ok, %{record: to_erase}} = Continuation.get(scope, config.id, diagnostics: true)
      assert is_map(get_in(to_erase, fields))
      stop_supervised!({:exagent_server, config.id})
      assert {:ok, receipt} = Retention.erase(scope, config.id, [])
      assert receipt[:journal] == :deleted
      assert {:error, :not_found} = Store.load_record(scope, :agent, config.id)
    end
  end

  @tag :tmp_dir
  test "captures and replays an ETS run with an edited approval", %{tmp_dir: dir} do
    scope = Store.scoped(:ets, ExAgent.Run.new_id("capture-source"))
    capture_and_replay(dir, scope, :ephemeral, :edit)
  end

  @tag :postgres
  @tag :tmp_dir
  test "captures and replays a PostgreSQL run with an approval", %{tmp_dir: dir} do
    scope = Store.scoped({Store.Postgres, ExAgent.TestRepo}, ExAgent.Run.new_id("capture-source"))
    capture_and_replay(dir, scope, :durable, :approve)
  end

  @tag :tmp_dir
  test "replays a redacted custom denial without a tool callback", %{tmp_dir: dir} do
    scope = Store.scoped(:ets, ExAgent.Run.new_id("capture-source"))
    config = continuation(scope, :ephemeral)
    owner = self()
    tool = tool(fn _ -> send(owner, :live_test_tool) end)
    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: @call, args: %{"id" => @argument}}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, @draft]}, tools: [tool])

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, @input, continuation: config)
    assert {:ok, [approval]} = Continuation.pending(scope, config.id)

    assert {:ok, %{continuation: ref}} =
             Continuation.decide(scope, approval, {:deny, message: @denial},
               actor: @actor,
               authorize: fn actor, :deny, _ -> {:ok, actor} end
             )

    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, ref, continuation: config)
    assert {:ok, source} = Continuation.get(scope, config.id, diagnostics: true)

    assert {:ok, paths} =
             Capture.from_run(source, agent,
               dir: dir,
               suite: "denial",
               name: "denial",
               redact: &redact/2
             )

    refute File.read!(paths.case) =~ @denial
    refute File.read!(paths.fixture) =~ @denial
    assert File.read!(paths.case) =~ "safe denial"

    assert {:ok, entry} = paths.case |> File.read!() |> Jason.decode!() |> Case.from_map()

    report =
      ExAgent.Eval.run(agent, [entry],
        fixtures: [dir: dir],
        evaluators: [ExAgent.Eval.tool_called(tool.name, times: 1, status: :denied)]
      )

    assert %{passed: 1, errors: 0} = report.summary
    refute_received :live_test_tool
  end

  @tag :tmp_dir
  test "rejects a settled run whose tool paused for an externally supplied result", %{
    tmp_dir: dir
  } do
    store = Store.scoped(:ets, ExAgent.Run.new_id("capture-source"))
    config = continuation(store, :ephemeral)
    tool = %{tool(fn _ -> {:defer, %{}} end) | requires_approval: false, requires_deferral: true}
    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: @call, args: %{"id" => @argument}}
    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, @draft]}, tools: [tool])

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, @input, continuation: config)

    assert {:ok, [%Continuation.DeferredCall{} = pending]} =
             Continuation.pending(store, config.id)

    assert {:ok, %{continuation: ref}} =
             Continuation.supply_result(store, pending, {:succeeded, @receipt},
               actor: @actor,
               tool: tool,
               authorize: fn actor, :supply_result, _ -> {:ok, actor} end
             )

    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, ref, continuation: config)

    assert {:ok, %{status: :completed} = source} =
             Continuation.get(store, config.id, diagnostics: true)

    assert {:error, {:unsupported, :deferred_tool}} =
             Capture.from_run(source, agent,
               name: "deferred",
               suite: "incident",
               dir: dir,
               redact: &redact/2
             )

    assert File.ls!(dir) == []
  end

  @tag :tmp_dir
  test "a redactor failure and an incomplete recording publish no bundle", %{tmp_dir: dir} do
    scope = Store.scoped(:ets, ExAgent.Run.new_id("capture-source"))
    config = continuation(scope, :ephemeral)
    original = ExAgent.new(model: %Test{label: @draft})
    assert {:ok, _} = ExAgent.run(original, @input, continuation: config)
    assert {:ok, source} = Continuation.get(scope, config.id, diagnostics: true)

    assert_raise ArgumentError, ~r/missing required.*:redact/, fn ->
      Capture.from_run(source, original, name: "requires-redactor", suite: "incident", dir: dir)
    end

    assert {:error, {:unsupported, :continuation_workflow}} =
             Capture.from_run(%{source | kind: :flow}, original,
               name: "workflow",
               suite: "incident",
               dir: dir,
               redact: &redact/2
             )

    assert {:error, {:redaction_failed, :model_text}} =
             Capture.from_run(source, original,
               name: "redactor-error",
               suite: "incident",
               dir: dir,
               redact: fn
                 :model_text, text -> raise text
                 field, value -> redact(field, value)
               end
             )

    changed = %{original | output_validators: [fn _, _ -> {:retry, "one more model request"} end]}

    assert {:error, :capture_harness_mismatch} =
             Capture.from_run(source, changed,
               name: "incomplete",
               suite: "incident",
               dir: dir,
               redact: &redact/2
             )

    guarded = %{
      original
      | capabilities: [ExAgent.Guardrail.output("veto", fn _ -> {:tripwire, "test"} end)]
    }

    config = %{config | id: "purged"}
    assert {:error, %ExAgent.RunError{}} = ExAgent.run(guarded, @input, continuation: config)

    assert {:ok, %{status: :failed} = purged} =
             Continuation.get(scope, config.id, diagnostics: true)

    refute Map.has_key?(purged.record["execution"]["progress"], "failure_evidence")
    refute Jason.encode!(purged.record) =~ @draft

    assert {:error, {:capture_body_unavailable, {:model_response, 1}, :purged}} =
             Capture.from_run(purged, original,
               name: "purged",
               suite: "incident",
               dir: dir,
               redact: &redact/2
             )

    assert {:error, {:capture_body_unavailable, {:model_response, 1}, :purged}} =
             Capture.from_run(purged, original,
               name: "purged",
               suite: "incident",
               dir: dir,
               input: @input,
               redact: &redact/2
             )

    assert Path.wildcard(Path.join(dir, "**/*.{json,tmp}")) == []
    assert Enum.all?(Path.wildcard(Path.join(dir, "captured/*")), &(File.ls!(&1) == []))
  end

  @tag :tmp_dir
  test "identifies a tool result withheld by its guardrail", %{tmp_dir: dir} do
    scope = Store.scoped(:ets, ExAgent.Run.new_id("capture-source"))
    config = Map.put(continuation(scope, :ephemeral), :retain_failed_turn, true)
    tool = %{tool(fn _ -> @receipt end) | requires_approval: false}
    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: @call, args: %{"id" => @argument}}

    guard = Guardrail.tool_output("receipt", fn _ -> {:tripwire, "private_return"} end)

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}]},
        tools: [tool],
        capabilities: [guard]
      )

    assert {:error, %RunError{reason: {:guardrail_tripped, "receipt", :tool_output, _}}} =
             ExAgent.run(agent, @input, continuation: config)

    assert {:ok, %{status: :failed} = source} =
             Continuation.get(scope, config.id, diagnostics: true)

    refute Jason.encode!(source.record) =~ @receipt

    assert {:error, {:capture_body_unavailable, {:tool_result, "call-1-1"}, :withheld}} =
             Capture.from_run(source, agent,
               name: "withheld",
               suite: "failure",
               dir: dir,
               redact: &redact/2
             )

    assert File.ls!(dir) == []
  end

  @tag :tmp_dir
  test "identifies the reply withheld by a streaming guardrail", %{tmp_dir: dir} do
    scope = Store.scoped(:ets, ExAgent.Run.new_id("capture-source"))
    config = Map.put(continuation(scope, :ephemeral), :retain_failed_turn, true)
    guard = Guardrail.stream("draft", fn _ -> {:tripwire, "private_text"} end)
    agent = ExAgent.new(model: %Test{script: [@draft]}, capabilities: [guard])

    assert {:error, %RunError{reason: {:guardrail_tripped, "draft", :stream, "private_text"}}} =
             ExAgent.run(agent, @input, continuation: config, stream_text: true)

    assert {:ok, %{status: :failed} = source} =
             Continuation.get(scope, config.id, diagnostics: true)

    refute Jason.encode!(source.record) =~ @draft

    assert {:error, {:capture_body_unavailable, {:model_response, 1}, :withheld}} =
             Capture.from_run(source, agent,
               name: "withheld",
               suite: "failure",
               dir: dir,
               redact: &redact/2
             )
  end

  defp capture_and_replay(dir, scope, durability, decision) do
    config = continuation(scope, durability)
    owner = self()

    tool =
      tool(fn args ->
        send(owner, {:real_effect, args})
        @receipt
      end)

    call = %Part.ToolCall{tool_name: tool.name, tool_call_id: @call, args: %{"id" => @argument}}

    model =
      %Test{
        script: [
          Message.new_response([call],
            finish_reason: :tool_calls,
            usage: %Usage{input_tokens: nil, output_tokens: 7, details: %{@usage => 1}}
          ),
          @draft
        ]
      }

    incident =
      ExAgent.new(
        instructions: @instruction,
        model: model,
        tools: [tool],
        output_validators: [fn _, _ -> {:ok, @answer} end]
      )

    prior = Message.new_request([%Part.User{content: @prior}])
    opts = [continuation: config, message_history: [prior]]

    assert {:ok, %{status: :paused, run_id: run_id}} = ExAgent.run(incident, @input, opts)
    assert {:ok, pending} = Continuation.get(scope, config.id, diagnostics: true)

    assert {:error, :unconfirmed_terminal} =
             Capture.from_run(pending, incident,
               name: "still-paused",
               suite: "incident",
               dir: dir,
               redact: &redact/2
             )

    assert {:ok, [approval]} = Continuation.pending(scope, config.id)

    {verdict, review_opts, submitted} =
      case decision do
        :approve -> {:approve, [], @argument}
        :edit -> {{:approve, args: %{"id" => @edited}}, [tool: tool], @edited}
      end

    reviewer = [
      actor: @actor,
      authorize: fn actor, action, _ when action in [:approve, :edit] -> {:ok, actor} end
    ]

    assert {:ok, %{continuation: ref}} =
             Continuation.decide(scope, approval, verdict, reviewer ++ review_opts)

    assert {:ok, %{status: :succeeded, output: @answer}} =
             ExAgent.resume(incident, ref, continuation: config)

    assert_receive {:real_effect, %{"id" => ^submitted}}

    assert {:ok, %{status: :completed} = source} =
             Continuation.get(scope, config.id, diagnostics: true)

    File.cd!(dir, fn ->
      write_suite()
      Process.put(:capture_source, {scope, config.id})
      Process.put(:capture_owner, owner)

      args = ~w(--suite incident --run) ++ [run_id]

      denied =
        capture_io(:stderr, fn -> assert capture(~w(--suite incident --run denied)) == 2 end)

      assert denied =~ "unauthorized"
      assert Path.wildcard("evals/fixtures/**/*") == []

      Process.put(:skip_capture_redactor, true)
      assert capture_io(:stderr, fn -> assert capture(args) == 2 end) =~ "required"
      assert Path.wildcard("evals/fixtures/**/*") == []
      Process.delete(:skip_capture_redactor)

      Process.put(:capture_variant, :failed)
      assert capture_io(fn -> assert capture(args) == 0 end) =~ "Captured"

      assert [case_path] = Path.wildcard("evals/fixtures/**/case.json")
      assert [fixture_path] = Path.wildcard("evals/fixtures/**/fixture.json")
      case_bytes = File.read!(case_path)
      fixture_bytes = File.read!(fixture_path)

      for marker <- [
            @input,
            @argument,
            @edited,
            @receipt,
            @draft,
            @answer,
            @actor,
            @call,
            @prior,
            @instruction,
            @usage,
            run_id,
            source.record_id,
            scope.namespace
          ] do
        refute case_bytes =~ marker
        refute fixture_bytes =~ marker
      end

      refute fixture_bytes =~ "\"request\":"

      assert {:ok,
              %Case{
                input: "safe prompt",
                metadata: %{
                  status: :succeeded,
                  observed_output: "Unexpected approval",
                  capture: meta
                }
              }} =
               Case.from_map(Jason.decode!(case_bytes))

      assert %{"requests" => 2, "tool_calls" => 1} = meta

      assert %{"input_tokens" => nil, "output_tokens" => 7, "accounting" => accounting} =
               meta["usage"]

      assert %{"input" => "unavailable", "output" => "partial"} = accounting["availability"]
      assert accounting["cost"]["cents"] == nil

      assert {:ok, f} = Fixture.open(fixture_path, case: "review-order")
      assert {:ok, _} = Fixture.close(f)

      assert replay() == 1
      Process.put(:capture_variant, :fixed)
      assert replay() == 0

      assert [
               %{
                 "requests" => 2,
                 "tool_calls" => 1,
                 "input_tokens" => nil,
                 "output_tokens" => 7,
                 "token_coverage" => %{"input" => "unknown", "output" => "partial"},
                 "cost_cents" => nil,
                 "passed" => true,
                 "fixture" => "replay"
               }
             ] =
               Jason.decode!(File.read!("report.json"))["results"]

      Process.put(:capture_variant, :mutated)
      assert replay() == 1

      assert capture_io(:stderr, fn -> assert capture(args) == 2 end) =~ "capture_exists"
      assert File.read!(case_path) == case_bytes
      assert File.read!(fixture_path) == fixture_bytes
      assert {:ok, ^source} = Continuation.get(scope, config.id, diagnostics: true)
      refute_received {:real_effect, _}
      refute_received :live_test_tool
    end)
  end

  defp capture_failed(dir, scope, durability, failure) do
    config = Map.put(continuation(scope, durability), :retain_failed_turn, true)
    owner = self()

    lookup =
      %{
        tool(fn args ->
          send(owner, {:real_effect, args})
          if failure == :tool_failure, do: {:error, @ledger_error}, else: @receipt
        end)
        | requires_approval: false
      }

    call = %Part.ToolCall{tool_name: lookup.name, tool_call_id: @call, args: %{"id" => @argument}}

    response =
      Message.new_response([call],
        finish_reason: :tool_calls,
        usage: %Usage{input_tokens: nil, output_tokens: 7}
      )

    draft =
      Message.new_response([%Part.Text{content: @draft}],
        finish_reason: :stop,
        continuation: %{
          "version" => 1,
          "provider" => "openai",
          "model" => "fixture",
          "endpoint" => nil,
          "message_metadata" => %{"store" => true, "response_id" => @provider_reply},
          "reasoning_details" => []
        }
      )

    agent =
      ExAgent.new(
        model: %Test{script: [response, draft]},
        tools: [lookup],
        capabilities: if(failure == :output_guardrail, do: [refund_guard(@draft)], else: [])
      )

    assert {:error, %RunError{reason: reason, partial: %{run_id: run_id}}} =
             ExAgent.run(agent, @input, continuation: config)

    assert reason == failure_reason(failure, @ledger_error)
    assert_receive {:real_effect, %{"id" => @argument}}

    assert {:ok, %{status: :failed} = source} =
             Continuation.get(scope, config.id, diagnostics: true)

    assert {:ok, %{timeline: %{history: []}} = summary} =
             Continuation.get(scope, config.id, timeline: true)

    refute Map.has_key?(summary, :record)
    assert {:ok, []} = Message.from_json(source.record["snapshot"]["message_history"])

    if failure == :output_guardrail do
      assert {:ok, %{items: items}} = Retention.inventory(scope, id: config.id)

      assert {:provider_copy, %{kind: :response, provider: "openai", id: @provider_reply}} in items
    end

    test_agent =
      ExAgent.new(
        model: %Test{script: [:invalid]},
        tools: [%{lookup | call: fn _ -> send(owner, :live_test_tool) end}],
        capabilities:
          if(failure == :output_guardrail, do: [refund_guard("safe model answer")], else: [])
      )

    assert {:error, {:capture_body_unavailable, :journal, :diagnostics_required}} =
             Capture.from_run(summary, test_agent,
               name: "refund-order",
               suite: "failure",
               dir: dir,
               redact: &redact/2
             )

    if failure == :output_guardrail do
      assert {:error, :capture_harness_mismatch} =
               Capture.from_run(source, %{test_agent | capabilities: []},
                 name: "refund-order",
                 suite: "failure",
                 dir: dir,
                 redact: &redact/2
               )
    end

    File.cd!(dir, fn ->
      write_failure_suite()
      Process.put(:capture_source, {scope, config.id})
      Process.put(:capture_target, test_agent)

      args = ~w(--suite failure --run) ++ [run_id]
      assert capture_io(fn -> assert capture(args) == 0 end) =~ "Captured"
      assert replay(~w(--suite failure --only review-order)) == 1

      if failure == :output_guardrail do
        Process.put(:capture_target, %{test_agent | capabilities: []})
        assert replay(~w(--suite failure --only review-order)) == 0
      end
    end)

    assert [case_path] = Path.wildcard(Path.join(dir, "evals/fixtures/**/case.json"))
    assert [fixture_path] = Path.wildcard(Path.join(dir, "evals/fixtures/**/fixture.json"))
    case_bytes = File.read!(case_path)
    fixture_bytes = File.read!(fixture_path)

    for marker <- [
          @input,
          @argument,
          @receipt,
          @draft,
          @call,
          @provider_reply,
          run_id,
          to_string(@ledger_error)
        ] do
      refute case_bytes =~ marker
      refute fixture_bytes =~ marker
    end

    assert {:ok, %Case{metadata: %{status: :failed}} = entry} =
             case_bytes |> Jason.decode!() |> Case.from_map()

    assert %{results: [replayed], summary: %{passed: 0, errors: 1}} =
             Eval.run(test_agent, [entry], fixtures: [dir: Path.join(dir, "evals/fixtures")])

    assert replayed.run_status == :failed
    assert replayed.error == failure_reason(failure, :captured_tool_failure)
    assert replayed.requests == if(failure == :output_guardrail, do: 2, else: 1)
    assert replayed.tool_calls == 1
    assert replayed.input_tokens == nil
    assert {:ok, ^source} = Continuation.get(scope, config.id, diagnostics: true)
    refute_received {:real_effect, _}
    refute_received :live_test_tool

    if failure == :output_guardrail do
      purged_config = %{config | id: "purged", retain_failed_turn: false}
      assert {:error, %RunError{}} = ExAgent.run(agent, @input, continuation: purged_config)
      assert_receive {:real_effect, %{"id" => @argument}}
      assert {:ok, purged} = Continuation.get(scope, purged_config.id, diagnostics: true)

      # The prepared second request still attests the first reply and return.
      assert {:error, {:capture_body_unavailable, {:model_response, 2}, :purged}} =
               Capture.from_run(purged, test_agent,
                 name: "purged",
                 suite: "failure",
                 dir: dir,
                 redact: &redact/2
               )
    end
  end

  defp refund_guard(answer) do
    Guardrail.output("refund_receipt", fn
      ^answer -> {:tripwire, "missing_receipt"}
      _ -> :ok
    end)
  end

  defp failure_reason(:output_guardrail, _),
    do: {:guardrail_tripped, "refund_receipt", :output, "missing_receipt"}

  defp failure_reason(:tool_failure, reason),
    do: {:tool_execution_failed, "lookup_order", reason}

  defp write_failure_suite do
    File.mkdir_p!("evals")

    File.write!("evals/failure_eval.exs", """
    defmodule CaptureIncidentSuite do
      use ExAgent.Eval.Suite, name: "failure"

      def cases, do: []
      def capture(id), do: ExAgent.EvalCaptureTest.suite_source(id)
      def target(_), do: Process.get(:capture_target)
      def evaluators do
        [ExAgent.Eval.evaluator("refund response", fn %{output: output} ->
          output == "safe model answer"
        end)]
      end
    end
    """)
  end

  def suite_source(run_id) do
    {scope, id} = Process.get(:capture_source)

    with {:ok, %{run_id: ^run_id} = source} <- Continuation.get(scope, id, diagnostics: true) do
      options = [name: "review-order", expected: "Needs review"]

      options =
        if Process.get(:skip_capture_redactor), do: options, else: [redact: &redact/2] ++ options

      {:ok, source, options}
    else
      _ -> {:error, :unauthorized}
    end
  end

  def suite_agent(owner, variant) do
    validator = fn "safe model answer", _ ->
      case variant do
        :failed -> {:ok, "Unexpected approval"}
        :fixed -> {:ok, "Needs review"}
        :mutated -> {:ok, "Approved"}
      end
    end

    ExAgent.new(
      model: %Test{script: [:invalid]},
      tools: [tool(fn _ -> send(owner, :live_test_tool) end)],
      output_validators: [validator]
    )
  end

  defp redact(:input, @input), do: {:ok, "safe prompt"}
  defp redact(:output, @answer), do: {:ok, "Unexpected approval"}
  defp redact(:output, @draft), do: {:ok, "safe model answer"}
  defp redact(:model_text, @draft), do: {:ok, "safe model answer"}
  defp redact(:tool_arguments, %{"id" => @argument}), do: {:ok, %{"id" => "order"}}
  defp redact(:tool_arguments, %{"id" => @edited}), do: {:ok, %{"id" => "reviewed-order"}}
  defp redact(:tool_name, "lookup_order"), do: {:ok, "lookup_order"}
  defp redact(:tool_result, @receipt), do: {:ok, "safe receipt"}
  defp redact(:denial_message, @denial), do: {:ok, "safe denial"}
  defp redact(:expected, "Needs review"), do: {:ok, "Needs review"}

  defp tool(call) do
    Tool.new(
      name: "lookup_order",
      takes_ctx: false,
      requires_approval: true,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{"id" => %{"type" => "string"}},
        "required" => ["id"]
      },
      call: call
    )
  end

  defp continuation(scope, durability) do
    %{
      store: scope,
      id: "captured-source",
      durability: durability,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "orders", "version" => "1"},
      policy: %{"id" => "orders", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp write_suite do
    File.mkdir_p!("evals")

    File.write!("evals/incident_eval.exs", """
    defmodule CaptureIncidentSuite do
      use ExAgent.Eval.Suite, name: "incident"
      alias ExAgent.{Eval, EvalCaptureTest}

      def cases, do: []
      def capture(id), do: EvalCaptureTest.suite_source(id)
      def target(_), do: EvalCaptureTest.suite_agent(Process.get(:capture_owner), Process.get(:capture_variant))

      def evaluators do
        [
          Eval.equals(),
          Eval.tool_called("lookup_order", times: 1, status: :succeeded),
          Eval.evaluator("approved", fn %{trajectory: [%{actions: [review, :resume]}]} ->
            elem(review, 0) in [:approve, :edit]
          end)
        ]
      end
    end
    """)
  end

  defp replay(args \\ ~w(--suite incident --save report.json)) do
    test = self()

    capture_io(fn ->
      send(test, {:replay_exit, EvalTask.execute(args)})
    end)

    assert_receive {:replay_exit, code}
    code
  after
    unload_suite()
  end

  defp capture(args) do
    CaptureTask.execute(args)
  after
    unload_suite()
  end

  defp unload_suite do
    :code.delete(CaptureIncidentSuite)
    :code.purge(CaptureIncidentSuite)
  end
end
