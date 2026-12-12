defmodule ExAgent.OutputOverrideTest do
  use ExUnit.Case, async: true

  import ExAgent.Test.Synchronization, only: [await_state: 2]

  alias ExAgent.{
    Catalog,
    Conversations,
    Coordination,
    Event,
    ExecutionScope,
    ModelProfile,
    Server,
    Store
  }

  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Run.Config
  alias ExAgent.Server.{Request, Snapshot}

  @old_schema %{type: "object", properties: %{memo: %{type: "string"}}, required: ["memo"]}
  @schema %{type: "object", properties: %{amount: %{type: "integer"}}, required: ["amount"]}
  @native %ModelProfile{
    supports_json_schema_output: true,
    supports_tools: true,
    strict_output_modes: [:native, :tool]
  }

  defmodule SwitchModel do
    use ExAgent.Capability

    defstruct [:model]

    @impl true
    def before_model_request(capability, request, %{prompt: "first"}),
      do: {:ok, %{request | model: capability.model}}

    def before_model_request(_capability, request, _context), do: {:ok, request}
  end

  test "supplying output resets the inherited policies across execution and preview" do
    owner = self()

    for policy <- [
          [output_mode: :native, output_strict: true],
          [output_mode: :prompted, output_schema_format: :compact]
        ] do
      agent =
        ExAgent.new(
          [
            model: %TestModel{profile: @native, script: [tool_answer()]},
            output: @old_schema,
            output_repair: :lenient,
            output_stream: [stream_text_fields: [:memo]],
            output_checks: [
              old:
                {:pure,
                 fn _ ->
                   send(owner, :old_check)
                   :ok
                 end}
            ]
          ] ++ policy
        )

      opts = [output: @schema]

      assert {:ok,
              %{
                output: %{
                  mode: :tool,
                  repair: :none,
                  schema_format: :json_schema,
                  strict: false,
                  wire_schema: nil,
                  tools: [tool]
                }
              }} =
               ExAgent.preview_request(agent, "go", opts)

      assert tool.parameters_json_schema["required"] == ["amount"]

      assert {:ok, %{output: %{"amount" => 7}, output_checks: nil}} =
               ExAgent.run(agent, "go", opts)

      assert {:result, %{output: %{"amount" => 7}, output_checks: nil}} =
               agent |> ExAgent.run_stream("go", opts) |> Enum.at(-1)

      assert ExAgent.run!(agent, "go", opts) == %{"amount" => 7}
      refute_received :old_check
    end
  end

  test "changing one output policy inherits the schema, mode, repair and checks" do
    agent =
      ExAgent.new(
        model: %TestModel{script: [~s(Answer: {"memo":"get milk",})]},
        output: @old_schema,
        output_mode: :prompted,
        output_schema_format: :compact,
        output_repair: :lenient,
        output_checks: [memo: {:pure, fn %{"memo" => "get milk"} -> :ok end}]
      )

    opts = [output_schema_format: :json_schema]

    assert {:ok,
            %{
              output: %{
                mode: :prompted,
                repair: :lenient,
                schema_format: :json_schema,
                json_schema: %{"required" => ["memo"]}
              }
            }} =
             ExAgent.preview_request(agent, "go", opts)

    assert {:ok, %{output: %{"memo" => "get milk"}, output_checks: %{memo: %{status: :passed}}}} =
             ExAgent.run(agent, "go", opts)

    assert {:result,
            %{output: %{"memo" => "get milk"}, output_checks: %{memo: %{status: :passed}}}} =
             agent |> ExAgent.run_stream("go", opts) |> Enum.at(-1)
  end

  test "each root boundary rejects an override with continuation or an invalid definition before dispatch" do
    owner = self()

    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn ->
              send(owner, :dispatched)
              "yes"
            end
          ]
        }
      )

    for surface <- [:run, :run!, :run_stream] do
      for continuation <- [nil, %{}] do
        assert_raise ArgumentError,
                     ~r/#{Regex.escape("ExAgent.#{surface}")}.*:continuation/,
                     fn ->
                       apply(ExAgent, surface, [
                         agent,
                         "go",
                         [output: @schema, continuation: continuation]
                       ])
                     end
      end
    end

    for surface <- [:run, :run!, :run_stream, :preview_request] do
      label = Regex.escape("ExAgent.#{surface}")

      assert_raise ArgumentError, ~r/#{label}.*:native_output/, fn ->
        apply(ExAgent, surface, [agent, "go", [output: @schema, output_mode: :native]])
      end

      assert_raise ArgumentError, ~r/#{label}.*:output/, fn ->
        apply(ExAgent, surface, [agent, "go", [output: @schema, output: :text]])
      end
    end

    refute_received :dispatched
  end

  test "run helpers, workflow leaves, resume and steer reject output overrides" do
    agent = ExAgent.new(model: %TestModel{})
    ref = %{"id" => "override", "version" => "1"}
    binding = model_binding(ref)
    step = Map.merge(binding, %{id: "step", agent: agent, output_ref: ref})
    composition = Composition.new(id: "sequence", version: "1", steps: [step])
    flow = Flow.new(id: "parallel", version: "1", kind: :parallel, steps: [step])
    opts = [step_options: %{"step" => [output: @schema]}]
    server = start_supervised!({Server, agent: agent})
    scope = %ExecutionScope{pid: self(), token: make_ref(), run_id: "run", root_run_id: "run"}

    for run <- [
          fn -> Composition.run(composition, "go", opts) end,
          fn -> Flow.run(flow, "go", opts) end,
          fn -> Coordination.delegation_tool(agent, name: "child", output: @schema) end,
          fn -> ExAgent.run_child(%{execution_scope: scope}, agent, "go", output: @schema) end,
          fn -> ExAgent.resume(agent, %{}, continuation: %{}, output: @schema) end,
          fn -> ExAgent.resume_stream(agent, %{}, continuation: %{}, output: @schema) end,
          fn -> Server.steer(server, "go", output: @schema) end,
          fn -> Server.resume(server, %{}, output: @schema) end
        ] do
      assert_raise ArgumentError, run
    end

    assert Enum.all?(Config.output_override_options(), fn key ->
             key not in Config.leaf_options() and key not in Request.forwarded_options()
           end)
  end

  test "Server rejects overrides with continuation or catalog before model or Store admission" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "durable")
    owner = self()

    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn ->
              send(owner, :dispatched)
              "yes"
            end
          ]
        }
      )

    ref = %{"id" => "override", "version" => "1"}
    binding = model_binding(ref)
    config = Map.merge(binding, %{durability: :ephemeral, expires_at: nil, lease_ms: 60_000})
    catalog = Catalog.new([{ref, agent, binding}])
    manager = start_manager(store, agent)

    for {id, extras} <- [{"continuation", []}, {"catalog", [catalog: catalog]}] do
      server =
        start_supervised!(
          {Server,
           extras ++
             [
               agent: agent,
               agent_id: id,
               namespace: store.namespace,
               store: store,
               continuation: config
             ]}
        )

      error = {:error, {:unsupported, :continuation_output_override}}
      key = {System.system_time(:millisecond) + 60_000, "submit"}

      assert ^error = Server.chat(server, "go", output: @schema)
      assert ^error = Server.send_message(server, "go", output: @schema)
      assert ^error = Server.send_message(server, "go", output: @schema, idempotency_key: key)

      assert ^error =
               Server.regenerate(server,
                 destination: {manager, "refused"},
                 run_options: [output: @schema]
               )

      assert {:error, :not_found} = Store.load_record(store, :agent, id)
      assert {:error, :not_found} = Store.load_agent_snapshot(store, "refused")
      assert Process.alive?(server)
    end

    refute_received :dispatched
  end

  test "invalid overrides raise in the caller and an unguarded Server refuses structured presentation" do
    server = start_supervised!({Server, agent: ExAgent.new(model: %TestModel{label: "base"})})

    assert_raise ArgumentError, ~r/Server.chat.*:output_strict/, fn ->
      Server.chat(server, "invalid", output_strict: :on)
    end

    assert_raise ArgumentError, ~r/Server.send_message.*:output_mode/, fn ->
      Server.send_message(server, "invalid", output_mode: :prompted)
    end

    error = {:error, {:unsupported, :output_override_unguarded}}
    assert ^error = Server.chat(server, "structured", output: @schema)
    assert ^error = Server.send_message(server, "structured", output: @schema)
    assert {:ok, []} = Server.history(server)
    assert {:ok, %{output: "base"}} = Server.chat(server, "text", output: :text)
    assert Process.alive?(server)
  end

  test "guarded override projects accepted rows across snapshots and the next turn uses the base" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "guarded")
    agent = guarded_text([tool_answer(), "base"])
    opts = [agent: agent, store: store, namespace: store.namespace, agent_id: "source"]
    server = start_supervised!({Server, opts})

    assert {:ok, %{output: %{"amount" => 7}}} = Server.chat(server, "extract", output: @schema)

    assert {:ok, %{items: ["extract", nil, accepted], output_guarded?: true}} =
             Server.history_page(server, projection: :visible_text)

    assert Jason.decode!(accepted) == %{"amount" => 7}

    assert {:ok, %Snapshot{output_guarded: true, accepted_rows: [[2, ^accepted]]}} =
             Store.load_agent_snapshot(store, "source")

    assert :sys.get_state(server).agent == agent
    assert {:ok, %{output: "base"}} = Server.chat(server, "again")

    assert {:ok, %{items: ["extract", nil, ^accepted, "again", "base"]}} =
             Server.history_page(server, projection: :visible_text)

    stop_supervised!({:exagent_server, "source"})
    restored = start_supervised!({Server, opts})

    assert {:ok, %{items: ["extract", nil, ^accepted, "again", "base"], output_guarded?: true}} =
             Server.history_page(restored, projection: :visible_text)
  end

  test "regenerate applies only the overrides resupplied for the branch" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "regen")
    owner = self()

    answer = fn _, params ->
      send(owner, {:model_mode, params.output_mode})
      if params.output_mode == :tool, do: tool_answer(), else: "base"
    end

    agent = guarded_text([answer])

    source =
      start_supervised!(
        {Server, agent: agent, store: store, namespace: store.namespace, agent_id: "source"}
      )

    manager = start_manager(store, agent)
    assert {:ok, %{output: %{"amount" => 7}}} = Server.chat(source, "extract", output: @schema)
    assert_received {:model_mode, :tool}

    for {id, opts, mode} <- [{"base", [], :text}, {"override", [output: @schema], :tool}] do
      assert {:ok, %{branch: %{id: ^id}, run_id: run_id}} =
               Server.regenerate(source, destination: {manager, id}, run_options: opts)

      assert_receive {:model_mode, ^mode}, 2_000
      assert {:ok, branch} = Conversations.ensure(manager, {store.namespace, id}, create: false)
      await_state(branch, &(&1.status == :idle))
      assert {:ok, %{items: events}} = Server.events_since(branch, nil)
      assert Enum.any?(events, &match?(%Event{type: :run_finished, run_id: ^run_id}, &1))

      expected =
        if mode == :tool, do: ["extract", nil, ~s({"amount":7})], else: ["extract", "base"]

      assert {:ok, %{items: ^expected, output_guarded?: true}} =
               Server.history_page(branch, projection: :visible_text)
    end
  end

  test "regenerate rejects invalid and unguarded overrides before creating a live source fork" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "regen")
    owner = self()

    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn ->
              send(owner, :model_call)
              "base"
            end
          ]
        }
      )

    source =
      start_supervised!(
        {Server, agent: agent, store: store, namespace: store.namespace, agent_id: "source"}
      )

    manager = start_manager(store, agent)
    assert {:ok, %{output: "base"}} = Server.chat(source, "extract")
    assert_received :model_call

    admit = fn _, _ -> flunk("invalid override reached branch admission") end

    assert_raise ArgumentError, ~r/^Server\.regenerate:.*:native_output/, fn ->
      Server.regenerate(source,
        destination: {manager, "invalid"},
        run_options: [output: @schema, output_mode: :native],
        admit: admit
      )
    end

    assert {:error, {:unsupported, :output_override_unguarded}} =
             Server.regenerate(source,
               destination: {manager, "unguarded"},
               run_options: [output: @schema],
               admit: admit
             )

    for id <- ["invalid", "unguarded"] do
      assert {:error, :not_found} = Store.load_agent_snapshot(store, id)
    end

    assert Process.alive?(source)
    refute_received :model_call
  end

  test "regenerate discards a fork when the destination model rejects the source override" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "regen")
    owner = self()
    agent = guarded_text(["base"], @native)

    source =
      start_supervised!(
        {Server, agent: agent, store: store, namespace: store.namespace, agent_id: "source"}
      )

    destination_agent =
      guarded_text([
        fn ->
          send(owner, :destination_model_call)
          "base"
        end
      ])

    manager = start_manager(store, destination_agent)
    assert {:ok, %{output: "base"}} = Server.chat(source, "extract")

    assert_raise ArgumentError, ~r/^Server\.regenerate:.*:native_output/, fn ->
      Server.regenerate(source,
        destination: {manager, "invalid"},
        run_options: [output: @schema, output_mode: :native],
        admit: fn {_namespace, id}, _ ->
          assert {:ok, %Snapshot{revision: 1}} = Store.load_agent_snapshot(store, id)
          :ok
        end
      )
    end

    assert {:error, :not_found} = Store.load_agent_snapshot(store, "invalid")
    assert {:ok, %Snapshot{}} = Store.load_agent_snapshot(store, "source")
    refute_received :destination_model_call
  end

  test "regenerate discards cold-source forks when the destination rejects output overrides" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "regen")
    owner = self()

    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn ->
              send(owner, :model_call)
              "base"
            end
          ]
        }
      )

    source =
      start_supervised!(
        {Server, agent: agent, store: store, namespace: store.namespace, agent_id: "source"}
      )

    manager = start_manager(store, agent)
    assert {:ok, %{output: "base"}} = Server.chat(source, "extract")
    assert_received :model_call
    stop_supervised!({:exagent_server, "source"})

    assert {:error, {:unsupported, :output_override_unguarded}} =
             Server.regenerate({store, "source"},
               destination: {manager, "unguarded"},
               run_options: [output: @schema]
             )

    assert {:error, :not_found} = Store.load_agent_snapshot(store, "unguarded")
    stop_supervised!(manager)

    binding = model_binding(%{"id" => "override", "version" => "1"})
    config = Map.merge(binding, %{durability: :ephemeral, expires_at: nil, lease_ms: 60_000})
    manager = start_manager(store, agent, continuation: config)

    assert {:error, {:unsupported, :continuation_output_override}} =
             Server.regenerate({store, "source"},
               destination: {manager, "continuation"},
               run_options: [output: @schema]
             )

    assert {:error, :not_found} = Store.load_agent_snapshot(store, "continuation")
    assert {:error, :not_found} = Store.load_record(store, :agent, "continuation")
    refute_received :model_call
  end

  test "regenerate reports and preserves a fork used before destination validation" do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, "regen")
    agent = ExAgent.new(model: %TestModel{script: ["base"]})

    source =
      start_supervised!(
        {Server, agent: agent, store: store, namespace: store.namespace, agent_id: "source"}
      )

    manager = start_manager(store, agent)
    assert {:ok, %{output: "base"}} = Server.chat(source, "extract")
    key = {store.namespace, "used"}

    admit = fn ^key, _ ->
      assert {:ok, branch} = Conversations.ensure(manager, key, create: false)
      assert {:ok, %{output: "base"}} = Server.chat(branch, "other turn")
      :ok
    end

    assert {:error, {:branch_created, %{id: "used"}, {:unsupported, :output_override_unguarded}}} =
             Server.regenerate({store, "source"},
               destination: {manager, "used"},
               run_options: [output: @schema],
               admit: admit
             )

    assert {:ok, %Snapshot{revision: 2}} = Store.load_agent_snapshot(store, "used")
    assert is_pid(Conversations.whereis(manager, key))
  end

  test "a queued native override is revalidated after a model change and fails only that turn" do
    owner = self()

    first = fn ->
      send(owner, {:holding, self()})
      receive do: (:release -> "first")
    end

    agent = guarded_text([first], @native)
    server = start_supervised!({Server, agent: agent})
    active = Task.async(fn -> Server.chat(server, "first") end)
    assert_receive {:holding, worker}, 2_000

    assert {:ok, %{run_id: queued}} =
             Server.send_message(server, "queued", output: @schema, output_mode: :native)

    assert {:ok, [%{status: :running}, %{status: :queued, run_id: ^queued}]} =
             Server.turns(server)

    # Hold the admitted queue across the turn boundary. The public model setter
    # requires an idle Server and the ordinary finish callback drains immediately.
    %{pending: pending, pending_bytes: pending_bytes} = :sys.get_state(server)
    :sys.replace_state(server, &%{&1 | pending: :queue.new(), pending_bytes: 0})
    send(worker, :release)
    assert {:ok, %{output: "first"}} = Task.await(active)
    assert :ok = Server.set_model(server, %TestModel{label: "next"})
    :sys.replace_state(server, &%{&1 | pending: pending, pending_bytes: pending_bytes})
    assert :ok = Server.checkpoint(server)

    assert_failed_override(server, queued)
  end

  test "a completed turn can change the model just before normal queue dispatch" do
    owner = self()

    first = fn ->
      send(owner, {:holding, self()})
      receive do: (:release -> "first")
    end

    agent =
      ExAgent.new(
        model: %TestModel{profile: @native},
        output_validators: [{:pure, fn _ -> :ok end}],
        capabilities: [%SwitchModel{model: %TestModel{script: [first, "next"]}}]
      )

    server = start_supervised!({Server, agent: agent})
    active = Task.async(fn -> Server.chat(server, "first") end)
    assert_receive {:holding, worker}, 2_000

    assert {:ok, %{run_id: queued}} =
             Server.send_message(server, "queued",
               output: @schema,
               output_mode: :native,
               message_history: []
             )

    assert {:ok, [%{status: :running}, %{status: :queued, run_id: ^queued}]} =
             Server.turns(server)

    send(worker, :release)
    assert {:ok, %{output: "first", messages: messages}} = Task.await(active)

    await_state(server, &(&1.status == :idle))
    assert {:ok, ^messages} = Server.history(server)
    assert_failed_override(server, queued)
  end

  defp assert_failed_override(server, queued) do
    await_state(server, &(&1.status == :idle))

    assert {:ok, %{items: events}} = Server.events_since(server, nil)

    assert %Event{
             type: :run_failed,
             payload: %{
               type: :run,
               reason: ["invalid_output_override", message],
               partial: %{status: :failed, request_count: 0}
             }
           } = Enum.find(events, &(&1.type == :run_failed and &1.run_id == queued))

    assert message =~ ":native_output"
    refute Enum.any?(events, &match?(%Event{type: :run_started, run_id: ^queued}, &1))
    assert {:ok, %{output: "next"}} = Server.chat(server, "next")
    assert Process.alive?(server)
  end

  defp tool_answer do
    {:tool_calls,
     [%ToolCall{tool_name: "final_result", tool_call_id: "output", args: %{"amount" => 7}}]}
  end

  defp guarded_text(script, profile \\ nil) do
    ExAgent.new(
      model: %TestModel{script: script, profile: profile},
      output_validators: [{:pure, fn _ -> :ok end}]
    )
  end

  defp model_binding(ref) do
    %{
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
      }
    }
  end

  defp start_manager(store, agent, server_opts \\ []) do
    start_supervised!(
      {Conversations,
       name: __MODULE__.Manager,
       partitions: 1,
       server: fn _ -> [agent: agent, store: store] ++ server_opts end}
    )

    __MODULE__.Manager
  end
end
