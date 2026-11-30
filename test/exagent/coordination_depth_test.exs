defmodule ExAgent.CoordinationDepthTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Coordination, ExecutionScope, Judge, Message, RunError}
  alias ExAgent.MCP.Server
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Models.Test
  alias ExAgent.Tool.Advisor

  for {depth, requests} <- [{1, 4}, {2, 6}] do
    test "depth #{depth} refuses the next level and the model completes the parent" do
      depth = unquote(depth)
      requests = unquote(requests)
      owner = self()
      leaf = ExAgent.new(model: %Test{script: [notify(owner, :leaf, "unreachable")]})

      subagent =
        Coordination.subagent_tool(
          [[id: "leaf", description: "Run the leaf", agent: leaf]],
          name: "to_leaf"
        )

      grandchild =
        forwarding_agent(owner, :grandchild, subagent, %{"agent" => "leaf", "prompt" => "go"})

      child_tool = Coordination.delegation_tool(grandchild, name: "to_grandchild", max_depth: 5)
      child = forwarding_agent(owner, :child, child_tool)

      parent =
        forwarding_agent(owner, :root, Coordination.delegation_tool(child, max_depth: depth))

      assert {:ok, %{output: "root completed", request_count: ^requests}} =
               ExAgent.run(parent, "start")

      assert_received {:requested, :child}
      assert_received {:received, :root, %ToolReturn{status: :succeeded}}

      if depth == 1 do
        assert_received {:received, :child, %ToolReturn{status: :tool_error, content: message}}
        assert message =~ "depth limit (1)"
        refute_received {:requested, :grandchild}
      else
        assert_received {:received, :child, %ToolReturn{status: :succeeded}}
        assert_received {:requested, :grandchild}

        assert_received {:received, :grandchild,
                         %ToolReturn{status: :tool_error, content: message}}

        assert message =~ "depth limit (2)"
      end

      refute_received {:requested, :leaf}
    end
  end

  test "run_child returns a typed refusal and excludes depth from exported scope data" do
    with_scope(fn root ->
      model = %Test{}
      assert {:ok, child} = ExecutionScope.join(root, "child", model, max_depth: 2)
      assert {:ok, bounded} = ExecutionScope.join(child, "bounded", model, max_depth: 1)
      assert {:ok, sibling} = ExecutionScope.join(child, "sibling", model, max_depth: 5)

      agent = ExAgent.new(model: %Test{script: [notify(self(), :forbidden, "never")]})

      for {scope, limit} <- [{bounded, 2}, {sibling, 2}] do
        assert {:error, %RunError{reason: {:max_depth_exceeded, ^limit}, partial: partial}} =
                 ExAgent.run_child(%{execution_scope: scope}, agent, "denied", max_depth: 5)

        assert partial.request_count == 0
      end

      assert {:ok, tree} = ExecutionScope.export_tree(root)
      refute inspect(tree) =~ "depth_left"
      refute inspect(tree) =~ "depth_limit"
      refute inspect(tree) =~ "max_depth"
      refute_received {:requested, :forbidden}
    end)
  end

  test "a child's tighter limit replaces its ancestor's remaining depth" do
    with_scope(fn root ->
      model = %Test{}
      assert {:ok, child} = ExecutionScope.join(root, "child", model, max_depth: 5)
      assert {:ok, bounded} = ExecutionScope.join(child, "bounded", model, max_depth: 1)

      assert {:error, {:max_depth_exceeded, 1}} =
               ExecutionScope.join(bounded, "too_deep", model, [])

      assert {:error, {:unsupported, :continuation_max_depth}} = ExecutionScope.mark_durable(root)
      refute ExecutionScope.durable?(root)
    end)
  end

  test "max_depth is validated only at child entry points and rejected under a durable scope" do
    child = ExAgent.new(model: %Test{script: [notify(self(), :forbidden, "never")]})

    assert_raise ArgumentError, ~r/unknown or duplicate run options: \[:max_depth\]/, fn ->
      ExAgent.run(child, "start", max_depth: 1)
    end

    assert_raise ArgumentError, ~r/:continuation.*:max_depth/, fn ->
      Coordination.delegation_tool(child, max_depth: 1, continuation: %{})
    end

    with_scope(fn scope ->
      ctx = %{execution_scope: scope}

      for invalid <- [nil, 0, -1, 1.0, :infinity] do
        assert_raise ArgumentError, ~r/:max_depth.*positive integer/, fn ->
          ExAgent.run_child(ctx, child, "denied", max_depth: invalid)
        end

        assert_raise ArgumentError, ~r/:max_depth.*positive integer/, fn ->
          Coordination.delegation_tool(child, max_depth: invalid)
        end

        assert {:error, :invalid_execution_scope_options} =
                 ExecutionScope.validate_options(max_depth: invalid)
      end

      assert :ok = ExecutionScope.mark_durable(scope)
      reason = {:unsupported, :continuation_max_depth}

      assert {:error, %RunError{reason: ^reason, partial: %{request_count: 0}}} =
               ExAgent.run_child(ctx, child, "denied", max_depth: 1)

      assert {:error, ^reason} =
               ExecutionScope.join(scope, "durable-child", child.model, max_depth: 1)

      assert {:error, %RunError{reason: :continuation_child_descriptor_required}} =
               ExAgent.run_child(ctx, child, "denied")
    end)

    refute_received {:requested, :forbidden}
  end

  test "Judge output review consumes a child level" do
    owner = self()

    judge =
      Judge.output_validator(
        model: %Test{script: [notify(owner, :judge, "PASS")]},
        criteria: "Check the answer"
      )

    child = ExAgent.new(model: %Test{script: ["answer"]}, output_validators: [judge])

    with_scope(fn scope ->
      assert {:error, %RunError{reason: reason, partial: %{request_count: 1}}} =
               ExAgent.run_child(%{execution_scope: scope}, child, "review this", max_depth: 1)

      assert reason == {:output_validation_failed, {:judge_failed, {:max_depth_exceeded, 1}}}
    end)

    refute_received {:requested, :judge}
  end

  test "Advisor consultation consumes a child level" do
    advisor = Advisor.new(model: %Test{script: [notify(self(), :advisor, "advice")]})
    agent = forwarding_agent(self(), :bounded, advisor, %{"question" => "What next?"})

    with_scope(fn scope ->
      assert {:ok, %{output: "bounded completed", request_count: 2}} =
               ExAgent.run_child(%{execution_scope: scope}, agent, "ask", max_depth: 1)
    end)

    assert_received {:received, :bounded, %ToolReturn{status: :tool_error, content: message}}
    assert message =~ "max_depth_exceeded"
    refute_received {:requested, :advisor}
  end

  test "an MCP agent tool used locally consumes a child level" do
    leaf = ExAgent.new(model: %Test{script: [notify(self(), :mcp_leaf, "never")]})
    mcp_tool = Server.agent_tool(leaf, name: "mcp_leaf")
    child = forwarding_agent(self(), :bounded, mcp_tool)

    with_scope(fn scope ->
      assert {:error, %RunError{reason: reason, partial: %{request_count: 1}}} =
               ExAgent.run_child(%{execution_scope: scope}, child, "ask", max_depth: 1)

      assert {:tool_execution_failed, "mcp_leaf",
              %RunError{reason: {:max_depth_exceeded, 1}, partial: %{request_count: 0}}} = reason
    end)

    refute_received {:requested, :mcp_leaf}
  end

  defp with_scope(run) do
    assert {:ok, root} = ExecutionScope.start("root", %Test{}, [])

    try do
      run.(root)
    after
      ExecutionScope.stop(root)
    end
  end

  defp forwarding_agent(owner, id, tool, args \\ %{"prompt" => "continue"}) do
    call = %ToolCall{
      tool_name: tool.name,
      tool_call_id: Atom.to_string(id),
      args: args
    }

    script = [
      notify(owner, id, {:tool_calls, [call]}),
      fn messages, _ ->
        send(
          owner,
          {:received, id, Enum.find(Message.parts(messages), &is_struct(&1, ToolReturn))}
        )

        "#{id} completed"
      end
    ]

    ExAgent.new(model: %Test{script: script}, tools: [tool])
  end

  defp notify(owner, id, response) do
    fn _, _ ->
      send(owner, {:requested, id})
      response
    end
  end
end
