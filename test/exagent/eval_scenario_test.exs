defmodule ExAgent.EvalScenarioTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Continuation, Eval, Message, Store, Tool}
  alias ExAgent.Eval.{Case, Report, Scenario, Simulator}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test

  defmodule PauseBarrier do
    def capabilities(_), do: Store.ETS.capabilities(Store.ETS)
    def load_record(_, key), do: Store.ETS.load_record(Store.ETS, key)
    def scan_records(_, ns, query), do: Store.ETS.scan_records(Store.ETS, ns, query)

    def transition(owner, {_, _, id} = key, revision, command) do
      reply = Store.ETS.transition(Store.ETS, key, revision, command)

      if command["operation"] == "pause" do
        send(owner, {:pause_committed, self(), id})

        receive do
          :release -> :ok
        end
      end

      reply
    end
  end

  setup do
    store = Store.scoped(:ets, "eval-scenario")
    effects = :ets.new(:effects, [:public, :duplicate_bag])
    ref = %{"id" => "scenario", "version" => "1"}

    config = %{
      store: store,
      definition: ref,
      policy: ref,
      model_ref: ref,
      durability: :ephemeral,
      lease_ms: 30_000,
      expires_at: nil,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => i} -> {:ok, %{model | index: i}} end
      }
    }

    tool =
      Tool.new(
        name: "write",
        requires_approval: true,
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"note" => %{"type" => "string"}},
          "required" => ["note"]
        },
        call: fn ctx, %{"note" => note} ->
          :ets.insert(effects, {ctx.run_id, note})
          note
        end
      )

    reviewer = [actor: :ci, authorize: fn :ci, _, _ -> {:ok, "ci"} end]
    %{config: config, effects: effects, tool: tool, reviewer: reviewer}
  end

  test "a simulated user stops at an approval pause without deciding or dispatching it", ctx do
    simulator =
      Simulator.new(
        model: %Test{script: ["write a note"]},
        persona: "An author",
        objective: "Request a note",
        stop_when: "The note was written",
        allow_live: true
      )

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call("one")]}]}, tools: [ctx.tool])

    entry =
      Case.new("paused simulation", Scenario.simulated(simulator),
        run_opts: [continuation: ctx.config]
      )

    check =
      Eval.evaluator("pause", fn %{trajectory: [turn], simulation: simulation} ->
        simulation.stop == :paused and turn.actions == []
      end)

    assert [%{passed: true, run_status: :paused, turn_count: 1, continuation_id: id}] =
             Eval.run(agent, [entry], evaluators: [check]).results

    assert {:ok, [_approval]} = Continuation.pending(ctx.config.store, id)
    assert :ets.tab2list(ctx.effects) == []
  end

  @tag :tmp_dir
  test "correction, C7 edit and resume grade once per complete conversation on record and replay",
       ctx do
    owner = self()

    live = fn messages, _ ->
      send(owner, :model_ran)

      assert ["draft", "correction"] ==
               for(%Part.User{content: text} <- Message.parts(messages), do: text)

      {:tool_calls, [call("one")]}
    end

    agent =
      ExAgent.new(
        model: %Test{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
          script: ["drafted", live, "done", "bye"]
        },
        tools: [ctx.tool]
      )

    grader = %Test{
      usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
      script: [
        fn messages, _ ->
          [task] = for %Part.User{content: text} <- Message.parts(messages), do: text
          assert task =~ "drafted"
          assert task =~ "correction"
          "VERDICT: PASS"
        end
      ]
    }

    actions = [{:edit, "write", %{"note" => "edited"}}, :resume]
    scenario = Scenario.new(["draft", {"correction", actions}, "finish"], reviewer: ctx.reviewer)

    entry =
      Case.new("conversation", scenario, expected: "bye", run_opts: [continuation: ctx.config])

    observed =
      Eval.evaluator("effect", fn %{trajectory: [draft, corrected, final]} ->
        assert draft.output == "drafted"
        assert corrected.actions == actions
        assert corrected.accounting.requests == 2
        assert corrected.tool_calls == 1
        assert final.status == :succeeded
        assert [{_, "edited"}] = :ets.lookup(ctx.effects, corrected.run_id)

        assert {:ok, %{status: :completed}} =
                 Continuation.get(ctx.config.store, corrected.continuation_id)

        true
      end)

    opts = [
      repeat: 2,
      evaluators: [
        observed,
        Eval.equals(),
        Eval.tool_called("write", times: 1, status: :succeeded),
        Eval.judge(model: grader, criteria: "Follow the correction")
      ]
    ]

    [record, replay] =
      for {mode, stream?} <- [{:record, false}, {:replay, true}] do
        report =
          Eval.run(
            agent,
            [entry],
            opts ++ [fixtures: [dir: ctx.tmp_dir, mode: mode], run_opts: [stream_text: stream?]]
          )

        assert report.summary.passed == 2, inspect(report.results)
        assert report.summary.reliability[2].pass_hat_k == 1.0
        assert report.summary.requests == 8
        assert report.summary.tool_calls == 2
        assert report.summary.grading.requests == 2
        assert Enum.all?(report.results, &(&1.turn_count == 3 and &1.input_tokens == 4))
        assert {:ok, json} = Report.to_map(report, output_preview: 0, reasons: false)
        refute Jason.encode!(json) =~ "drafted"
        assert {:ok, read} = Report.from_map(json)
        assert read.summary == report.summary
        assert Enum.all?(read.results, &(&1.turn_count == 3))
        report
      end

    assert %{verdict: :no_comparable_cases, unverified_cases: ["conversation"]} =
             Report.compare(record, replay)

    assert_received :model_ran
    assert_received :model_ran
    refute_received :model_ran
    assert :ets.info(ctx.effects, :size) == 4
  end

  test "a batch addresses duplicate names by call ID and refuses unexpected transitions", ctx do
    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call("a"), call("b")]}, "done"]},
        tools: [ctx.tool]
      )

    for {actions, reason} <- [
          {[{:approve, "write"}], :ambiguous_approval},
          {[{:approve, "other"}], :approval_missing},
          {[{:approve, {"write", "a"}}, :resume], :not_ready}
        ] do
      scenario = Scenario.new([{"start", actions}], reviewer: ctx.reviewer)
      row = row(agent, scenario, ctx.config)
      assert row.error == {:scenario, reason}
      refute row.passed
      assert row.requests == 1
      assert row.turn_count == 1
    end

    assert :ets.info(ctx.effects, :size) == 0

    scenario =
      Scenario.new([{"start", [{:approve, {"write", "a"}}, {:deny, {"write", "b"}}, :resume]}],
        reviewer: ctx.reviewer
      )

    assert %{passed: true, requests: 2, tool_calls: 2} =
             row(agent, scenario, ctx.config, [
               Eval.tool_called("write", name: "denied", times: 1, status: :denied),
               Eval.tool_called("write", times: 1, status: :succeeded)
             ])

    assert :ets.info(ctx.effects, :size) == 1

    assert %{passed: true, run_status: :paused, continuation_id: id} =
             row(agent, Scenario.new(["start"]), ctx.config, [
               Eval.evaluator("awaits approval", &(&1.result.status == :paused))
             ])

    assert {:ok, [_, _]} = Continuation.pending(ctx.config.store, id)

    assert %{passed: false, error: {:scenario, :pending_turn}, requests: 1} =
             row(agent, Scenario.new(["start", "next"]), ctx.config)
  end

  test "failed turns retain earlier accounting and unknown token dimensions", _ctx do
    reply = fn input, output ->
      Message.new_response([%Part.Text{content: "done"}],
        usage: %Usage{input_tokens: input, output_tokens: output},
        finish_reason: :stop
      )
    end

    agent = ExAgent.new(model: %Test{script: [reply.(2, nil), reply.(nil, 5)]})
    [row] = Eval.run(agent, [Case.new("mix", Scenario.new(["one", "two"]))]).results
    assert row.token_coverage == %{input: :partial, output: :partial}
    assert {row.input_tokens, row.output_tokens, row.requests} == {2, 5, 2}
    [failed] = Eval.run(agent, [Case.new("mix", Scenario.new(["one", "two", "fail"]))]).results
    refute failed.passed
    assert failed.scores == []

    assert {failed.turn_count, failed.requests, failed.input_tokens, failed.output_tokens} ==
             {3, 3, 2, 5}
  end

  test "a reviewer cannot redirect a scripted decision to a later pause of the same run", ctx do
    agent =
      ExAgent.new(
        model: %Test{
          script: [
            {:tool_calls, [call("first")]},
            {:tool_calls, [call("second")]},
            "done"
          ]
        },
        tools: [ctx.tool]
      )

    barrier = Store.scoped({PauseBarrier, self()}, ctx.config.store.namespace)
    scenario = Scenario.new([{"start", [{:approve, "write"}]}], reviewer: ctx.reviewer)
    attempt = Task.async(fn -> row(agent, scenario, %{ctx.config | store: barrier}) end)
    assert_receive {:pause_committed, writer, id}, 3000
    {:ok, [first]} = Continuation.pending(ctx.config.store, id)
    assert first.call_id == "first"

    {:ok, %{continuation: ready}} =
      Continuation.decide(ctx.config.store, first, :approve, ctx.reviewer)

    assert {:ok, %{status: :paused}} =
             ExAgent.resume(agent, ready, continuation: Map.put(ctx.config, :id, id))

    send(writer, :release)
    assert Task.await(attempt).error == {:scenario, :approval_missing}
    assert {:ok, [%{call_id: "second"}]} = Continuation.pending(ctx.config.store, id)
    assert :ets.info(ctx.effects, :size) == 1
  end

  test "a timeout in a later turn keeps the finished turn's qualified subtotals" do
    parent = self()

    wait = fn _, _ ->
      send(parent, :second_turn)
      Process.sleep(:infinity)
    end

    agent =
      ExAgent.new(
        model: %Test{
          usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1},
          script: ["done", wait]
        }
      )

    report = Eval.run(agent, [Case.new("timeout", Scenario.new(["one", "two"]))], timeout: 500)
    assert_received :second_turn
    assert [row] = report.results
    assert row.error == :timeout
    assert row.turn_count == 2
    assert {row.input_tokens, row.output_tokens, row.requests, row.tool_calls} == {1, 1, 1, 0}
    assert row.token_coverage == %{input: :partial, output: :partial}
    assert report.summary.request_coverage == :partial
    assert report.summary.tool_call_coverage == :partial
    assert row.cost_cents == nil
    assert {:ok, json} = Report.to_map(report)
    assert {:ok, imported} = Report.from_map(json)
    assert imported.summary == report.summary

    assert {:ok, %{"results" => [%{"requests" => nil, "tool_calls" => nil}]}} =
             Report.to_map(report, version: 1)
  end

  test "conversation reports retain turn data in v3 and project it for legacy readers" do
    evaluator = Eval.evaluator("one turn", &(length(&1.trajectory) == 1), version: "1")

    report =
      Eval.run(ExAgent.new(model: "test"), [Case.new("script", Scenario.new(["hi"]))],
        evaluators: [evaluator]
      )

    assert {:ok, %{"version" => 4, "results" => [%{"turn_count" => 1}]} = extended} =
             Report.to_map(report)

    assert {:ok, %{"version" => 2, "results" => [%{"turn_count" => 1}]} = v2} =
             Report.to_map(report, version: 2)

    assert {:ok, _} = Report.from_map(v2)

    assert {:ok, %{"version" => 1, "results" => [legacy]} = doc} =
             Report.to_map(report, version: 1)

    refute Map.has_key?(legacy, "turn_count")
    assert {:ok, _} = Report.from_map(doc)

    assert {:ok, %{results: [%{turn_count: 1, incomplete_turn: false}]}} =
             Report.from_map(%{doc | "results" => [Map.put(legacy, "turn_count", 1)]})

    assert {:error, :invalid_report} = Report.from_map(%{v2 | "version" => 1})
    assert {:ok, loaded} = Report.from_map(extended)
    assert %{comparable_case_count: 1} = Report.compare(report, loaded)
  end

  test "authorization, invalid edits and duplicate resume never dispatch an extra effect", ctx do
    agent =
      ExAgent.new(model: %Test{script: [{:tool_calls, [call("a")]}, "done"]}, tools: [ctx.tool])

    actions = [{:approve, "write"}, :resume]

    forbidden =
      Scenario.new([{"start", actions}],
        reviewer: [actor: :other, authorize: fn _, _, _ -> {:error, :unauthorized} end]
      )

    assert %{passed: false, error: :unauthorized, requests: 1} = row(agent, forbidden, ctx.config)
    invalid = Scenario.new([{"start", [{:edit, "write", %{}}, :resume]}], reviewer: ctx.reviewer)

    assert %{passed: false, error: {:invalid_args, _}, requests: 1} =
             row(agent, invalid, ctx.config)

    ready = Scenario.new([{"start", [{:approve, "write"}]}], reviewer: ctx.reviewer)

    assert %{passed: false, error: {:scenario, :resume_required}, requests: 1} =
             row(agent, ready, ctx.config)

    assert :ets.info(ctx.effects, :size) == 0
    duplicate = Scenario.new([{"start", actions ++ [:resume]}], reviewer: ctx.reviewer)

    assert %{passed: false, error: {:scenario, :not_ready}, requests: 2} =
             row(agent, duplicate, ctx.config)

    assert :ets.info(ctx.effects, :size) == 1
  end

  test "oversized scripts and invalid scenario options fail before dispatch", ctx do
    assert_raise ArgumentError, ~r/turns/, fn -> Scenario.new(["one", "two"], max_turns: 1) end
    assert_raise ArgumentError, ~r/turns/, fn -> Scenario.new([]) end
    assert_raise ArgumentError, ~r/turns/, fn -> Scenario.new([{"one", [:approve]}]) end

    assert_raise ArgumentError, ~r/reviewer/, fn ->
      Scenario.new([{"one", [{:approve, "tool"}]}])
    end

    agent = ExAgent.new(model: %Test{})
    actions = Scenario.new([{"one", [{:approve, "tool"}]}], reviewer: ctx.reviewer)

    assert_raise ArgumentError, ~r/require :continuation/, fn ->
      Eval.run(agent, [Case.new("no store", actions)])
    end

    assert_raise ArgumentError, ~r/without :id/, fn ->
      row(agent, actions, Map.put(ctx.config, :id, "collision"))
    end

    assert_raise ArgumentError, ~r/ExAgent target/, fn ->
      Eval.run(fn _, _ -> :ok end, [Case.new("function", Scenario.new(["x"]))])
    end

    [legacy] = Eval.run(agent, [Case.new("old", "hi")]).results
    assert legacy.turn_count == nil
    {:ok, json} = Report.to_map(Report.new([legacy]))
    refute Map.has_key?(hd(json["results"]), "turn_count")
    assert {:ok, _} = Report.from_map(json)

    invalid =
      Map.update!(json, "results", &Enum.map(&1, fn row -> Map.put(row, "turn_count", 0) end))

    assert {:error, :invalid_report} = Report.from_map(invalid)
  end

  defp call(id),
    do: %Part.ToolCall{tool_name: "write", tool_call_id: id, args: %{"note" => "original"}}

  defp row(agent, scenario, config, evaluators \\ []) do
    [row] =
      Eval.run(agent, [Case.new("script", scenario)],
        run_opts: [continuation: config],
        evaluators: evaluators
      ).results

    row
  end
end
