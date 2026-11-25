defmodule ExAgent.ToolResultRestoreTest do
  use ExUnit.Case, async: false
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.{Message, Permissions, SequenceApprovalFixture, Store, Tool}
  alias ExAgent.Message.Part
  alias ExAgent.Tool.OutputLimit
  alias ExAgent.Tool.ResultStore.ETS

  setup do
    start_supervised!({Store.ETS, table: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "offload")}
  end

  for {module, version} <- [{ExAgent, 3}, {Composition, 10}, {Flow, 11}] do
    @tag engine: module, frame: version
    test "Frame#{version} preserves the reference across resume with empty storage", %{
      engine: engine,
      frame: frame,
      store: store
    } do
      cache = start_supervised!(ETS)
      {definition, opts} = definition(engine, cache, store)
      assert {:ok, %{status: :paused}} = engine.run(definition, "go", opts)
      assert_received :source_call
      assert_received {:reference, ref, part}
      assert {:ok, record} = Store.load_record(store, :agent, "run")
      journal = Jason.encode!(record)
      assert record["execution"]["progress"]["runtime"]["frame_version"] == frame
      assert journal =~ ref
      refute journal =~ "ONLY_IN_THE_STORE"

      [evidence] =
        for {_, effect} <- record["execution"]["effects"],
            effect["intent"]["kind"] == "tool",
            effect["outcome"]["status"] == "succeeded",
            do: effect["outcome"]["data"]

      assert {:ok, hash} = ExAgent.Continuation.Outcome.hash(part)
      assert %{"phase" => "final", "raw_hash" => ^hash, "result_hash" => ^hash} = evidence
      [approval] = Map.keys(record["execution"]["progress"]["approvals"])
      assert {:ok, %{record: approved}} = SequenceApprovalFixture.decide(store, record, approval)

      stop_supervised!(ETS)
      fresh = start_supervised!(ETS)
      {restored, opts} = definition(engine, fresh, store)

      assert {:ok, %{status: :succeeded}} =
               engine.resume(restored, SequenceApprovalFixture.reference(approved), opts)

      assert_received {:answer, :tool_error, "Result expired." <> _}
      refute_received :source_call
    end
  end

  defp definition(engine, cache, store) do
    owner = self()

    source =
      Tool.new(
        name: "logs",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :source_call)
          pad = String.duplicate("1234", 200)
          pad <> "ONLY_IN_THE_STORE" <> pad
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls, [%Part.ToolCall{tool_name: "logs", tool_call_id: "source", args: %{}}]},
        fn messages, _ ->
          %Part.ToolReturn{content: preview} = part = List.last(Message.parts(messages))
          ref = OutputLimit.reference(preview)
          send(owner, {:reference, ref, part})

          {:tool_calls,
           [%Part.ToolCall{tool_name: "read_result", tool_call_id: "read", args: %{"ref" => ref}}]}
        end,
        fn messages, _ ->
          %Part.ToolReturn{status: status, content: text} = List.last(Message.parts(messages))
          send(owner, {:answer, status, text})
          "done"
        end
      ]
    }

    agent =
      ExAgent.new(
        model: model,
        tools: [source],
        capabilities: [OutputLimit.new(max_bytes: 256, offload: {ETS, cache})]
      )

    permissions = Permissions.new!(rules: [{"read_result", :ask}])
    policy = %{"id" => "policy", "version" => "1"}

    config = %{
      store: store,
      id: "run",
      policy: policy,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000
    }

    codec = %{
      dump: fn m -> {:ok, %{"index" => m.index}} end,
      load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
    }

    definition = %{"id" => "leaf", "version" => "1"}
    model_ref = %{"id" => "test", "version" => "1"}

    if engine == ExAgent do
      config =
        Map.merge(config, %{definition: definition, model_ref: model_ref, model_codec: codec})

      {agent, [continuation: config, permissions: permissions]}
    else
      step = %{
        id: "A",
        agent: agent,
        definition: definition,
        policy: policy,
        model_ref: model_ref,
        output_ref: %{"id" => "output", "version" => "1"},
        model_codec: codec
      }

      kind = if engine == Flow, do: :parallel, else: :sequence

      {engine.new(kind: kind, id: "workflow", version: "1", steps: [step]),
       [continuation: config, step_options: %{"A" => [permissions: permissions]}]}
    end
  end
end
