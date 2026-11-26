defmodule ExAgent.DurableUnknownToolTest do
  # K8: an unoffered tool name gets one correction in Frame10/11, as in a run.
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Continuation.{Record, ToolEvidence}
  alias ExAgent.{Continuation, Permissions, RunError, Store, Tool}
  alias ExAgent.Message.Part

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "unknown-tool")

    %{
      store: store,
      config: %{
        store: store,
        id: "flow",
        policy: ref("policy"),
        durability: :ephemeral,
        expires_at: nil,
        lease_ms: 600_000
      }
    }
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}

  defp call(name, id), do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: %{}}

  defp effect(owner) do
    Tool.new(
      name: "effect",
      takes_ctx: false,
      parameters_json_schema: %{"type" => "object"},
      call: fn _ ->
        send(owner, :effect)
        {:ok, "saved"}
      end
    )
  end

  defp definition(module, script, tools) do
    step = %{
      id: "A",
      agent: ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: tools),
      definition: ref("A"),
      policy: ref("policy"),
      model_ref: ref("model"),
      output_ref: ref("output"),
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, d -> {:ok, %{m | index: d["index"]}} end
      }
    }

    kind = if module == Flow, do: :parallel, else: :sequence
    module.new(kind: kind, id: "unknown", version: "1", steps: [step])
  end

  defp batch(store) do
    {:ok, record} = Store.load_record(store, :agent, "flow")
    [{key, batch}] = Map.to_list(record["execution"]["progress"]["runtime"]["tool_batches"])
    {record, key, batch}
  end

  for module <- [Composition, Flow] do
    @tag workflow: module
    test "#{inspect(module)} sends the unknown name back once, then fails on a second",
         %{workflow: module} = c do
      owner = self()

      answer = fn messages, _ ->
        send(
          owner,
          {:returns, for(%Part.ToolReturn{} = r <- ExAgent.Message.parts(messages), do: r)}
        )

        "done"
      end

      definition =
        definition(module, [{:tool_calls, [call("absent", "u1")]}, answer], [effect(owner)])

      assert {:ok, %{status: :succeeded}} = module.run(definition, "root", continuation: c.config)

      assert_receive {:returns,
                      [%Part.ToolReturn{tool_name: "absent", status: :validation_error} = r]}

      assert r.content =~ "Unknown tool"
      {record, _key, batch} = batch(c.store)
      assert batch["limits"]["absent"]["max_retries"] == ToolEvidence.unknown_tool_retries()
      assert :ok = Record.validate(record, {c.store.namespace, :agent, "flow"})

      twice = [
        {:tool_calls, [call("absent", "u1")]},
        {:tool_calls, [call("absent", "u2")]},
        "done"
      ]

      config = %{c.config | id: "twice"}

      assert {:error, %RunError{reason: reason}} =
               module.run(definition(module, twice, []), "root", continuation: config)

      assert inspect(reason) =~ "tool_retries_exhausted"
      assert inspect(reason) =~ "absent"
    end

    @tag workflow: module
    test "#{inspect(module)} keeps a 2.x batch's zero budget for an unknown name on resume",
         %{workflow: module} = c do
      owner = self()
      script = [{:tool_calls, [call("absent", "u1"), call("effect", "e1")]}, "done"]
      definition = definition(module, script, [effect(owner)])

      opts = [
        continuation: c.config,
        root_options: [permissions: Permissions.new!(default: :ask)]
      ]

      assert {:ok, %{status: :paused} = paused} = module.run(definition, "root", opts)
      {record, key, _batch} = batch(c.store)

      limit = [
        "execution",
        "progress",
        "runtime",
        "tool_batches",
        key,
        "limits",
        "absent",
        "max_retries"
      ]

      namespace = {c.store.namespace, :agent, "flow"}

      # 2.x persisted zero; any other budget is not a writer's.
      assert :ok = Record.validate(put_in(record, limit, 0), namespace)
      assert {:error, :invalid_record} = Record.validate(put_in(record, limit, 2), namespace)

      {:ok, physical} = Record.key(namespace)
      {:ok, bytes} = Record.encode(put_in(record, limit, 0), namespace)
      :ets.insert(__MODULE__, {physical, bytes})
      reference = approve(c.store, paused.continuation)

      assert {:error, %RunError{reason: reason}} = module.resume(definition, reference, opts)
      assert inspect(reason) =~ "tool_retries_exhausted"
    end
  end

  defp approve(store, reference) do
    {:ok, %{record: record}} = Continuation.get(store, "flow", diagnostics: true)
    [{approval_id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, "flow", :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve",
        approval_id: approval_id,
        payload_hash: approval["payload_hash"],
        actor: :trusted,
        authorize: fn :trusted, :approve, _ -> {:ok, "human"} end
      )

    %{reference | revision: approved["revision"]}
  end
end
