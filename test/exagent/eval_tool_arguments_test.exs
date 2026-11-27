defmodule ExAgent.EvalToolArgumentsTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Eval, Message, Retention}
  alias ExAgent.Eval.{Case, Report}
  alias ExAgent.Message.Part.ToolCall

  test "scores each field and explains exact, normalized, missing, extra and mismatched values" do
    expected = [
      %{
        "tool" => "lookup",
        "args" => %{"id" => 7, "tags" => ["Straße"], "code" => "A", "absent" => nil}
      }
    ]

    observed = %{"id" => 7, "tags" => [" STRASSE "], "code" => "B", "unexpected" => "private"}
    check = Eval.tool_arguments(threshold: 0.3)
    report = evaluate(expected, [call("lookup", Jason.encode!(observed))], check)

    assert [%{passed: true, scores: [%{score: 0.3, reason: reason}]}] = report.results
    assert reason =~ ~s("id": exact)
    assert reason =~ ~s("tags": normalized)
    assert reason =~ ~s("absent": missing)
    assert reason =~ ~s("unexpected": extra)
    assert reason =~ ~s("code": mismatch)
    refute reason =~ "private"

    assert {:ok, %{"results" => [%{"scores" => [%{"reason" => nil}]}]}} = Report.to_map(report)

    assert {:ok, %{"results" => [%{"scores" => [%{"reason" => ^reason}]}]}} =
             Report.to_map(report, include_content: true)
  end

  test "pairs occurrences by name and treats no-argument, missing and extra calls as evidence" do
    expected = [
      %{tool: "lookup", args: %{id: 7}},
      %{tool: "ping", args: %{}},
      %{tool: "ping", args: %{}}
    ]

    calls = [
      call("ping", nil),
      call("lookup", %{"id" => 7}),
      call("extra", nil),
      %{call("output", %{}) | kind: :output}
    ]

    assert [%{scores: [%{score: 0.5, reason: reason}]}] =
             evaluate(expected, calls, Eval.tool_arguments()).results

    assert reason =~ ~s("ping" #1: exact)
    assert reason =~ ~s("ping" #2: missing)
    assert reason =~ ~s("extra" #1: extra)
    refute reason =~ "output"
  end

  test "an absent expectation skips, while an empty list asserts that there were no calls" do
    check = Eval.tool_arguments()
    assert [%{scores: [%{score: nil}]}] = evaluate(:absent, [], check).results
    assert [%{scores: [%{score: 1.0}]}] = evaluate([], [], check).results
    assert [%{scores: [%{score: +0.0}]}] = evaluate([], [call("extra", nil)], check).results
  end

  test "malformed arguments get no credit and truncated evidence gets a grading error" do
    expected = [%{tool: "lookup", args: %{id: 7}}]
    check = Eval.tool_arguments(threshold: 0)

    assert [%{scores: [%{score: +0.0, reason: invalid}]}] =
             evaluate(expected, [call("lookup", ~s({"id":7,"id":7}))], check).results

    assert invalid =~ ~s("id": invalid_arguments)

    assert [%{passed: false, scores: [%{error: true, reason: reason}]}] =
             evaluate(
               expected,
               [],
               check,
               Retention.marker(:response, 20_000, 8_192)
             ).results

    assert reason =~ "Tool argument evidence is incomplete"
  end

  defp call(name, args), do: %ToolCall{tool_name: name, args: args, tool_call_id: name}

  defp evaluate(expected, calls, check, marker \\ nil) do
    metadata = if expected == :absent, do: %{}, else: %{"expected_tool_calls" => expected}
    entry = Case.new("case", "task", metadata: metadata)
    response = %{Message.new_response(calls) | payload_omitted: marker}
    target = fn _, _ -> {:ok, %{output: "done", new_messages: [response]}} end
    Eval.run(target, [entry], evaluators: [check])
  end
end
