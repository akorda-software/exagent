defmodule ExAgent.StrictOutputDurableTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Continuation, Coordination, Message, Model, Permissions, Store, Tool}
  alias ExAgent.Continuation.{Delegation, Frame, Record}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Mix.CatalogLock
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Run.Loop

  @schema %{
    "type" => "object",
    "properties" => %{"code" => %{"type" => "integer"}, "note" => %{"type" => ["string", "null"]}},
    "required" => ["code"]
  }
  @output %{"code" => 9, "note" => nil}
  @auth [actor: "reviewer", authorize: &__MODULE__.authorize/3]

  for {backend, durability} <- [ets: :ephemeral, postgres: :durable] do
    @tag backend
    test "Frame 3 binds strict output at the root and in delegates on #{backend}" do
      store = store(unquote(backend))
      assert {:ok, 1} = Store.format_level(store)

      for scope <- [:root, :delegate] do
        assert_rollback(store, unquote(durability), scope)
      end

      assert {:ok, 1} = Store.format_level(store)
      assert Store.Format.latest() == 1
    end

    @tag backend
    test "Frame 10 and 11 reject strict output before claiming records on #{backend}" do
      store = store(unquote(backend))
      enabled = agent(self(), :native)
      descriptor = Delegation.new(enabled, "prompt", [], agent_binding("child"))
      entry = %{agent: enabled, binding: agent_binding("child")}
      reason = {:unsupported, :continuation_strict_output}

      for leaf <- [enabled, parent(enabled)] do
        step =
          Map.merge(agent_binding("step"), %{id: "step", agent: leaf, output_ref: ref("output")})

        workflows = [
          {:composition, Composition.new(id: "f8-composition", version: "1", steps: [step])},
          {:flow, Flow.new(id: "f8-flow", version: "1", kind: :parallel, steps: [step])}
        ]

        for {frame, workflow} <- workflows do
          config = runtime(store, unquote(durability), workflow.id)
          module = workflow.__struct__
          assert {:error, %{reason: ^reason}} = module.run(workflow, "go", continuation: config)
          assert {:error, :not_found} = Continuation.get(store, config.id)

          root = ref(workflow.id)

          assert_raise ArgumentError, ~r/continuation_strict_output/, fn ->
            Catalog.new([{root, workflow, %{definition: root, policy: ref("policy")}}])
          end

          assert {:error, ^reason} =
                   Delegation.resolve10(descriptor, entry, nil, %{"prompt" => "go"}, frame)
        end
      end

      refute_received {:model_request, _}
      refute_received :effect
    end
  end

  @tag :tmp_dir
  test "Catalog and its lock bind strict output through the Frame 3 descriptor", %{tmp_dir: dir} do
    keys = [:exagent_catalog_lock, :exagent_background_catalogs]
    previous = Enum.map(keys, &{&1, Application.fetch_env(:exagent, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, old}} -> Application.put_env(:exagent, key, old)
        {key, :error} -> Application.delete_env(:exagent, key)
      end)
    end)

    Application.delete_env(:exagent, :exagent_background_catalogs)
    enabled = agent(self(), :native)
    default = %{enabled | output_strict: false}
    binding = agent_binding("strict")
    ref = binding.definition
    path = Path.join(dir, "catalog.lock")

    assert {:ok, descriptor} = Frame.output_descriptor(Loop.parameters(enabled, []))
    assert descriptor["policy"] == %{"version" => 1, "strict" => true}
    assert {:ok, legacy} = Frame.output_descriptor(Loop.parameters(default, []))
    assert Record.canonical(legacy) == Record.canonical(Map.delete(descriptor, "policy"))

    assert {:ok, %{}} = fingerprint(enabled, binding)
    assert fingerprint(enabled, binding) != fingerprint(default, binding)
    assert %Catalog{} = Catalog.new([{ref, parent(enabled), binding}])
    catalog = Catalog.new([{ref, enabled, binding}])
    select_target(ref, catalog)

    assert {:ok, ^ref} = CatalogLock.write(:exagent, path)
    assert {:ok, ^ref} = CatalogLock.check(:exagent, path)
    saved = File.read!(path)

    select_target(ref, put_in(catalog.entries[ref].agent, default))
    assert {:error, {:changed_version, ^ref}} = CatalogLock.check(:exagent, path)
    assert {:error, {:changed_version, ^ref}} = CatalogLock.write(:exagent, path)
    assert File.read!(path) == saved
  end

  defp assert_rollback(store, durability, scope) do
    mode = if scope == :root, do: :native, else: :tool
    definition = agent(self(), mode)
    legacy_definition = %{definition | output_strict: false}

    {enabled, default} =
      if scope == :root,
        do: {definition, legacy_definition},
        else: {parent(definition), parent(legacy_definition)}

    config = Map.merge(runtime(store, durability, Atom.to_string(scope)), agent_binding("root"))
    permissions = Permissions.new!(rules: [{"review", :ask}])
    opts = [continuation: config, permissions: permissions]

    assert {:ok, %{status: :paused}} = ExAgent.run(enabled, "go", opts)
    assert_received {:model_request, true}
    refute_received :effect
    assert {:ok, [approval]} = Continuation.pending(store, config.id)
    assert {:ok, %{continuation: ready}} = Continuation.decide(store, approval, :approve, @auth)
    assert {:ok, saved} = Store.load_record(store, :agent, config.id)

    frame = get_in(saved, ~w(execution progress runtime))
    assert frame["frame_version"] == 3
    strict_frame = if scope == :root, do: frame, else: only_child_frame(frame)
    assert {:ok, digest} = Frame.output_fingerprint(Loop.parameters(definition, []))
    assert strict_frame["output_fingerprint"] == digest

    assert {:error, %{reason: :continuation_output_changed}} =
             ExAgent.resume(default, ready, opts)

    assert {:ok, ^saved} = Store.load_record(store, :agent, config.id)
    refute_received :effect
    refute_received {:model_request, _}

    assert {:ok, %{status: :succeeded} = result} = ExAgent.resume(enabled, ready, opts)

    if scope == :root do
      assert result.output == @output
      assert result.request_count == 2
    else
      assert result.output == "parent finished"
      assert result.request_count == 4

      assert [@output] =
               for(
                 %ToolReturn{tool_name: "delegate", content: data} <-
                   Message.parts(result.messages),
                 do: data
               )
    end

    assert_received :effect
    assert_received {:model_request, true}
    refute_received :effect
    refute_received {:model_request, _}
    assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
  end

  defp only_child_frame(parent) do
    [child] = Map.values(parent["children"])
    child["frame"]
  end

  defp agent(owner, mode) do
    review =
      Tool.new(
        name: "review",
        call: fn _, _ ->
          send(owner, :effect)
          "approved"
        end
      )

    output =
      if mode == :native,
        do: Jason.encode!(@output),
        else: {:tool_calls, [call("final_result", @output)]}

    script =
      for step <- [{:tool_calls, [call("review", %{})]}, output] do
        fn _, params ->
          send(owner, {:model_request, params.output_strict})
          step
        end
      end

    profile = %{
      Model.profile(%TestModel{})
      | supports_json_schema_output: true,
        strict_output_modes: [:native, :tool]
    }

    ExAgent.new(
      model: %TestModel{script: script, profile: profile},
      output: @schema,
      output_mode: mode,
      output_strict: true,
      tools: [review]
    )
  end

  defp parent(child) do
    delegate =
      Coordination.delegation_tool(child,
        name: "delegate",
        continuation: agent_binding("child"),
        permissions: Permissions.new!(rules: [{"review", :ask}])
      )

    model = %TestModel{
      script: [{:tool_calls, [call("delegate", %{"prompt" => "go"})]}, "parent finished"]
    }

    ExAgent.new(model: model, tools: [delegate])
  end

  defp call(name, args), do: %ToolCall{tool_name: name, tool_call_id: name, args: args}

  defp fingerprint(agent, binding) do
    opts = Keyword.new(Map.take(binding, [:policy, :model_ref, :model_codec]))
    Catalog.fingerprint([id: binding.definition["id"], agent: agent] ++ opts)
  end

  def lock_target(ref, catalog), do: {ref, catalog}
  def authorize(actor, _, _), do: {:ok, actor}

  defp select_target(ref, catalog),
    do:
      Application.put_env(
        :exagent,
        :exagent_catalog_lock,
        {__MODULE__, :lock_target, [ref, catalog]}
      )

  defp store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "strict-output")
  end

  defp store(:postgres) do
    repo = ExAgent.TestRepo
    table = "f8_output_#{System.unique_integer([:positive])}"
    assert :ok = Store.Postgres.migrate(repo, table)
    on_exit(fn -> repo.query!("DROP TABLE #{table} CASCADE") end)
    Store.scoped({Store.Postgres, {repo, table: table}}, "strict-output")
  end

  defp runtime(store, durability, id),
    do: %{store: store, id: id, durability: durability, lease_ms: 5_000, expires_at: nil}

  defp agent_binding(id) do
    %{
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}
end
