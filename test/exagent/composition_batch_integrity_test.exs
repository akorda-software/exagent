defmodule ExAgent.CompositionBatchIntegrityTest do
  use ExUnit.Case, async: true
  alias ExAgent.Message
  alias ExAgent.Continuation.Outcome

  test "usage evidence limitation: history and outcome hashes do not encode tool usage" do
    part = %Message.Part.ToolReturn{
      tool_name: "effect",
      tool_call_id: "same",
      content: "done",
      status: :succeeded
    }

    used = %{part | usage: %Message.Usage{input_tokens: 7, output_tokens: 11}}
    assert Outcome.encode(part) == Outcome.encode(used)
    assert Outcome.new(part, "final") == Outcome.new(used, "final")
    assert {:ok, [%Message.Request{parts: [decoded]}]} = Message.from_json(Outcome.encode(used))
    assert decoded.usage == nil
  end
end
