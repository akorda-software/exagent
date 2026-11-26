defmodule ExAgent.WorkflowToolBatchTest do
  use ExUnit.Case, async: true

  alias ExAgent.{RunError, Store, Tool}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Models.Test

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "tool-batches")

    %{
      config: %{
        store: store,
        id: "tools",
        policy: ref("root"),
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 60_000
      }
    }
  end

  for module <- [Composition, Flow] do
    test "#{inspect(module)} settles ten calls with two tool slots", %{config: config} do
      step = leaf(self())
      {module, definition} = workflow(unquote(module), step)

      run =
        Task.async(fn ->
          module.run(definition, "go",
            continuation: config,
            step_options: %{step.id => [max_concurrent_tools: 2]}
          )
        end)

      assert_receive {:tool, id, first}, 5_000
      assert_receive {:tool, ^id, second}, 5_000
      allow_tools([first, second])

      assert {:ok, %{steps: [branch], tool_calls: 10, request_count: 2}} =
               Task.await(run, :infinity)

      assert_returns(branch, 10, "ok")
    end
  end

  test "a map template budgets five calls in each of two concurrent leaves", %{config: config} do
    escaped = String.duplicate("\\u0001\"\n", 12)
    step = leaf(self(), 5, escaped)
    flow = Flow.new(id: "tools", version: "1", kind: :map, template: step, max_concurrency: 2)
    input = [%{id: "one", input: "go"}, %{id: "two", input: "go too"}]

    run =
      Task.async(fn ->
        Flow.run(flow, input,
          continuation: config,
          step_options: %{step.id => [max_concurrent_tools: 2]}
        )
      end)

    blocked =
      for _ <- 1..4 do
        assert_receive {:tool, id, pid}, 5_000
        {id, pid}
      end

    assert Enum.frequencies_by(blocked, &elem(&1, 0)) |> Map.values() == [2, 2]
    allow_tools(Enum.map(blocked, &elem(&1, 1)))

    assert {:ok, %{steps: [one, two], tool_calls: 10, request_count: 4}} =
             Task.await(run, :infinity)

    assert [one.id, two.id] == ["one", "two"]
    assert_returns(one, 5, escaped)
    assert_returns(two, 5, escaped)
  end

  test "a tight checkpoint cap rejects the batch before dispatch and names the settings", %{
    config: config
  } do
    step = leaf(self())
    {module, definition} = workflow(Composition, step)
    config = Map.put(config, :max_checkpoint_bytes, 2 * 1024 * 1024)
    limit = config.max_checkpoint_bytes

    assert {:error,
            %RunError{reason: {:workflow_tool_batch_checkpoint_limit, bytes, ^limit}} = error} =
             module.run(definition, "go", continuation: config)

    assert bytes > limit
    assert Exception.message(error) =~ "continuation.max_checkpoint_bytes"
    assert Exception.message(error) =~ "max_payload_bytes"
    refute_received {:tool, _, _}
  end

  defp workflow(Composition, step),
    do: {Composition, Composition.new(id: "tools", version: "1", kind: :sequence, steps: [step])}

  defp workflow(Flow, step),
    do: {Flow, Flow.new(id: "tools", version: "1", kind: :parallel, steps: [step])}

  defp leaf(owner, count \\ 10, content \\ "ok") do
    calls =
      for n <- 1..count do
        %ToolCall{tool_name: "work", tool_call_id: "call-#{n}", args: %{"n" => n}}
      end

    tool =
      Tool.new(
        name: "work",
        parameters_json_schema: %{"type" => "object"},
        call: fn ctx, %{"n" => n} ->
          send(owner, {:tool, ctx.run_id, self()})
          if n in [1, 2], do: receive(do: (:release -> :ok))
          content
        end
      )

    %{
      id: "leaf",
      agent: ExAgent.new(model: %Test{script: [{:tool_calls, calls}, "done"]}, tools: [tool]),
      definition: ref("worker"),
      policy: ref("leaf-policy"),
      model_ref: ref("test"),
      output_ref: ref("text"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp allow_tools(pids), do: Enum.each(pids, &send(&1, :release))
  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp assert_returns(branch, count, content) do
    assert %{status: :succeeded, output: "done"} = branch
    returns = for %ToolReturn{} = part <- Message.parts(branch.messages), do: part
    assert Enum.map(returns, & &1.tool_call_id) == Enum.map(1..count, &"call-#{&1}")
    assert Enum.all?(returns, &match?(%ToolReturn{status: :succeeded, content: ^content}, &1))
  end
end
