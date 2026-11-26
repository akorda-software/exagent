defmodule ExAgent.ToolEffectTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Sandbox, Tool}
  alias ExAgent.MCP.Protocol
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: TestModel

  test "tool context carries the call reference and stable key from its first dispatch" do
    owner = self()

    tool =
      Tool.new(
        name: "inspect_key",
        call: fn ctx, _ ->
          send(owner, {:identity, ctx.call_ref, ctx.idempotency_key})
          "checked"
        end
      )

    call = %ToolCall{tool_name: tool.name, tool_call_id: "reused", args: %{}}
    model = %TestModel{script: [{:tool_calls, [call]}, {:tool_calls, [call]}, "done"]}
    agent = ExAgent.new(model: model, tools: [tool])

    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "inspect")
    [first, second] = assert_first_keys()

    events = Enum.to_list(ExAgent.run_stream(agent, "inspect"))
    assert {:result, %{output: "done"}} = List.last(events)
    [third, fourth] = assert_first_keys()
    refute third in [first, second]
    refute fourth in [first, second]
  end

  test "tools default to write and validate effect and query options" do
    assert %{effect: :write, reconcile: nil} = Tool.new(name: "ordinary")
    assert %{effect: :read} = Tool.new(name: "query", effect: :read)
    deferred_lookup = fn _key, _meta -> :unknown end

    assert %{effect: :write, reconcile: ^deferred_lookup} =
             Tool.new(name: "deferred_write", reconcile: deferred_lookup)

    assert_raise ArgumentError, ~r/effect/, fn ->
      Tool.new(name: "invalid", effect: :idempotent)
    end

    for opts <- [
          [reconcile: :query],
          [reconcile: fn _, _, _ -> :unknown end],
          [effect: :read, reconcile: fn _ -> :unknown end],
          [effect: :read, reconcile: deferred_lookup],
          [takes_ctx: false, reconcile: fn _ -> :unknown end]
        ] do
      assert_raise ArgumentError, ~r/reconcile/, fn -> Tool.new([name: "invalid"] ++ opts) end
    end
  end

  test "MCP derives an effect using only a literal read-only hint" do
    for {annotations, expected} <- [
          {nil, :write},
          {[], :write},
          {%{"readOnlyHint" => "true"}, :write},
          {%{"idempotentHint" => true, "destructiveHint" => false}, :write},
          {%{"readOnlyHint" => false, "idempotentHint" => true}, :write},
          {%{"readOnlyHint" => true}, :read},
          {%{"readOnlyHint" => true, "destructiveHint" => true}, :read}
        ] do
      spec = %{"name" => "remote", "annotations" => annotations}
      assert %{effect: ^expected, reconcile: nil} = Protocol.to_tool(spec, fn _, _ -> :ok end)
    end
  end

  test "Sandbox classifies result queries as reads and execution as a write" do
    sandbox =
      Sandbox.new(
        backend: {Sandbox.Memory, self()},
        scope: "effect-test",
        identity: %{"id" => "sandbox", "version" => "1"}
      )

    model = %TestModel{profile: %ExAgent.ModelProfile{supports_image_tool_results: true}}

    effects =
      sandbox
      |> Sandbox.tools(model: model, jobs: self())
      |> Map.new(&{&1.name, &1.effect})

    assert effects == %{
             "sandbox_execute" => :write,
             "sandbox_start" => :write,
             "sandbox_read" => :read,
             "sandbox_capture" => :read
           }
  end

  defp assert_first_keys do
    assert_receive {:identity, first, first_key} when is_binary(first)
    assert_receive {:identity, second, second_key} when is_binary(second)
    assert first == first_key
    assert second == second_key
    refute first == second
    [first, second]
  end
end
