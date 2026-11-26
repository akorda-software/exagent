defmodule ExAgent.Tool.CodeModeContinuationTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, RunError, Store, TestRepo, Tool}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall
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

  for runtime <- [ExAgent, Composition, Flow] do
    test "#{inspect(runtime)} rejects a read-only program at persisted admission" do
      test = self()
      store = store(:ets)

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
  defp call(name), do: %ToolCall{tool_name: name, tool_call_id: name, args: %{}}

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
