defmodule ExAgent.Scenarios.StoreAndArgsSafetyTest do
  @moduledoc """
  Regression tests for:
    * checkpoint / rehydrate failures are now LOGGED (not silently swallowed),
      so a broken store doesn't invisibly disable all persistence.
    * `Part.ToolCall.args_as_map/1` has a catch-all so a non-conforming args
      value yields {:error, _} instead of FunctionClauseError.
  """

  use ExUnit.Case, async: true

  alias ExAgent.Message.Part
  alias ExAgent.Models.Test
  alias ExAgent.{Server, Store}

  import ExUnit.CaptureLog

  describe "checkpoint failure is logged, not silent" do
    @tag :capture_log
    test "losing the Store logs a warning and keeps the server running" do
      id = "ckpt-log-#{:erlang.unique_integer([:positive])}"
      start_supervised!({Store.ETS, name: __MODULE__})

      logs =
        capture_log(fn ->
          {:ok, server} =
            Server.start_link(
              agent: ExAgent.new(model: %Test{label: "ok"}, instructions: "be brief"),
              agent_id: id,
              store: {Store.ETS, __MODULE__}
            )

          stop_supervised!({Store.ETS, __MODULE__})
          assert {:error, %ExAgent.CheckpointError{result: {:ok, _}}} = Server.chat(server, "go")
          # The server is still alive and usable.
          assert {:ok, %{status: :idle}} = Server.health(server)

          GenServer.stop(server)
        end)

      assert logs =~ "checkpoint failed"
    end
  end

  describe "args_as_map catch-all" do
    test "an integer args value returns {:error, _} instead of raising" do
      assert {:error, {:unsupported_args_type, 42}} =
               Part.ToolCall.args_as_map(%Part.ToolCall{
                 tool_name: "f",
                 args: 42,
                 tool_call_id: "i"
               })
    end

    test "a list args value returns {:error, _}" do
      assert {:error, {:unsupported_args_type, [1, 2]}} =
               Part.ToolCall.args_as_map(%Part.ToolCall{
                 tool_name: "f",
                 args: [1, 2],
                 tool_call_id: "i"
               })
    end
  end

  test "raw tool arguments reject duplicate JSON object names" do
    call = %Part.ToolCall{tool_name: "effect"}

    for args <- [
          ~s({"value":1,"value":2}),
          ~s({"items":[{"value":1,"value":2}]}),
          ~S({"value":1,"\u0076alue":2})
        ] do
      assert {:error,
              [%{path: "", keyword: "uniqueKeys", message: "JSON objects must have unique keys"}]} =
               Part.ToolCall.args_as_map(%{call | args: args})
    end

    assert {:ok, %{"items" => [%{"value" => 1}, %{"value" => 2}]}} =
             Part.ToolCall.args_as_map(%{call | args: ~s({"items":[{"value":1},{"value":2}]})})

    assert {:ok, %{"é" => 1, "e\u0301" => 2}} =
             Part.ToolCall.args_as_map(%{call | args: ~S({"é":1,"e\u0301":2})})

    assert {:error, {:not_an_object, [%{"value" => 1}]}} =
             Part.ToolCall.args_as_map(%{call | args: ~s([{"value":1}])})

    assert {:error, %Jason.DecodeError{}} = Part.ToolCall.args_as_map(%{call | args: "{"})
  end
end
