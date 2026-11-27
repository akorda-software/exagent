defmodule ExAgent.EvalSimulatorTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Eval, Message, RequestError, UsageLimits}
  alias ExAgent.Eval.{Case, Report, Scenario, Simulator}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test

  @tag :tmp_dir
  test "records and replays the same two-model conversation from cassette v4 and v3", %{
    tmp_dir: dir
  } do
    owner = self()

    follow_up = fn messages, _ ->
      assert Enum.any?(Message.parts(messages), fn
               %Part.System{content: prompt} -> prompt =~ "Courier customer"
               _ -> false
             end)

      assert [prompt] = for(%Part.User{content: text} <- Message.parts(messages), do: text)
      assert prompt =~ "Track order 42"
      assert prompt =~ "Which ZIP?"
      "10401"
    end

    user = %Test{script: ["Track order 42", follow_up, "[STOP]"], usage: used()}
    target = ExAgent.new(model: %Test{script: ["Which ZIP?", "Shipped"], usage: used()})

    observe =
      Eval.evaluator("trajectory", fn outcome ->
        exchange =
          Enum.map(outcome.trajectory, &Map.take(&1, [:prompt, :output, :status, :accounting]))

        send(owner, {:observed, exchange})
        outcome.simulation.stop == :condition_met
      end)

    run = fn model, agent, mode ->
      Eval.run(agent, [entry(model)], fixtures: [dir: dir, mode: mode], evaluators: [observe])
    end

    recorded = run.(user, target, :record)

    assert [
             %{
               passed: true,
               requests: 2,
               turn_count: 2,
               simulation: %{
                 stop: :condition_met,
                 usage: %{requests: 3, input_tokens: 6, output_tokens: 3, cost_cents: 3}
               }
             }
           ] = recorded.results

    assert_receive {:observed, exchange}

    assert Enum.map(exchange, &{&1.prompt, &1.output}) == [
             {"Track order 42", "Which ZIP?"},
             {"10401", "Shipped"}
           ]

    [path] = Path.wildcard(Path.join(dir, "*.json"))
    original = Jason.decode!(File.read!(path))
    assert %{"version" => 4, "attempts" => [%{"interactions" => interactions}]} = original
    assert length(interactions) == 5

    poison = fn _, _ -> send(owner, :live_model_called) && "unexpected" end
    replay_target = %{target | model: %Test{script: [poison]}}
    replay_user = %{user | script: [poison]}

    for version <- [4, 3] do
      File.write!(path, Jason.encode!(%{original | "version" => version}))
      replayed = run.(replay_user, replay_target, :replay)
      assert_receive {:observed, ^exchange}
      refute_received :live_model_called
      assert recorded.summary.simulation == replayed.summary.simulation
      assert recorded.summary.reliability == replayed.summary.reliability

      assert {:ok, %{"version" => 4} = report} = Report.to_map(replayed)
      assert {:ok, reloaded} = Report.from_map(report)
      assert hd(reloaded.results).simulation == hd(recorded.results).simulation
      assert {:ok, %{"version" => 3} = legacy} = Report.to_map(replayed, version: 3)
      assert {:ok, legacy} = Report.from_map(legacy)
      assert hd(legacy.results).simulation == nil
    end

    [attempt] = original["attempts"]

    without_follow_up =
      Enum.reject(interactions, &(&1["path"] == ["root", "exagent.eval.simulator/2"]))

    File.write!(
      path,
      Jason.encode!(%{
        original
        | "attempts" => [%{attempt | "interactions" => without_follow_up}]
      })
    )

    assert [
             %{
               passed: false,
               error:
                 {:model_request_failed,
                  %RequestError{provider: :fixture, reason: {:fixture_miss, _}}}
             }
           ] = run.(replay_user, replay_target, :replay).results

    refute_received :live_model_called
  end

  test "live simulation requires explicit opt-in before any case runs" do
    user = %Test{label: "hello"}
    target = ExAgent.new(model: %Test{label: "world"})

    assert_raise ArgumentError, ~r/requires a fixture or explicit allow_live/, fn ->
      Eval.run(target, [entry(user)])
    end
  end

  test "the turn limit makes no extra stop request and usage limits apply across turns" do
    user = %Test{script: ["first", "second"], usage: used()}
    target = ExAgent.new(model: %Test{label: "answer", usage: used()})
    opts = [evaluators: [Eval.equals()]]

    assert [
             %{
               passed: true,
               turn_count: 2,
               simulation: %{stop: :max_turns, usage: %{requests: 2}}
             }
           ] =
             Eval.run(target, [entry(user, allow_live: true, max_turns: 2)], opts).results

    for {limits, reason} <- [
          {%UsageLimits{request_limit: 1}, {:usage_limit_exceeded, :requests, 1}},
          {%UsageLimits{output_tokens_limit: 1}, {:usage_limit_exceeded, :output_tokens, 1}}
        ] do
      assert [
               %{
                 passed: false,
                 error: ^reason,
                 turn_count: 1,
                 simulation: %{stop: :failed, usage: %{requests: 1}}
               }
             ] =
               Eval.run(target, [entry(user, allow_live: true, usage_limits: limits)], opts).results
    end
  end

  test "a stop before the first exchange gives no target evidence" do
    target = ExAgent.new(model: %Test{script: [:must_not_run]})
    entry = entry(%Test{label: "[STOP]"}, allow_live: true)

    assert [
             %{
               turn_count: nil,
               error: {:scenario, :premature_simulator_stop},
               simulation: %{stop: :failed}
             }
           ] =
             Eval.run(target, [entry]).results
  end

  test "a timeout during the user request preserves closed target and qualified simulator usage" do
    user = %Test{script: ["first", fn _, _ -> Process.sleep(:infinity) end], usage: used()}
    target = ExAgent.new(model: %Test{label: "answer", usage: used()})

    assert [
             %{
               error: :timeout,
               turn_count: 1,
               incomplete_turn: false,
               requests: 1,
               simulation: %{
                 stop: :interrupted,
                 usage: %{
                   requests: 1,
                   request_coverage: :partial,
                   cost_cents: nil,
                   known_cost_cents: 1
                 }
               }
             }
           ] = Eval.run(target, [entry(user, allow_live: true)], timeout: 1_000).results
  end

  defp entry(user, opts \\ []) do
    defaults = [
      model: user,
      persona: "Courier customer",
      objective: "Find out whether order 42 was shipped",
      stop_when: "The courier gives the shipping status."
    ]

    scenario = defaults |> Keyword.merge(opts) |> Simulator.new() |> Scenario.simulated()
    Case.new("courier", scenario, expected: "answer")
  end

  defp used do
    Usage.with_estimated_cost(%Usage{input_tokens: 2, output_tokens: 1}, 1)
  end
end
