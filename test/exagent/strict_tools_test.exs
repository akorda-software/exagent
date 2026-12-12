defmodule ExAgent.StrictToolsTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Continuation, Coordination, Memory, Model, ModelProfile, Permissions}
  alias ExAgent.{Fixture, Handoff, MCP, Plan, RequestError, RunError, Skill, Skills, Store, Tool}
  alias ExAgent.Continuation.Frame.Inventory
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Mix.CatalogLock
  alias ExAgent.Models.{Fallback, ReqLLM, Test}
  alias ExAgent.Models.ReqLLM.StrictSchema
  alias ExAgent.Models.ReqLLMEnvelope, as: Envelope
  alias ExAgent.Test.StrictFunctionTools
  alias ExAgent.Tool.Advisor

  @empty %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

  defmodule AddTool do
    @behaviour ExAgent.Capability
    defstruct [:tool]

    @impl true
    def before_model_request(cap, request, _ctx), do: {:ok, %{request | tools: [cap.tool]}}
  end

  test "required and nullable deftools and compatible built-in tool families project" do
    child = ExAgent.new(model: %Test{})
    skill = Skill.new(name: "reader", description: "Read the notes", content: "Read locally")
    assert [%Tool{name: "load_skill"} = load_skill] = Skills.tools([skill])
    assert %Tool{name: "consult_advisor"} = advisor = Advisor.new(model: %Test{})

    tools =
      StrictFunctionTools.pair() ++
        [
          Coordination.delegation_tool(child),
          Coordination.subagent_tool([[id: "reader", description: "Read", agent: child]]),
          load_skill,
          advisor,
          MCP.Server.agent_tool(child, name: "read_mcp")
        ] ++ Plan.tools(Plan.capability())

    for tool <- tools do
      name = tool.name
      assert {:ok, %{^name => wire}} = StrictSchema.function_tools([tool])
      assert Envelope.strict?(wire)
      assert ExAgent.new(model: %Test{}, tools: [tool], strict_tools: true).strict_tools
    end

    agent = ExAgent.new(model: %Test{}, tools: tools, strict_tools: true)

    assert {:ok, %{strict_tools: true, tools: preview_tools}} =
             ExAgent.preview_request(agent, "go")

    assert preview_tools == Enum.map(agent.tools, &Tool.definition/1)
    assert {:ok, default} = ExAgent.preview_request(%{agent | strict_tools: false}, "go")
    refute Map.has_key?(default, :strict_tools)
  end

  test "incompatible declarations identify the tool and JSON Pointer" do
    child = ExAgent.new(model: %Test{})
    handoff = Handoff.new(id: "billing", description: "Handle billing", agent: child)

    assert_raise ArgumentError,
                 "transfer_to_billing /note: optional properties must accept null",
                 fn ->
                   ExAgent.new(model: %Test{}, handoffs: [handoff], strict_tools: true)
                 end

    for {tool, diagnostic} <- [
          {Memory.tool(:ets, scope: "example"),
           "memory /file_text: optional properties must accept null"},
          {tool("empty", %{}), "empty /: expected a JSON object schema"},
          {tool("unconstrained", %{"type" => "object"}),
           "unconstrained /: object must declare properties or set additionalProperties to false"},
          {tool("alternatives", Map.put(@empty, "oneOf", [@empty])),
           "alternatives /: oneOf is unsupported"},
          {tool("extras", Map.put(@empty, "additionalProperties", true)),
           "extras /: additionalProperties must be false when declared"},
          {tool("optional", %{@empty | "properties" => %{"a/b~c" => %{"type" => "string"}}}),
           "optional /a~1b~0c: optional properties must accept null"}
        ] do
      assert_raise ArgumentError, diagnostic, fn ->
        ExAgent.new(model: %Test{}, tools: [tool], strict_tools: true)
      end
    end

    assert_raise ArgumentError, ~r/:strict_tools.*boolean/, fn ->
      ExAgent.new(model: %Test{}, strict_tools: :auto)
    end
  end

  test "profiles opt in and Fallback intersects nested leaves" do
    first = ReqLLM.new(model: "openai:gpt-4o-mini")
    second = ReqLLM.new(model: "openai:gpt-5.5")
    azure = ReqLLM.new(model: "azure:gpt-4o-mini")
    anthropic = ReqLLM.new(model: "anthropic:claude-sonnet-4-5")
    custom_test = %Test{profile: %ModelProfile{supports_tools: true}}

    for supported <- [first, second, azure, %Test{}] do
      assert %ModelProfile{supports_tools: true, strict_tools: true} = Model.profile(supported)
    end

    for unsupported <- [anthropic, %{first | profile: :text_v1}, custom_test] do
      refute Model.profile(unsupported).strict_tools
    end

    compatible = Fallback.new(models: [first, Fallback.new(models: [second, azure])])
    assert Model.profile(compatible).strict_tools
    assert ExAgent.new(model: compatible, tools: StrictFunctionTools.pair(), strict_tools: true)

    for leaf <- [anthropic, custom_test] do
      mixed = Fallback.new(models: [first, Fallback.new(models: [second, leaf])])
      refute Model.profile(mixed).strict_tools

      assert_raise ArgumentError, ~r/:strict_tools/, fn ->
        ExAgent.new(model: mixed, tools: StrictFunctionTools.pair(), strict_tools: true)
      end
    end

    default = ExAgent.new(model: anthropic)

    assert_raise ArgumentError, ~r/ExAgent.preview_request.*:strict_tools/, fn ->
      ExAgent.preview_request(%{default | strict_tools: true}, "go", output: :text)
    end

    assert_raise ArgumentError, ~r/ExAgent.run.*late \/:/, fn ->
      agent = ExAgent.new(model: %Test{}, strict_tools: true)
      ExAgent.run(%{agent | tools: [tool("late", %{})]}, "go", output: :text)
    end
  end

  test "a hook cannot inject a non-projectable schema or enlarge the inventory" do
    owner = self()

    model = %Test{
      script: [
        fn _, _ ->
          send(owner, :dispatched)
          "done"
        end
      ]
    }

    bad = %AddTool{
      tool: tool("injected", %{@empty | "properties" => %{"note" => %{"type" => "string"}}})
    }

    good = %AddTool{tool: tool("injected", @empty)}

    for {strict?, capability, reason} <- [
          {true, bad, {:unsupported, {:strict_tools, "injected", "/note"}}},
          {true, good,
           {:capability_failed, AddTool, :before_model_request, {:unknown_tool, "injected"}}},
          {false, bad,
           {:capability_failed, AddTool, :before_model_request, {:unknown_tool, "injected"}}}
        ] do
      agent = ExAgent.new(model: model, strict_tools: strict?, capabilities: [capability])

      assert {:error, %RunError{reason: ^reason, partial: %{request_count: 0}}} =
               ExAgent.run(agent, "go")
    end

    refute_received :dispatched
  end

  test "Frame 3 root and delegate resume with a different strict policy and the same tool fingerprints" do
    store = store()
    owner = self()

    review =
      tool("review", @empty, fn _, _ ->
        send(owner, :reviewed)
        "approved"
      end)

    finish = request(owner, "finished")
    start = request(owner, {:tool_calls, [call("review")]})

    child =
      ExAgent.new(model: %Test{script: [start, finish]}, tools: [review], strict_tools: true)

    default = %{child | strict_tools: false}
    permissions = Permissions.new!(rules: [{"review", :ask}])
    auth = [actor: "reviewer", authorize: fn actor, _, _ -> {:ok, actor} end]

    for scope <- [:root, :delegate] do
      {strict, updated} =
        if scope == :root,
          do: {child, default},
          else: {parent(child, permissions, owner), parent(default, permissions, owner)}

      config = Map.merge(runtime(store, to_string(scope)), agent_binding("root"))
      opts = [continuation: config, permissions: permissions]

      assert {:ok, %{status: :paused}} = ExAgent.run(strict, "go", opts)
      assert_received {:model_request, true}
      if scope == :delegate, do: assert_received({:model_request, true})
      refute_received :reviewed
      assert {:ok, [approval]} = Continuation.pending(store, config.id)
      assert {:ok, %{continuation: ready}} = Continuation.decide(store, approval, :approve, auth)
      assert {:ok, saved} = Store.load_record(store, :agent, config.id)
      assert %{"frame_version" => 3} = get_in(saved, ~w(execution progress runtime))

      assert Enum.map(strict.tools, &Inventory.fingerprint/1) ==
               Enum.map(updated.tools, &Inventory.fingerprint/1)

      assert {:ok, %{status: :succeeded}} = ExAgent.resume(updated, ready, opts)
      assert_received :reviewed
      assert_received {:model_request, false}
      refute_received {:model_request, _}
      refute_received :reviewed
      assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
    end
  end

  test "Frame 10 and Frame 11 reject strict tools at admission" do
    store = store()
    strict = ExAgent.new(model: %Test{}, strict_tools: true)
    reason = {:unsupported, :continuation_strict_tools}

    for leaf <- [strict, %{parent(strict, nil, self()) | strict_tools: false}] do
      step =
        Map.merge(agent_binding("step"), %{id: "step", agent: leaf, output_ref: ref("output")})

      for workflow <- [
            Composition.new(id: "strict-composition", version: "1", steps: [step]),
            Flow.new(id: "strict-flow", version: "1", kind: :parallel, steps: [step])
          ] do
        config = runtime(store, workflow.id)

        assert {:error, %{reason: ^reason}} =
                 workflow.__struct__.run(workflow, "go", continuation: config)

        assert {:error, :not_found} = Continuation.get(store, config.id)

        key = ref(workflow.id)

        assert_raise ArgumentError, ~r/continuation_strict_tools/, fn ->
          Catalog.new([{key, workflow, %{definition: key, policy: ref("policy")}}])
        end
      end
    end
  end

  @tag :tmp_dir
  test "Catalog and CatalogLock validate strict declarations and track the policy", %{
    tmp_dir: dir
  } do
    for key <- [:exagent_catalog_lock, :exagent_background_catalogs] do
      old = Application.fetch_env(:exagent, key)
      Application.delete_env(:exagent, key)

      on_exit(fn ->
        case old do
          {:ok, value} -> Application.put_env(:exagent, key, value)
          :error -> Application.delete_env(:exagent, key)
        end
      end)
    end

    agent = ExAgent.new(model: %Test{}, tools: StrictFunctionTools.pair(), strict_tools: true)
    binding = agent_binding("strict")
    ref = binding.definition
    path = Path.join(dir, "catalog.lock")
    catalog = Catalog.new([{ref, agent, binding}])
    target(ref, catalog)
    assert {:ok, ^ref} = CatalogLock.write(:exagent, path)
    assert {:ok, ^ref} = CatalogLock.check(:exagent, path)

    default = %{agent | strict_tools: false}
    target(ref, put_in(catalog.entries[ref].agent, default))
    assert {:error, {:changed_version, ^ref}} = CatalogLock.check(:exagent, path)

    invalid = %{agent | tools: [tool("invalid", %{})]}

    assert_raise ArgumentError, "invalid /: expected a JSON object schema", fn ->
      Catalog.new([{ref, invalid, binding}])
    end

    target(ref, put_in(catalog.entries[ref].agent, invalid))
    assert {:error, _} = CatalogLock.check(:exagent, path)
  end

  @tag :tmp_dir
  test "fixture replay distinguishes the opted-in function tool policy", %{tmp_dir: dir} do
    path = Path.join(dir, "strict-tools.json")
    agent = ExAgent.new(model: %Test{script: ["answer"]}, tools: StrictFunctionTools.pair())
    enabled = %{agent | strict_tools: true}

    assert {:ok, recording} = Fixture.open(path, mode: :record)
    assert {:ok, %{output: "answer"}} = ExAgent.run(enabled, "go", fixture: recording)
    assert {:ok, %{recorded: 1}} = Fixture.close(recording)

    assert {:ok, replay} = Fixture.open(path, mode: :replay)
    assert {:ok, %{output: "answer"}} = ExAgent.run(enabled, "go", fixture: replay)

    assert {:error,
            %RunError{reason: {:model_request_failed, %RequestError{reason: {:fixture_miss, _}}}}} =
             ExAgent.run(agent, "go", fixture: replay)

    assert {:ok, _} = Fixture.close(replay)
  end

  def lock_target(ref, catalog), do: {ref, catalog}

  defp target(ref, catalog) do
    Application.put_env(
      :exagent,
      :exagent_catalog_lock,
      {__MODULE__, :lock_target, [ref, catalog]}
    )
  end

  defp parent(child, permissions, owner) do
    delegate =
      Coordination.delegation_tool(child,
        name: "delegate",
        continuation: agent_binding("child"),
        permissions: permissions
      )

    script = [
      request(owner, {:tool_calls, [call("delegate", %{"prompt" => "go"})]}),
      "parent done"
    ]

    ExAgent.new(model: %Test{script: script}, tools: [delegate], strict_tools: true)
  end

  defp request(owner, reply) do
    fn _, params ->
      send(owner, {:model_request, params.strict_tools})
      reply
    end
  end

  defp tool(name, schema, callback \\ fn _, _ -> "ok" end),
    do: Tool.new(name: name, parameters_json_schema: schema, call: callback)

  defp call(name, args \\ %{}), do: %ToolCall{tool_name: name, tool_call_id: name, args: args}

  defp store do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "strict-tools")
  end

  defp runtime(store, id),
    do: %{store: store, id: id, durability: :ephemeral, lease_ms: 5_000, expires_at: nil}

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
