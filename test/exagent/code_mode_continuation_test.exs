defmodule ExAgent.Tool.CodeModeContinuationTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, RunError, Store, TestRepo, Tool}
  alias ExAgent.Continuation.{ApprovalRequest, Record}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Tool.CodeMode

  @unsupported {:unsupported, {:code_mode, :continuation}}

  test "a durable Server refuses the definition before any turn can be admitted" do
    store = store(:ets)
    tool = Tool.new(name: "read", takes_ctx: false, call: fn _ -> "found" end)
    capabilities = [CodeMode.new(tools: ["read"])]
    agent = ExAgent.new(model: "test", tools: [tool], capabilities: capabilities)
    config = config(store, ExAgent)

    assert {:error, @unsupported} =
             ExAgent.Server.start_link(
               agent: agent,
               store: store,
               agent_id: config.id,
               namespace: store.namespace,
               continuation: Map.drop(config, [:id, :store])
             )

    assert {:error, :not_found} = Continuation.get(store, config.id)
  end

  for backend <- [:ets, :inline, :segmented], runtime <- [ExAgent, Composition, Flow] do
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(runtime)} on #{backend} rejects a read-only program at persisted admission" do
      test = self()
      store = store(unquote(backend))

      model = %TestModel{
        script: [
          fn _, _ ->
            send(test, :model_dispatched)
            "done"
          end
        ]
      }

      read = Tool.new(name: "read", effect: :read, call: fn _, _ -> send(test, :read) end)

      agent =
        ExAgent.new(model: model, tools: [read], capabilities: [CodeMode.new(tools: ["read"])])

      runtime = unquote(runtime)
      config = config(store, runtime)

      assert {:error, %RunError{reason: @unsupported, partial: %{request_count: 0}}} =
               runtime.run(definition(runtime, agent), "go", continuation: config)

      assert {:error, :not_found} = Continuation.get(store, config.id)
      refute_received :model_dispatched
      refute_received :read
    end
  end

  for backend <- [:ets, :inline, :segmented] do
    if backend != :ets, do: @tag(:postgres)

    test "ordinary tool rounds on #{backend} bind the approved write and resume without replay" do
      owner = self()
      store = store(unquote(backend))
      config = config(store, ExAgent)
      opts = [continuation: config]
      authority = [actor: :host, authorize: fn :host, _, _ -> {:ok, "operator"} end]

      lookup =
        Tool.new(
          name: "lookup",
          effect: :read,
          call: fn ctx, _ ->
            send(owner, {:looked_up, ctx.call_ref})
            %{"id" => 7}
          end
        )

      update =
        Tool.new(
          name: "update",
          requires_approval: true,
          call: fn ctx, args ->
            send(owner, {:updated, ctx.call_ref, args})
            {:unknown, :write_receipt_lost}
          end
        )

      model = %TestModel{
        script: [
          {:tool_calls, [call("lookup")]},
          fn messages, _ ->
            [%ToolReturn{status: :succeeded, content: %{"id" => id}}] =
              Enum.filter(ExAgent.Message.parts(messages), &match?(%ToolReturn{}, &1))

            {:tool_calls, [call("update", %{"id" => id})]}
          end,
          "done"
        ]
      }

      agent = ExAgent.new(model: model, tools: [lookup, update])
      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
      assert_received {:looked_up, read_ref}
      refute_received {:updated, _, _}

      assert {:ok, [%ApprovalRequest{tool_name: "update", call_ref: write_ref} = approval]} =
               Continuation.pending(store, config.id)

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(store, approval, :approve, authority)

      assert {:error, %RunError{reason: {:tool_execution_failed, "update", :write_receipt_lost}}} =
               ExAgent.resume(agent, ready, opts)

      assert_received {:updated, ^write_ref, %{"id" => 7}}

      assert {:ok, %{status: :uncertain, record: uncertain, effects: effects}} =
               Continuation.get(store, config.id, diagnostics: true)

      assert %{effect: :read, status: :succeeded, call_ref: ^read_ref} =
               Enum.find(effects, &(&1.tool_name == "lookup"))

      assert %{effect: :write, state: :uncertain, call_ref: ^write_ref, effect_id: write_id} =
               Enum.find(effects, &(&1.kind == :tool and &1.tool_name == "update"))

      assert {:error, %RunError{reason: {:continuation_not_ready, :uncertain}}} =
               ExAgent.resume(agent, Record.runtime_reference(uncertain, config.id), opts)

      refute_received {:looked_up, _}
      refute_received {:updated, _, _}

      assert {:ok, %{status: :ready, continuation: continuation}} =
               Continuation.reconcile(
                 store,
                 config.id,
                 write_id,
                 %{"status" => "succeeded", "data" => "updated"},
                 authority ++
                   [
                     record_id: uncertain["record_id"],
                     revision: uncertain["revision"],
                     operation_id: "verified-write"
                   ]
               )

      assert {:ok, %{status: :succeeded, output: "done", tool_calls: 2} = result} =
               ExAgent.resume(agent, continuation, opts)

      assert %ToolReturn{tool_name: "update", status: :succeeded, content: "updated"} =
               Enum.find(
                 ExAgent.Message.parts(result.messages),
                 &match?(%ToolReturn{tool_name: "update"}, &1)
               )

      refute_received {:looked_up, _}
      refute_received {:updated, _, _}
    end
  end

  for backend <- [:ets, :inline, :segmented],
      runtime <- [ExAgent, Composition, Flow],
      effect <- [:read, :write] do
    if backend != :ets, do: @tag(:postgres)

    test "#{inspect(runtime)} on #{backend} preserves a known effect and an unconfirmed #{effect}" do
      test = self()
      store = store(unquote(backend))
      runtime = unquote(runtime)
      effect = unquote(effect)
      config = config(store, runtime)

      keep =
        Tool.new(
          name: "keep",
          max_heap_bytes: 1_048_576,
          call: fn _, _ ->
            send(test, :kept)
            "kept"
          end
        )

      capped =
        Tool.new(
          name: "capped",
          effect: effect,
          max_heap_bytes: 1_048_576,
          call: fn _, _ ->
            send(test, {:dispatched, self()})
            data = :binary.copy(<<0>>, 8 * 1_024 * 1_024)
            :erlang.garbage_collect()
            byte_size(data)
          end
        )

      script = [{:tool_calls, [call("keep")]}, {:tool_calls, [call("capped")]}, "done"]
      agent = ExAgent.new(model: %TestModel{script: script}, tools: [keep, capped])

      assert {:error, %RunError{}} =
               runtime.run(definition(runtime, agent), "go", continuation: config)

      assert_received :kept
      assert_received {:dispatched, pid}
      refute Process.alive?(pid)
      refute_received :kept
      refute_received {:dispatched, _}

      assert {:ok, %{effects: effects} = run} = Continuation.get(store, config.id)
      assert %{status: :succeeded} = Enum.find(effects, &(&1.tool_name == "keep"))

      capped_effect = Enum.find(effects, &(&1.tool_name == "capped"))
      assert %{effect: ^effect, phase: :intent, status: nil} = capped_effect
      assert_interrupted(effect, capped_effect, run)
    end
  end

  test "a killed write without a heap override also releases its claim as uncertain" do
    test = self()
    store = store(:ets)
    config = config(store, ExAgent)

    tool =
      Tool.new(
        name: "write",
        effect: :write,
        call: fn _, _ ->
          send(test, :dispatched)
          Process.exit(self(), :kill)
        end
      )

    model = %TestModel{script: [{:tool_calls, [call("write")]}, "done"]}
    agent = ExAgent.new(model: model, tools: [tool])

    assert {:error, %RunError{reason: {:tool_execution_failed, "write", {:exit, :killed}}}} =
             ExAgent.run(agent, "go", continuation: config)

    assert_received :dispatched
    assert {:ok, %{effects: effects} = run} = Continuation.get(store, config.id)
    assert_interrupted(:write, Enum.find(effects, &(&1.tool_name == "write")), run)
    refute_received :dispatched
  end

  defp assert_interrupted(:write, effect, run) do
    assert effect.state == :uncertain
    assert %{status: :uncertain, lease_until: nil} = run
  end

  defp assert_interrupted(:read, effect, _run), do: assert(effect.state == :running)

  defp definition(ExAgent, agent), do: agent

  defp definition(runtime, agent) do
    step = Map.merge(leaf(), %{id: "leaf", agent: agent, output_ref: ref("output")})
    kind = if runtime == Composition, do: :sequence, else: :parallel
    runtime.new(kind: kind, id: "code-mode", version: "1", steps: [step])
  end

  defp config(store, runtime) do
    config = %{
      store: store,
      id: "run",
      durability: Store.capabilities(store).durability,
      policy: ref("workflow"),
      expires_at: nil,
      lease_ms: 60_000
    }

    if runtime == ExAgent, do: Map.merge(config, leaf()), else: config
  end

  defp leaf do
    %{
      definition: ref("leaf"),
      policy: ref("policy"),
      model_ref: ref("model"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, data -> {:ok, %{model | index: data["index"]}} end
      }
    }
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}
  defp call(name, args \\ %{}), do: %ToolCall{tool_name: name, tool_call_id: name, args: args}

  defp store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "code-mode")
  end

  defp store(backend) do
    table = "code_mode_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    :ok = Store.Postgres.migrate(TestRepo, table)

    if backend == :segmented do
      for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
          do: TestRepo.query!(sql)
    end

    on_exit(fn ->
      for version <- [2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: TestRepo.query!(sql)
    end)

    descriptor = {TestRepo, table: table, segments: backend == :segmented}
    Store.scoped({Store.Postgres, descriptor}, "code-mode")
  end
end
