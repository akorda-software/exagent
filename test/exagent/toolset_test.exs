defmodule ExAgent.ToolsetTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Tool, Toolset, Permissions}
  alias ExAgent.Message.Part

  test "ordered selection and simultaneous rename use current names and retain review" do
    tools = Enum.map(["a", "b", "c"], &Tool.new(name: &1))

    result =
      tools
      |> Toolset.filter({:except, ["b"]})
      |> Toolset.require_approval(["a"])
      |> Toolset.rename(%{"a" => "c", "c" => "a"})
      |> Toolset.prefix("X")

    assert [
             %Tool{name: "Xc", requires_approval: true},
             %Tool{name: "Xa", requires_approval: false}
           ] = result

    assert Toolset.filter(result, & &1.requires_approval) == Toolset.filter(result, ["Xc"])
    assert Enum.all?(Toolset.require_approval(result, {:except, ["Xc"]}), & &1.requires_approval)
  end

  test "invalid tool controls, selectors, produced names and aliases fail during construction" do
    tools = Enum.map(["a", "b"], &Tool.new(name: &1))
    assert_raise ArgumentError, ~r/requires_approval: true/, fn -> Tool.new(kind: :unapproved) end
    assert_raise ArgumentError, fn -> Tool.new(requires_approval: nil) end

    for op <- [
          &Toolset.rename(&1, %{"typo" => "new"}),
          &Toolset.filter(&1, {:except, ["typo"]}),
          &Toolset.require_approval(&1, ["typo"])
        ] do
      assert_raise ArgumentError, ~r/typo/, fn -> op.(tools) end
    end

    for name <- ["b", "final_result", "final_result_x", "9bad", "a\n", String.duplicate("x", 65)] do
      assert_raise ArgumentError, fn -> Toolset.rename(tools, %{"a" => name}) end
    end

    assert_raise ArgumentError, fn -> Toolset.prefix([], "x.") end
    # The whole output-tool prefix is reserved, as in ExAgent.new/1.
    assert_raise ArgumentError, ~r/final_result/, fn -> Toolset.prefix(tools, "final_result_") end
    assert_raise ArgumentError, fn -> Toolset.filter([Tool.new(name: "final_resultx")], []) end

    assert_raise ArgumentError, fn ->
      Toolset.filter([Tool.new(name: "out", kind: :output)], [])
    end

    invalid_binding = %{Tool.new(name: "a") | execution_binding: %{}}
    assert_raise ArgumentError, fn -> Toolset.prefix([invalid_binding], "x") end
  end

  test "a renamed tool needs a positive review and deny takes precedence over its callback" do
    owner = self()

    tools =
      [
        Tool.new(
          name: "delete",
          takes_ctx: false,
          call: fn _ ->
            send(owner, :executed)
            "done"
          end
        )
      ]
      |> Toolset.require_approval()
      |> Toolset.prefix("gh_")

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls, [%Part.ToolCall{tool_name: "gh_delete", tool_call_id: "one", args: %{}}]},
        "end"
      ]
    }

    agent = ExAgent.new(model: model, tools: tools)

    approve = fn %{tool_name: "gh_delete"} ->
      send(owner, :reviewed)
      :approve
    end

    allow = Permissions.new!(rules: [{"*", :allow}])

    for opts <- [
          [],
          [permissions: allow],
          [permissions: Permissions.new!(rules: [{"gh_*", :deny}]), approve: approve]
        ] do
      assert {:ok, result} = ExAgent.run(agent, "go", opts)

      assert Enum.any?(result.messages, fn msg ->
               Enum.any?(msg.parts, &match?(%Part.ToolReturn{status: :denied}, &1))
             end)

      refute_received :executed
      refute_received :reviewed
    end

    assert {:ok, _} = ExAgent.run(agent, "go", approve: approve)
    assert_received :reviewed
    assert_received :executed
  end
end
