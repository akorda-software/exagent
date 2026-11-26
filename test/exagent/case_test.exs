defmodule ExAgent.CaseTest do
  use ExAgent.Case, async: true

  alias ExAgent.{Event, Message, RequestError}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test, as: TestModel

  test "a redacted regression case survives a JSON round trip" do
    terminal = ExAgent.run(ExAgent.new(model: test_model(["Answer"])), "Question")

    assert {:ok, captured} =
             ExAgent.Eval.Case.from_run(terminal,
               name: "support",
               redact: fn _, item -> {:ok, item} end,
               expected: %{"decision" => "approved"},
               version: "1"
             )

    assert {:ok, data} = ExAgent.Case.to_map(captured)

    assert {:ok, ^captured} =
             data |> Jason.encode!() |> Jason.decode!() |> ExAgent.Case.from_map()

    assert {:error, :invalid_case} = ExAgent.Case.from_map(Map.put(data, "run_opts", []))

    assert {:error, :invalid_case} =
             ExAgent.Case.to_map(%{captured | run_opts: [deps: %{secret: "private"}]})
  end

  test "scripts calls and checks arguments, return status and events" do
    tool =
      ExAgent.Tool.new(
        name: "lookup",
        takes_ctx: false,
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"id" => %{"type" => "integer"}},
          "required" => ["id"]
        },
        call: fn _ -> {:ok, "found"} end
      )

    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "lookup-1", args: %{"id" => 3}}
    agent = ExAgent.new(model: test_model([{:tool_calls, [call]}, "Ready"]), tools: [tool])
    events = agent |> ExAgent.run_stream("lookup") |> Enum.to_list()
    terminal = List.last(events)

    assert :ok = assert_tool_called(terminal, "lookup", times: 1, status: :succeeded)
    assert :ok = assert_tool_called(terminal, "lookup", args: &(&1["id"] == 3))
    assert :ok = assert_tool_called(terminal, "delete", times: 0)
    assert :ok = assert_output(terminal, "Ready")

    assert {:tool_call_finished, _} =
             assert_event(events, :tool_call_finished, &(&1.tool == "lookup"))

    assert {:result, _} = assert_event(events, :result, &(&1.output == "Ready"))

    assert_raise ExUnit.AssertionError, fn ->
      assert_tool_called(terminal, "lookup", status: :denied)
    end

    assert_raise ExUnit.AssertionError, fn ->
      assert_tool_called(terminal, "lookup", args: &(&1["id"] == 4))
    end

    assert_raise ExUnit.AssertionError, fn -> assert_output(terminal, "Wrong") end

    assert_raise ExUnit.AssertionError, fn ->
      assert_event(events, :tool_call_finished, fn _ -> false end)
    end

    assert_raise ArgumentError, ~r/collected list/, fn ->
      assert_event(Stream.map(events, fn _ -> flunk("stream was enumerated") end), :result)
    end

    assert %Event{type: :run_finished} =
             assert_event(
               [
                 %Event{
                   type: :run_finished,
                   id: "event",
                   seq: 1,
                   occurred_at: DateTime.utc_now(),
                   payload: %{status: :succeeded}
                 }
               ],
               :run_finished,
               &(&1.status == :succeeded)
             )
  end

  test "unknown counters and prices cannot satisfy a zero assertion" do
    terminal = ExAgent.run(ExAgent.new(model: test_model(["done"])), "start")

    assert :ok =
             assert_usage(terminal,
               input: {:unknown, nil},
               output: {:unknown, nil},
               quality: "unknown"
             )

    assert :ok = assert_cost(terminal, :unknown)

    assert_raise ExUnit.AssertionError, fn -> assert_usage(terminal, input: {:complete, 0}) end
    assert_raise ExUnit.AssertionError, fn -> assert_cost(terminal, {:estimated, 0}) end
  end

  test "zero, normalized coverage and an estimated total or a subtotal are distinct" do
    usage = %Usage{input_tokens: 0, output_tokens: 2}

    response =
      Message.new_response([%Part.Text{content: "done"}], finish_reason: :stop, usage: usage)

    agent = ExAgent.new(model: test_model([response]))
    terminal = ExAgent.run(agent, "start", estimate_cost: fn _ -> 0 end)

    assert :ok =
             assert_usage(terminal,
               input: {:complete, 0},
               output: {:complete, 2},
               quality: "reported"
             )

    assert :ok = assert_cost(terminal, {:estimated, 0})

    usage = Usage.normalized(%{input_tokens: 7, output_tokens: 2})
    model = test_model([%{response | usage: usage}])

    terminal =
      ExAgent.run(%{agent | model: model}, "start", estimate_cost: fn _ -> {:partial, 4} end)

    assert :ok =
             assert_usage(terminal,
               input: {:complete, 7},
               output: {:complete, 2},
               quality: "normalized"
             )

    assert :ok = assert_cost(terminal, {:partial, 4})
    assert_raise ExUnit.AssertionError, fn -> assert_cost(terminal, {:estimated, 4}) end
  end

  test "stream failures keep partial usage and cannot assert a successful nil output" do
    failure = %RequestError{provider: :test, reason: :timeout, transport: :timeout}
    usage = %Usage{input_tokens: 3, output_tokens: nil}
    script = TestModel.stream([{:text_delta, "draft"}, {:usage, usage}], {:error, failure})

    stream =
      ExAgent.run_stream(ExAgent.new(model: test_model([script])), "start", stream_text: true)

    events = Enum.to_list(stream)
    terminal = List.last(events)

    assert {:error, %ExAgent.RunError{}} = terminal
    assert {:text_delta, %{text: "draft"}} = assert_event(events, :text_delta)
    assert :ok = assert_usage(terminal, input: {:partial, 3}, output: {:unknown, nil})
    assert :ok = assert_cost(terminal, :unknown)
    assert_raise ExUnit.AssertionError, fn -> assert_output(terminal, nil) end
  end

  test "a scripted model requires at least one request and cannot silently continue" do
    assert_raise ArgumentError, ~r/nonempty proper list/, fn -> test_model([]) end

    assert_raise ArgumentError, ~r/nonempty proper list/, fn ->
      test_model(["done" | :invalid])
    end

    call = %Part.ToolCall{tool_name: "missing", tool_call_id: "missing-1", args: %{}}
    agent = ExAgent.new(model: test_model([{:tool_calls, [call]}]))

    assert {:error, %{reason: {:model_request_failed, %RequestError{reason: %ArgumentError{}}}}} =
             ExAgent.run(agent, "start")
  end
end
