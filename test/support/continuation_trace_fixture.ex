defmodule ExAgent.Test.ContinuationTraceFixture do
  @moduledoc false

  import ExUnit.Assertions
  alias ExAgent.{Continuation, Permissions, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: TestModel

  def agent(owner, pauses \\ 1) do
    tool =
      Tool.new(
        name: "record",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object"},
        call: fn _ ->
          send(owner, :trace_fixture_effect)
          {:ok, "saved"}
        end
      )

    script =
      Enum.map(1..pauses, fn n ->
        {:tool_calls, [%ToolCall{tool_name: tool.name, tool_call_id: "call-#{n}", args: %{}}]}
      end)

    {ExAgent.new(
       model: %TestModel{script: script ++ ["complete"]},
       name: "durable",
       tools: [tool]
     ), tool}
  end

  def config(store, durability \\ :ephemeral) do
    %{
      store: store,
      id: "trace-run",
      durability: durability,
      lease_ms: 60_000,
      expires_at: nil,
      definition: ref("agent"),
      policy: ref("policy"),
      model_ref: ref("test"),
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }
  end

  def ask, do: Permissions.new!(default: :ask)
  def ref(id), do: %{"id" => id, "version" => "1"}

  def approve(config, tool) do
    assert {:ok, [approval]} = Continuation.pending(config.store, config.id)

    assert {:ok, %{continuation: reference}} =
             Continuation.decide(config.store, approval, :approve,
               tool: tool,
               actor: "reviewer",
               authorize: fn actor, _, _ -> {:ok, actor} end
             )

    reference
  end
end
