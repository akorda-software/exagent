defmodule ExAgent.ToolEvidenceProducerTest do
  use ExUnit.Case, async: false
  alias ExAgent.{ExecutionScope, Message}
  alias ExAgent.Continuation.ToolEvidence

  test "legacy nil-details feedback and bounded Frame10 validation diagnostics" do
    call = %Message.Part.ToolCall{tool_name: "tool", tool_call_id: "call", args: %{}}
    legacy = ToolEvidence.error(:invalid)
    assert {:ok, raw} = ToolEvidence.host_raw10("args_validation_error", call, legacy)
    {:ok, [request]} = Message.from_json(raw["result"])
    assert hd(request.parts).content == legacy["message"]

    errors =
      for i <- 1..60, do: %{path: "/#{i}", keyword: "type", message: String.duplicate("x", 80)}

    bounded = ToolEvidence.rejection_error("args_validation_error", errors)
    assert bounded == ToolEvidence.rejection_error("args_validation_error", errors)
    assert byte_size(Jason.encode!(bounded)) <= 4096
    retained = bounded["details"]["errors"]
    assert bounded["details"]["truncated"] == 60 - length(retained)
    assert length(retained) in 1..59

    assert Enum.map(retained, & &1["path"]) ==
             Enum.map(Enum.take(errors, length(retained)), & &1.path)
  end

  test "Scope input receipts are idempotent for nil/rejected/contributed and conflicting input never replaces an operation" do
    owner = self()

    {:ok, root} =
      ExecutionScope.start_structural("root",
        estimate_cost: fn _, _ ->
          send(owner, :external_reprice)
          17
        end
      )

    {:ok, leaf} = ExecutionScope.join(root, "leaf", %ExAgent.Models.Test{}, [])

    try do
      :ok = ExecutionScope.admit_request(leaf, "request", %ExAgent.Models.Test{})
      :ok = ExecutionScope.admit_tools(leaf, "request", 3)

      for {id, usage} <- [
            {"nil", nil},
            {"bad", %Message.Usage{input_tokens: -1, output_tokens: nil}},
            {"ok", %Message.Usage{input_tokens: 2, output_tokens: 3}}
          ] do
        key = {"request", id}
        first = ExecutionScope.observe_tool(leaf, key, usage)
        assert {:ok, _, _} = first
        assert ^first = ExecutionScope.observe_tool(leaf, key, usage)

        assert {:error, :tool_accounting_conflict} =
                 ExecutionScope.observe_tool(leaf, key, %Message.Usage{
                   input_tokens: 9,
                   output_tokens: 9
                 })
      end

      assert {:ok, tree} = ExecutionScope.export_tree(root)
      assert [op] = Enum.filter(tree["operations"], &match?(["tool", _, _], &1["id"]))
      assert op["usage"]["input_tokens"] == 2
      assert {:ok, %{usage_status: :partial}} = ExecutionScope.snapshot(leaf)
      assert {:ok, %{usage_status: :partial}} = ExecutionScope.snapshot(root)
      refute_receive :external_reprice
    after
      ExecutionScope.stop(root)
    end
  end

  test "portable controls enforce exact fields and codec bounds without serializing live errors" do
    valid = ToolEvidence.reservation_error()
    assert byte_size(Jason.encode!(valid)) == 4096
    assert ToolEvidence.error?(valid)

    refute ToolEvidence.error?(
             put_in(valid, ["details", "reservation"], valid["details"]["reservation"] <> "x")
           )

    refute ToolEvidence.error?(%{valid | "message" => String.duplicate("x", 513)})
    refute ToolEvidence.error?(Map.put(valid, "exception", "private"))
    refute ToolEvidence.error?(Map.delete(valid, "omitted"))
    refute ToolEvidence.error?(%{valid | "code" => "new_unsupported_code"})

    safe =
      ToolEvidence.error({:capability_failed, __MODULE__, :before_tool_call, fn -> :private end})

    assert ToolEvidence.error?(safe)
    assert safe["code"] == "tool_hook_failed"
    assert safe["details"] == nil
  end

  test "tool accounting retains the operation's qualified estimate at every ancestor" do
    {:ok, root} = ExecutionScope.start_structural("media-root", [])
    {:ok, leaf} = ExecutionScope.join(root, "media-leaf", %ExAgent.Models.Test{}, [])

    try do
      usage =
        ExAgent.Message.Usage.with_cost(
          %Message.Usage{input_tokens: nil, output_tokens: nil},
          2.5,
          "req_llm"
        )

      assert {:ok, observation, :ok} =
               ExecutionScope.observe_tool(leaf, {"request", "media"}, usage)

      assert observation["application"]["ancestors"] == %{
               "media-root" => observation["usage"],
               "media-leaf" => observation["usage"]
             }

      # Price coverage is independent of token coverage (UsageCoverage): a known
      # estimate with no reported counters keeps usage unknown and cost known.
      assert {:ok, %{cost_cents: 2.5, cost_status: :known, usage_status: :unknown}} =
               ExecutionScope.snapshot(root)
    after
      ExecutionScope.stop(root)
    end
  end
end
