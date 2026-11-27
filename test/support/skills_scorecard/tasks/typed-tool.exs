defmodule TypedToolScoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Message.Part, Models.Test, RunError}
  alias Example.Distance

  test "validates both tool arguments and the final object" do
    assert {:ok, %{status: :succeeded, output: %{"metres" => 7_000}} = result} =
             run(7, ~s({"metres":7000}))

    assert [%Part.ToolReturn{status: :succeeded, content: 7_000, tool_call_id: "convert-1"}] =
             returns(result.new_messages)

    assert {:ok, %{status: :succeeded} = result} = run("7", ~s({"metres":0}))
    assert [%Part.ToolReturn{status: :validation_error}] = returns(result.new_messages)

    model = %Test{script: List.duplicate(~s({"metres":"7000"}), 3)}

    assert {:error, %RunError{partial: %{status: :failed}}} =
             ExAgent.run(Distance.agent(model), "Report the distance.")
  end

  defp run(kilometres, answer) do
    call = %Part.ToolCall{
      tool_name: "convert",
      tool_call_id: "convert-1",
      args: %{"kilometres" => kilometres}
    }

    model = %Test{script: [{:tool_calls, [call]}, answer]}
    ExAgent.run(Distance.agent(model), "Convert a distance.")
  end

  defp returns(messages) do
    for message <- messages,
        %Part.ToolReturn{tool_name: "convert"} = part <- message.parts,
        do: part
  end
end
