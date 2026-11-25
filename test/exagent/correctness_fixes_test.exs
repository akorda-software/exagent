defmodule ExAgent.CorrectnessFixesTest do
  use ExUnit.Case, async: true

  # Tests locking in the iteration-A correctness fixes against ExAgent's intent.
  alias ExAgent.{Tool}
  alias ExAgent.Message, as: Msg
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Test.WeatherReport

  defp find_part(messages, mod) do
    matcher = fn
      %struct{} = part -> if struct == mod, do: part, else: nil
      _ -> nil
    end

    Enum.find_value(messages, fn
      %Msg.Request{parts: parts} -> Enum.find_value(parts, matcher)
      %Msg.Response{parts: parts} -> Enum.find_value(parts, matcher)
      _ -> nil
    end)
  end

  describe "per-tool retry budget (BUG 1)" do
    test "a persistently-failing tool terminates at its max_retries, not max_steps" do
      always_fail =
        Tool.new(
          name: "boom",
          description: "always fails",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn _args -> raise ExAgent.ModelRetry, "kaboom" end
        )

      # model keeps re-calling the failing tool
      call = %Part.ToolCall{tool_name: "boom", args: %{}}

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls, [call]},
          {:tool_calls, [call]},
          {:tool_calls, [call]}
        ]
      }

      agent = ExAgent.new(model: model, tools: [always_fail])

      # max_retries defaults to 1 → 1 failure tolerated, 2nd consecutive failure errors.
      assert {:error,
              %ExAgent.RunError{
                reason: {:tool_retries_exhausted, "boom", _}
              }} =
               ExAgent.run(agent, "x")
    end

    test "a tool can raise ModelRetry with a message keyword and receive corrected input" do
      owner = self()

      retrier =
        Tool.new(
          name: "lookup",
          parameters_json_schema: %{
            type: "object",
            properties: %{code: %{type: "string"}},
            required: ["code"]
          },
          takes_ctx: false,
          call: fn
            %{"code" => "old"} ->
              raise ExAgent.ModelRetry, message: "Use the current code"

            %{"code" => "current"} ->
              send(owner, :lookup_completed)
              "found"
          end
        )

      lookup = fn code ->
        {:tool_calls,
         [%Part.ToolCall{tool_name: "lookup", tool_call_id: code, args: %{"code" => code}}]}
      end

      corrected = fn messages, _ ->
        %Part.ToolReturn{status: :validation_error, content: "Use the current code"} =
          find_part(messages, Part.ToolReturn)

        lookup.("current")
      end

      model = %ExAgent.Models.Test{script: [lookup.("old"), corrected, "recovered"]}
      agent = ExAgent.new(model: model, tools: [retrier])
      assert {:ok, %{output: "recovered", request_count: 3}} = ExAgent.run(agent, "x")
      assert_received :lookup_completed
      refute_received :lookup_completed
    end
  end

  test "tool diagnostics keep failures and corrective retries serializable" do
    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "first", args: %{}}
    private = %ExAgent.RunError{reason: :offline, partial: %{model: "private-model-marker"}}

    for reason <- [<<"choose ", 255, " B">>, [field: "choose B"], [upstream: private], [1 | 2]],
        tag <- [:error, :retry] do
      tool = Tool.new(name: "lookup", call: fn _, _ -> {tag, reason} end)
      model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}
      agent = ExAgent.new(model: model, tools: [tool])

      # A fatal cause stays in the RunError. A retry message must be UTF-8
      # text, so these diagnostics are not retries either.
      {run, status, notice} =
        case tag do
          :error ->
            assert {:error, %{reason: {:tool_execution_failed, "lookup", ^reason}, partial: run}} =
                     ExAgent.run(agent, "go")

            {run, :failed, "The tool failed."}

          :retry ->
            assert {:error,
                    %{reason: {:invalid_tool_result, "lookup", :unsupported_return}, partial: run}} =
                     ExAgent.run(agent, "go")

            {run, :unknown, "The tool did not return a confirmed result."}
        end

      assert run.request_count == 1
      assert {:ok, history} = Msg.from_json(Msg.to_json(run.messages))

      assert %Part.ToolReturn{status: ^status, content: ^notice} =
               find_part(history, Part.ToolReturn)

      refute inspect(history) =~ "private-model-marker"
    end

    tool = Tool.new(name: "lookup", call: fn _, _ -> {:retry, "choose B"} end)
    model = %ExAgent.Models.Test{script: [{:tool_calls, [call]}, "done"]}

    assert {:ok, %{output: "done", request_count: 2} = run} =
             ExAgent.run(ExAgent.new(model: model, tools: [tool]), "go")

    assert {:ok, history} = Msg.from_json(Msg.to_json(run.messages))

    assert %Part.ToolReturn{status: :validation_error, content: "choose B"} =
             find_part(history, Part.ToolReturn)
  end

  describe "dangling tool calls / replayable history (BUG 2)" do
    @valid ~s({"city":"Madrid","temp_c":22.0,"condition":"sunny"})
    @invalid ~s({"city":"Madrid","temp_c":200})

    test "a valid output call appends a ToolReturn so history is replayable" do
      model = %ExAgent.Models.Test{
        script: [{:tool_calls, [%Part.ToolCall{tool_name: "final_result", args: @valid}]}]
      }

      agent = ExAgent.new(model: model, output: WeatherReport)
      {:ok, %{messages: messages}} = ExAgent.run(agent, "w")

      assert %Part.ToolReturn{tool_name: "final_result"} = find_part(messages, Part.ToolReturn)
    end

    test "sibling function calls get stub returns when a final result is also present" do
      owner = self()

      fn_tool =
        Tool.new(
          name: "lookup",
          description: "some fn tool",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn _ ->
            send(owner, :sibling_effect)
            {:ok, "x"}
          end
        )

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls,
           [
             %Part.ToolCall{tool_name: "final_result", args: @valid, tool_call_id: "out1"},
             %Part.ToolCall{tool_name: "lookup", args: %{}, tool_call_id: "fn1"}
           ]}
        ]
      }

      agent = ExAgent.new(model: model, output: WeatherReport, tools: [fn_tool])
      assert {:ok, %{output: %WeatherReport{}, messages: messages}} = ExAgent.run(agent, "w")

      returns =
        Enum.filter(Msg.parts(messages), &match?(%Part.ToolReturn{}, &1))

      assert [
               %Part.ToolReturn{
                 tool_name: "final_result",
                 tool_call_id: "out1",
                 status: :succeeded,
                 content: "ok"
               },
               %Part.ToolReturn{tool_name: "lookup", tool_call_id: "fn1", status: :not_executed}
             ] = returns

      refute_receive :sibling_effect, 0
    end

    test "validation retries also stub sibling tool calls" do
      owner = self()

      fn_tool =
        Tool.new(
          name: "lookup",
          description: "some fn tool",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn _ ->
            send(owner, :sibling_effect)
            {:ok, "x"}
          end
        )

      assert_retry_history = fn messages, _params ->
        parts = Msg.parts(messages)

        assert Enum.any?(parts, fn
                 %Part.Retry{tool_name: "final_result", tool_call_id: "out1"} -> true
                 _ -> false
               end)

        assert Enum.any?(parts, fn
                 %Part.ToolReturn{tool_name: "lookup", tool_call_id: "fn1", status: :not_executed} ->
                   true

                 _ ->
                   false
               end)

        {:tool_calls,
         [%Part.ToolCall{tool_name: "final_result", args: @valid, tool_call_id: "out2"}]}
      end

      model = %ExAgent.Models.Test{
        script: [
          {:tool_calls,
           [
             %Part.ToolCall{tool_name: "final_result", args: @invalid, tool_call_id: "out1"},
             %Part.ToolCall{tool_name: "lookup", args: %{}, tool_call_id: "fn1"}
           ]},
          assert_retry_history
        ]
      }

      agent =
        ExAgent.new(model: model, output: WeatherReport, tools: [fn_tool], output_retries: 2)

      assert {:ok, %{output: %WeatherReport{}, request_count: 2}} = ExAgent.run(agent, "w")
      refute_receive :sibling_effect, 0
    end
  end

  describe "finish_reason edge cases (BUG 3)" do
    test ":length -> max_tokens error instead of looping" do
      truncated = fn -> Msg.new_response([], finish_reason: :length, model_name: "m") end

      model = %ExAgent.Models.Test{script: [truncated, truncated]}
      agent = ExAgent.new(model: model, output_retries: 3)

      assert {:error, %ExAgent.RunError{reason: {:incomplete_response, :length}, partial: p}} =
               ExAgent.run(agent, "x")

      assert p.request_count == 1 and p.pending_response.model_name == "m"
    end

    test ":content_filter -> error" do
      filtered = fn -> Msg.new_response([], finish_reason: :content_filter, model_name: "m") end

      model = %ExAgent.Models.Test{script: [filtered]}
      agent = ExAgent.new(model: model)

      assert {:error, %ExAgent.RunError{reason: {:incomplete_response, :content_filter}}} =
               ExAgent.run(agent, "x")
    end
  end

  describe "new_messages is the delta, not the whole history (BUG 5)" do
    test "with a prior message_history" do
      prior = [
        Msg.new_request([%Part.User{content: "earlier"}]),
        Msg.new_response([%Part.Text{content: "hi"}])
      ]

      model = %ExAgent.Models.Test{label: "ok"}
      agent = ExAgent.new(model: model)

      assert {:ok, %{messages: all, new_messages: new}} =
               ExAgent.run(agent, "again", message_history: prior)

      assert all === prior ++ new

      assert [
               %Msg.Request{parts: [%Part.User{content: "again"}]},
               %Msg.Response{parts: [%Part.Text{content: "ok"}]}
             ] = new
    end

    test "without history, new == all" do
      model = %ExAgent.Models.Test{label: "ok"}
      agent = ExAgent.new(model: model)
      {:ok, %{messages: all, new_messages: new}} = ExAgent.run(agent, "x")
      assert all == new
    end
  end

  describe "usage.details are summed across responses (BUG 6)" do
    test "details with the same key accumulate" do
      fn_tool =
        Tool.new(
          name: "t",
          description: "t",
          parameters_json_schema: %{type: "object"},
          takes_ctx: false,
          call: fn _ -> {:ok, "x"} end
        )

      r1 =
        fn ->
          Msg.new_response([%Part.ToolCall{tool_name: "t", args: %{}}],
            usage: %Usage{input_tokens: 1, output_tokens: 1, details: %{"total_tokens" => 5}},
            finish_reason: :tool_calls
          )
        end

      r2 =
        fn ->
          Msg.new_response([%Part.Text{content: "done"}],
            usage: %Usage{input_tokens: 1, output_tokens: 1, details: %{"total_tokens" => 7}},
            finish_reason: :stop
          )
        end

      model = %ExAgent.Models.Test{script: [r1, r2]}
      agent = ExAgent.new(model: model, tools: [fn_tool])

      {:ok, %{usage: usage}} = ExAgent.run(agent, "x")

      assert usage.details == %{"total_tokens" => 12}
    end
  end
end
