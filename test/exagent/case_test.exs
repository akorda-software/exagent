defmodule ExAgent.CaseTest do
  use ExAgent.Case, async: true

  alias ExAgent.{Event, Message, RequestError}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test, as: TestModel

  defmodule ModifyRequest do
    use ExAgent.Capability
    defstruct [:fun]

    def before_model_request(%{fun: fun}, request, _), do: {:ok, fun.(request)}
  end

  defmodule OtherModel do
    @behaviour ExAgent.Model
    defstruct [:owner]

    def model_name(_), do: "other"
    def system(_), do: "test"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}

    def request(%{owner: owner}, _, _, _) do
      send(owner, :other_model_dispatched)
      {:error, :unexpected_request}
    end
  end

  test "stable prefix compares real Test projections through a full streamed tool turn" do
    counter = :atomics.new(1, [])

    factory = fn ->
      :atomics.add(counter, 1, 1)
      prefix_agent(instructions: ["One stable rule.", fn _ -> "Stable computed context." end])
    end

    assert :ok =
             assert_stable_prefix(factory, "look up",
               runs: 3,
               run_opts: [stream_text: true, tool_call_deltas: true]
             )

    assert :atomics.get(counter, 1) == 3
    assert :ok = assert_stable_prefix(prefix_agent(), "look up", runs: 1)
  end

  test "stable prefix identifies system drift, tool order and output policy across runs" do
    counter = :atomics.new(1, [])

    changing =
      prefix_agent(instructions: fn _ -> "Instruction #{:atomics.add_get(counter, 1, 1)}" end)

    assert_raise ExUnit.AssertionError, ~r/cross-run request 1.*:system/, fn ->
      assert_stable_prefix(changing, "look up")
    end

    factory = fn ->
      agent = prefix_agent()
      tools = [prefix_tool("extra") | agent.tools]

      if rem(:atomics.add_get(counter, 1, 1), 2) == 1,
        do: %{agent | tools: tools},
        else: %{agent | tools: Enum.reverse(tools)}
    end

    assert_raise ExUnit.AssertionError, ~r/cross-run request 1.*:tools/, fn ->
      assert_stable_prefix(factory, "look up")
    end

    factory = fn ->
      repair = if rem(:atomics.add_get(counter, 1, 1), 2) == 1, do: :lenient, else: :none

      call = %Part.ToolCall{
        tool_name: "final_result",
        tool_call_id: "answer",
        args: %{"code" => 7}
      }

      ExAgent.new(
        model: test_model([{:tool_calls, [call]}]),
        output: %{type: "object", properties: %{code: %{type: "integer"}}},
        output_repair: repair
      )
    end

    assert_raise ExUnit.AssertionError, ~r/cross-run request 1.*:output/, fn ->
      assert_stable_prefix(factory, "calculate")
    end
  end

  test "stable prefix reports the step and the first changed history message" do
    history = [Message.new_request([%Part.User{content: "earlier"}])]

    change = %ModifyRequest{
      fun: fn request ->
        if request.step == 2 do
          [earlier, active | rest] = request.messages
          active = %{active | parts: [%Part.User{content: "reworded"}]}
          %{request | messages: [earlier, active | rest]}
        else
          request
        end
      end
    }

    assert_raise ExUnit.AssertionError, ~r/step 1 -> 2 changed :history at message 2/, fn ->
      assert_stable_prefix(prefix_agent(capabilities: [change]), "look up",
        run_opts: [message_history: history]
      )
    end

    change = %ModifyRequest{
      fun: fn request -> if request.step == 2, do: %{request | tools: []}, else: request end
    }

    assert_raise ExUnit.AssertionError, ~r/step 1 -> 2 changed :tools/, fn ->
      assert_stable_prefix(prefix_agent(capabilities: [change]), "look up", runs: 1)
    end
  end

  test "stable prefix rejects invalid options and refuses a hook-selected model" do
    other = %OtherModel{owner: self()}

    assert_raise ArgumentError, ~r/ExAgent.Models.Test/, fn ->
      assert_stable_prefix(fn -> ExAgent.new(model: other) end, "look up")
    end

    for opts <- [
          [runs: 0],
          [runs: 1.5],
          [run_opts: %{}],
          [run_opts: [imaginary: true]],
          [runs: 1, runs: 2]
        ] do
      assert_raise ArgumentError, fn -> assert_stable_prefix(prefix_agent(), "look up", opts) end
    end

    mutable = %ModifyRequest{fun: &%{&1 | model: other}}

    assert_raise ExUnit.AssertionError, ~r/selected a non-Test model before dispatch/, fn ->
      assert_stable_prefix(prefix_agent(capabilities: [mutable]), "look up")
    end

    refute_received :other_model_dispatched
  end

  test "stable prefix identifies a run failure before the first Test request" do
    assert_raise ExUnit.AssertionError,
                 ~r/run 1 produced no Test model requests.*\{:invalid_prompt_part, 0\}/,
                 fn -> assert_stable_prefix(prefix_agent(), [42]) end
  end

  defp prefix_agent(opts \\ []) do
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "lookup", args: %{}}

    defaults = [
      model: test_model([{:tool_calls, [call]}, "done"]),
      tools: [prefix_tool("lookup")]
    ]

    ExAgent.new(Keyword.merge(defaults, opts))
  end

  defp prefix_tool(name), do: ExAgent.Tool.new(name: name, call: fn _, _ -> "ok" end)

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
