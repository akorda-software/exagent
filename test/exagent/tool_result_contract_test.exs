defmodule ExAgent.ToolResultContractTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Message, ModelRetry, RunError, Server, Tool}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test

  @unconfirmed "The tool did not return a confirmed result."

  defp call(id), do: %Part.ToolCall{tool_name: "lookup", tool_call_id: id, args: %{}}

  defp returns(messages),
    do: messages |> Message.parts() |> Enum.filter(&match?(%Part.ToolReturn{}, &1))

  defp tool(result, opts \\ []) do
    Tool.new([name: "lookup", takes_ctx: false, call: fn _ -> result end] ++ opts)
  end

  test "a tool error reaches the model, keeps the run going and spends no retries" do
    owner = self()
    usage = %Usage{input_tokens: 4, output_tokens: 1}

    model = %Test{
      script: [
        {:tool_calls, [call("a")]},
        {:tool_calls, [call("b")]},
        fn messages, _ ->
          send(owner, {:seen, returns(messages)})
          "done"
        end
      ]
    }

    agent = ExAgent.new(model: model, tools: [tool({:tool_error, "nope", usage}, max_retries: 0)])
    assert {:ok, %{output: "done"} = result} = ExAgent.run(agent, "go")

    assert_receive {:seen,
                    [
                      %Part.ToolReturn{status: :tool_error, content: "nope"},
                      %Part.ToolReturn{status: :tool_error, content: "nope"}
                    ]}

    assert Enum.all?(returns(result.messages), &(&1.usage == usage))
  end

  test "an invalid tool error still counts the usage the tool reported" do
    usage = %Usage{input_tokens: 500, output_tokens: 100}
    model = %Test{script: [{:tool_calls, [call("a")]}, "unreachable"]}
    agent = ExAgent.new(model: model, tools: [tool({:tool_error, <<255>>, usage})])

    assert {:error,
            %RunError{
              reason: {:invalid_tool_result, "lookup", :unsupported_return},
              partial: %{usage: %Usage{input_tokens: total}, messages: messages}
            }} = ExAgent.run(agent, "go")

    assert total >= 500
    assert [%Part.ToolReturn{status: :unknown, usage: ^usage}] = returns(messages)
  end

  test "shapes outside the closed result contract fail instead of succeeding" do
    for result <- [
          {:ok, 1, 2},
          {:error, 1, 2},
          :error,
          %ModelRetry{message: "x"},
          {:error, %ModelRetry{message: "x"}},
          {:retry, :x},
          {:tool_error, <<255>>}
        ] do
      model = %Test{script: [{:tool_calls, [call("a")]}, "unreachable"]}

      assert {:error,
              %RunError{
                reason: {:invalid_tool_result, "lookup", :unsupported_return},
                partial: partial
              }} = ExAgent.run(ExAgent.new(model: model, tools: [tool(result)]), "go")

      assert [%Part.ToolReturn{status: :unknown, content: @unconfirmed}] =
               returns(partial.messages)

      assert partial.request_count == 1
    end

    for value <- ["x", %{}] do
      model = %Test{script: [{:tool_calls, [call("a")]}, "done"]}
      assert {:ok, result} = ExAgent.run(ExAgent.new(model: model, tools: [tool(value)]), "go")
      assert [%Part.ToolReturn{status: :succeeded, content: ^value}] = returns(result.messages)
    end
  end

  test "a fatal cause stays in the RunError, out of history and the next turn" do
    owner = self()
    secret = {:error, %{token: "s3cr3t"}}

    model = %Test{
      script: [
        {:tool_calls, [call("a")]},
        fn messages, _ ->
          send(owner, {:next_turn, messages})
          "fine"
        end
      ]
    }

    {:ok, server} = Server.start_link(agent: ExAgent.new(model: model, tools: [tool(secret)]))

    assert {:error,
            %RunError{reason: {:tool_execution_failed, "lookup", %{token: "s3cr3t"}}, partial: p}} =
             Server.chat(server, "go")

    assert [%Part.ToolReturn{status: :failed, content: "The tool failed."}] = returns(p.messages)
    refute inspect(Message.to_json(p.messages)) =~ "s3cr3t"

    assert {:ok, %{output: "fine"}} = Server.chat(server, "again")
    assert_receive {:next_turn, messages}
    assert [%Part.ToolReturn{status: :failed}] = returns(messages)
    refute inspect(messages) =~ "s3cr3t"
  end
end
