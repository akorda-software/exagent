defmodule ExAgent.OutputRepairDurableTest do
  use ExUnit.Case, async: false

  alias ExAgent.{
    Catalog,
    Continuation,
    Coordination,
    Handoff,
    Message,
    Output,
    Permissions,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Continuation.{Delegation, Frame, HandoffCatalog, Record, Writer}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}
  alias ExAgent.Mix.CatalogLock
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Run.Loop

  @settings [
    {[:output_repair], :continuation_output_repair},
    {[:output_schema_format], :continuation_compact_output_schema},
    {[:output_mode, :output], :continuation_prompted_union},
    {[:output_checks], :continuation_output_checks}
  ]
  @schema %{type: "object", properties: %{code: %{type: "integer"}}, required: ["code"]}
  @auth [actor: "test reviewer", authorize: &__MODULE__.authorize/3]

  defmodule Invoice do
    use Ecto.Schema
    import Ecto.Changeset

    @primary_key false
    embedded_schema do
      field(:note, :string)
      field(:count, :integer)
      field(:enabled, :boolean)
      field(:details, :string)
      field(:status, Ecto.Enum, values: [:ready, :waiting])
    end

    def changeset(invoice, attrs),
      do: cast(invoice, attrs, [:note, :count, :enabled, :details, :status])

    def exagent_field_aliases,
      do: Process.get({__MODULE__, :aliases}, %{note: ["observation"]})
  end

  test "Frame 3 rolls back only the incompatible ETS run and admits its original policy" do
    assert_rollback(ets(), :ephemeral)
  end

  @tag :postgres
  test "Frame 3 rolls back only the incompatible PostgreSQL run and admits its original policy" do
    assert_rollback(postgres(), :durable)
  end

  test "Frame 3 binds and resumes lenient output tools at the root and in delegates in ETS" do
    assert_tool_rollback(ets(), :ephemeral)
  end

  @tag :postgres
  test "Frame 3 binds and resumes lenient output tools at the root and in delegates in PostgreSQL" do
    assert_tool_rollback(postgres(), :durable)
  end

  test "a prompted union with aliases, compact output and checks resumes in ETS" do
    assert_union_resume(ets(), :ephemeral)
  end

  @tag :postgres
  test "a prompted union with aliases, compact output and checks resumes in PostgreSQL" do
    assert_union_resume(postgres(), :durable)
  end

  test "a lost response finalization reruns checks and preserves repair and retries in ETS" do
    assert_refinalization(ets(), :ephemeral)
  end

  @tag :postgres
  test "a lost response finalization reruns checks and preserves repair and retries in PostgreSQL" do
    assert_refinalization(postgres(), :durable)
  end

  defp assert_refinalization(store, durability) do
    config = config(store, durability, "crash")
    owner = self()
    counter = :atomics.new(1, [])
    raw = ~s(Answer {"code":"17",})

    check = fn %{"code" => 17}, _ctx ->
      if :atomics.add_get(counter, 1, 1) == 1 do
        send(owner, {:checking, self()})
        receive do: (:complete -> :ok)
      end

      {:fail, "review accepted code"}
    end

    agent =
      ExAgent.new(
        model: %TestModel{script: ["invalid", raw]},
        output: @schema,
        output_mode: :prompted,
        output_repair: :lenient,
        output_checks: [review: check]
      )

    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(agent, "go", continuation: config) end)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive {:checking, ^pid}, 3_000

    claimed = load(config)
    assert %{"cursor" => "response", "output_retries_used" => 1} = frame(claimed)
    assert claimed["execution"]["state"] == "claimed"
    refute Jason.encode!(claimed) =~ "review accepted code"

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}

    ready = recover(config, claimed)

    assert {:ok, restored} = ExAgent.resume(agent, ready, continuation: config)
    assert :atomics.get(counter, 1) == 2

    uninterrupted = %{config | id: "uninterrupted"}
    assert {:ok, full} = ExAgent.run(agent, "go", continuation: uninterrupted)

    assert restored.output == full.output
    assert restored.output_checks == full.output_checks
    assert restored.request_count == full.request_count and full.request_count == 2
    assert restored.output_repair == full.output_repair

    assert %{kinds: [:surrounding_text, :trailing_comma, :string_to_integer], repair_version: 1} =
             restored.output_repair

    assert frame(load(config))["output_retries_used"] ==
             frame(load(uninterrupted))["output_retries_used"]

    assert frame(load(config))["output_retries_used"] == 1
    refute Jason.encode!(load(config)) =~ "review accepted code"
  end

  test "an expired check in Frame 3 precedes both output-resolution and finish calls" do
    store = ets()
    owner = self()
    mfas = [{Writer, :output_resolution, 5}, {Writer, :finish, 3}]
    Code.ensure_loaded!(Writer)
    for mfa <- mfas, do: assert(1 == :erlang.trace_pattern(mfa, true, []))
    on_exit(fn -> for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, []) end)

    for mode <- [:prompted, :tool] do
      config = config(store, :ephemeral, Atom.to_string(mode))
      deadline = System.monotonic_time(:millisecond) + 600

      check = fn _output, _ctx ->
        send(owner, :checking_deadline)
        Process.sleep(max(deadline - System.monotonic_time(:millisecond) + 1, 0))
        :ok
      end

      answer =
        if mode == :tool do
          {:tool_calls,
           [%ToolCall{tool_name: "final_result", tool_call_id: "output", args: %{"code" => 17}}]}
        else
          ~s({"code":17})
        end

      agent =
        ExAgent.new(
          model: %TestModel{script: [answer]},
          output: @schema,
          output_mode: mode,
          output_checks: [late: check]
        )

      {pid, monitor} =
        spawn_monitor(fn ->
          receive do
            :go ->
              send(
                owner,
                {self(), ExAgent.run(agent, "go", continuation: config, deadline: deadline)}
              )
          end
        end)

      :erlang.trace(pid, true, [:call])
      send(pid, :go)
      assert_receive :checking_deadline, 2_000

      assert_receive {^pid,
                      {:error, %{reason: :deadline_exceeded, partial: %{output_checks: nil}}}},
                     2_000

      assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
      delivered = :erlang.trace_delivered(pid)
      assert_receive {:trace_delivered, ^pid, ^delivered}

      refute_received {:trace, ^pid, :call, {Writer, :finish, _}}
      refute_received {:trace, ^pid, :call, {Writer, :output_resolution, _}}

      assert {:ok, %{status: status}} = Continuation.get(store, config.id)
      assert status != :completed
    end
  end

  test "a static Frame 3 delegate accepts lenient compact output and runs its check" do
    store = ets()
    owner = self()

    leaf =
      candidate([:output_repair, :output_schema_format], %TestModel{script: [~s({"code":"17"})]})

    leaf = %{
      leaf
      | output_checks: [
          check: fn output, _ ->
            send(owner, {:checked_child, output})
            :ok
          end
        ]
    }

    root = parent_of(leaf)
    config = config(store, :ephemeral, "delegate")

    assert {:ok, %{output: "parent finished"}} = ExAgent.run(root, "go", continuation: config)
    assert_received {:checked_child, %{"code" => 17}}
    refute_received {:checked_child, _}
  end

  test "Frame 10 and 11 reject the four candidates at workflow and loaded-delegate admission" do
    store = ets()

    tool = %{candidate([:output_repair]) | output_mode: :tool}

    definitions = [
      {tool, :continuation_output_repair}
      | Enum.map(@settings, fn {keys, err} -> {candidate(keys), err} end)
    ]

    for {child, error} <- definitions do
      reason = {:unsupported, error}
      binding = agent_binding("child")
      entry = %{agent: child, binding: binding}
      descriptor = Delegation.new(child, "prompt", [], binding)

      for workflow <- workflows(child) ++ workflows(parent_of(child)) do
        module = workflow.__struct__
        frame = if module == Flow, do: :flow, else: :composition
        config = Map.put(runtime(store, :ephemeral, "workflow"), :policy, ref("policy"))
        assert {:error, %{reason: ^reason}} = module.run(workflow, "go", continuation: config)
        assert {:error, :not_found} = Continuation.get(store, config.id)

        root = ref(workflow.id)
        binding = %{definition: root, policy: ref("policy")}

        assert_raise ArgumentError, Regex.compile!(Atom.to_string(error)), fn ->
          Catalog.new([{root, workflow, binding}])
        end

        assert {:error, ^reason} =
                 Delegation.resolve10(descriptor, entry, nil, %{"prompt" => "go"}, frame)
      end
    end

    refute_received :model_dispatched
  end

  test "catalogues admit the Frame 3 candidates at roots, in delegates and in handoffs" do
    binding = agent_binding("root")
    ref = binding.definition

    for {keys, _} <- @settings do
      child = candidate(keys)

      for agent <- [child, parent_of(child), handoff_to(child)] do
        assert %Catalog{} = Catalog.new([{ref, agent, binding}])
        assert {:ok, %{"id" => "root", "version" => _}} = fingerprint(agent, binding)
      end
    end

    refute_received :model_dispatched
  end

  test "default handoff fingerprints match v3.0.0 byte for byte" do
    child = ExAgent.new(model: "test", output: @schema, output_mode: :prompted)
    parent = handoff_to(child, %TestModel{})
    config = %{policy: ref("policy")}

    assert {:ok,
            %{fingerprint: "66ff01e3ab609c9b45b669b111b662f120eb012b84402ec8c8e7e32a7b3d71ef"}} =
             HandoffCatalog.bind(parent, config)

    assert {:ok, portable} = HandoffCatalog.fingerprint(parent, config)

    assert Record.canonical(portable) ==
             {:ok, ~s(["923ab5b0a7d2421d29246d42e3b69944c97802446ab7b0876c176a34744571a6",{}])}
  end

  @tag :tmp_dir
  test "the deployment lock fingerprints the policy and checks, and rejects invalid loaded definitions",
       %{tmp_dir: dir} do
    keys = [:exagent_catalog_lock, :exagent_background_catalogs]
    previous = Enum.map(keys, &{&1, Application.fetch_env(:exagent, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:exagent, key, value)
        {key, :error} -> Application.delete_env(:exagent, key)
      end)
    end)

    Application.delete_env(:exagent, :exagent_background_catalogs)
    binding = agent_binding("lock")
    ref = binding.definition

    enabled = %{
      candidate([:output_repair, :output_schema_format, :output_checks])
      | output: Invoice
    }

    catalog = Catalog.new([{ref, enabled, binding}])
    path = Path.join(dir, "priv/exagent/catalog.lock")

    select_target(ref, catalog)
    assert {:ok, ^ref} = CatalogLock.write(:exagent, path)
    assert {:ok, ^ref} = CatalogLock.check(:exagent, path)
    before = File.read!(path)

    for changed <- [
          %{enabled | output_repair: :none},
          %{enabled | output_checks: []},
          %{enabled | output_checks: [bad: nil]}
        ] do
      select_target(ref, put_in(catalog.entries[ref].agent, changed))
      assert {:error, {:changed_version, ^ref}} = CatalogLock.check(:exagent, path)
      assert {:error, {:changed_version, ^ref}} = CatalogLock.write(:exagent, path)
      assert File.read!(path) == before
    end

    select_target(ref, catalog)
    Process.put({Invoice, :aliases}, %{note: ["other_alias"]})
    assert {:error, {:changed_version, ^ref}} = CatalogLock.check(:exagent, path)

    Process.put({Invoice, :aliases}, %{note: ["count"]})

    assert_raise ArgumentError, ~r/exagent_field_aliases/, fn ->
      Catalog.new([{ref, enabled, binding}])
    end

    assert {:error, {:changed_version, ^ref}} = CatalogLock.write(:exagent, path)
    assert File.read!(path) == before
  end

  def lock_target(reference, catalog), do: {reference, catalog}
  def authorize(actor, _, _), do: {:ok, actor}

  defp assert_rollback(store, durability) do
    assert {:ok, 1} = Store.format_level(store)
    config = config(store, durability, "rollback")
    {model, tool, opts} = paused_run(config, ~s(Result {"code":"17",}))
    default = ExAgent.new(model: model, output: @schema, output_mode: :prompted, tools: [tool])
    agent = %{default | output_repair: :lenient, output_schema_format: :compact}

    assert {:ok, %{status: :paused, output_checks: nil}} = ExAgent.run(agent, "go", opts)
    ready = approve(config)
    saved = load(config)
    assert frame(saved)["frame_version"] == 3

    assert {:error, %{reason: :continuation_output_changed}} =
             ExAgent.resume(default, ready, opts)

    assert load(config) === saved
    refute_received :approved_tool_executed

    assert {:ok, %{output: %{"code" => 17}, request_count: 2, output_repair: repair}} =
             ExAgent.resume(agent, ready, opts)

    assert repair == %{
             kinds: [:surrounding_text, :trailing_comma, :string_to_integer],
             repair_version: 1
           }

    assert_received :approved_tool_executed
    refute_received :approved_tool_executed
    assert {:ok, 1} = Store.format_level(store)
    assert Store.Format.latest() == 1
  end

  defp assert_tool_rollback(store, durability) do
    assert {:ok, 1} = Store.format_level(store)

    for scope <- [:root, :delegate] do
      config = config(store, durability, "tool-#{scope}")

      answer = %ToolCall{
        tool_name: "invoice",
        tool_call_id: "invoice",
        args: %{"observation" => "recorded", "count" => "17"}
      }

      {model, approve_tool, opts} = paused_run(config, {:tool_calls, [answer]})
      output = Output.tool(Invoice, name: "invoice")

      output =
        if scope == :delegate do
          Output.function("invoice", Invoice, fn %Invoice{note: note, count: count}, _ ->
            {:ok, %{"note" => note, "count" => count}}
          end)
        else
          output
        end

      default = ExAgent.new(model: model, output: [output, :text], tools: [approve_tool])
      enabled = %{default | output_repair: :lenient}
      params = Loop.parameters(enabled, [])
      assert {:ok, descriptor} = Frame.output_descriptor(params)
      assert {:ok, legacy} = Frame.output_descriptor(Loop.parameters(default, []))
      assert legacy == Map.delete(descriptor, "policy")

      assert {:ok, aliases_digest} = Record.digest(params.output_tool_aliases)

      assert %{
               "version" => 1,
               "repair" => "lenient",
               "repair_version" => 1,
               "aliases" => ^aliases_digest
             } = descriptor["policy"]

      {agent, rollback} =
        if scope == :root do
          {enabled, default}
        else
          permissions = Keyword.take(opts, [:permissions])
          {parent_of(enabled, permissions), parent_of(default, permissions)}
        end

      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
      ready = approve(config)
      saved = load(config)
      root = frame(saved)
      assert root["frame_version"] == 3

      frame =
        if scope == :root do
          root
        else
          [%{"frame" => child}] = Map.values(root["children"])
          child
        end

      assert {:ok, digest} = Frame.output_fingerprint(params)
      assert frame["output_fingerprint"] == digest

      assert {:error, %{reason: :continuation_output_changed}} =
               ExAgent.resume(rollback, ready, opts)

      assert load(config) === saved
      refute_received :approved_tool_executed

      if scope == :root do
        Process.put({Invoice, :aliases}, %{note: ["another_name"]})

        assert {:error, %{reason: :continuation_output_changed}} =
                 ExAgent.resume(agent, ready, opts)

        Process.delete({Invoice, :aliases})
        assert load(config) === saved
      end

      assert {:ok, %{status: :succeeded} = result} = ExAgent.resume(agent, ready, opts)

      if scope == :root do
        assert %Invoice{note: "recorded", count: 17} = result.output
        assert result.output_name == "invoice"

        assert result.output_repair == %{
                 kinds: [:field_alias, :string_to_integer],
                 repair_version: 1
               }

        assert ^answer =
                 Enum.find(
                   Message.parts(result.messages),
                   &match?(%ToolCall{tool_name: "invoice"}, &1)
                 )
      else
        assert result.output == "parent finished"

        assert [%{"note" => "recorded", "count" => 17}] =
                 for(
                   %ToolReturn{tool_name: "delegate", content: data} <-
                     Message.parts(result.messages),
                   do: data
                 )
      end

      assert_received :approved_tool_executed
      refute_received :approved_tool_executed
      assert {:ok, %{status: :completed}} = Continuation.get(store, config.id)
    end

    assert {:ok, 1} = Store.format_level(store)
    assert Store.Format.latest() == 1
  end

  defp assert_union_resume(store, durability) do
    config = config(store, durability, "union")
    note = ~s(dijo "hola" hoy)

    raw =
      "Result:\n```json\n" <>
        ~s({"invoice":{/* comment */"observation":"#{note}","count":"17","enabled":" TRUE ","details":"first\nsecond","status":"READY",}}) <>
        "\n```"

    {model, tool, opts} = paused_run(config, raw)
    union = [Output.tool(Invoice, name: "invoice", description: "An invoice"), @schema]

    agent =
      ExAgent.new(
        model: model,
        output: union,
        output_mode: :prompted,
        output_repair: :lenient,
        output_schema_format: :compact,
        output_checks: [review: {:pure, fn %Invoice{count: 17} -> {:fail, "manual review"} end}],
        tools: [tool]
      )

    assert {:ok, %{status: :paused, output_checks: nil}} = ExAgent.run(agent, "go", opts)
    ready = approve(config)

    assert {:ok,
            %{
              output: %Invoice{
                note: ^note,
                count: 17,
                enabled: true,
                details: "first\nsecond",
                status: :ready
              },
              output_name: "invoice",
              output_checks: %{review: %{status: :failed, message: "manual review"}},
              output_repair: %{repair_version: 1, kinds: kinds}
            }} = ExAgent.resume(agent, ready, opts)

    assert kinds == [
             :markdown_fence,
             :surrounding_text,
             :comments,
             :trailing_comma,
             :unescaped_control_chars,
             :unescaped_quotes,
             :field_alias,
             :string_to_integer,
             :string_to_boolean,
             :enum_normalization
           ]

    assert_received :approved_tool_executed
    refute_received :approved_tool_executed
    refute Jason.encode!(load(config)) =~ "manual review"
  end

  defp paused_run(config, raw) do
    owner = self()

    tool =
      Tool.new(
        name: "approve",
        call: fn _, _ ->
          send(owner, :approved_tool_executed)
          "approved"
        end
      )

    call = %ToolCall{tool_name: "approve", tool_call_id: "approval", args: %{}}
    model = %TestModel{script: [{:tool_calls, [call]}, raw]}
    opts = [continuation: config, permissions: Permissions.new!(rules: [{"approve", :ask}])]
    {model, tool, opts}
  end

  defp approve(config) do
    assert {:ok, [approval]} = Continuation.pending(config.store, config.id)

    assert {:ok, %{continuation: ready}} =
             Continuation.decide(config.store, approval, :approve, @auth)

    ready
  end

  defp recover(config, record) do
    wait = max(0, record["execution"]["lease_until"] - System.system_time(:millisecond) + 5)
    Process.sleep(wait)

    opts =
      [record_id: record["record_id"], revision: record["revision"], operation_id: "lost-output"] ++
        @auth

    assert {:ok, %{status: :ready, continuation: ready}} =
             Continuation.recover(config.store, config.id, opts)

    ready
  end

  defp load(config) do
    assert {:ok, record} = Store.load_record(config.store, :agent, config.id)
    record
  end

  defp frame(record), do: get_in(record, ~w(execution progress runtime))

  defp ets do
    start_supervised!({Store.ETS, name: __MODULE__})
    Store.scoped({Store.ETS, __MODULE__}, "f7-output")
  end

  defp postgres do
    table = "f7_output_#{System.unique_integer([:positive])}"
    assert :ok = Store.Postgres.migrate(TestRepo, table)
    on_exit(fn -> TestRepo.query!("DROP TABLE #{table} CASCADE") end)
    Store.scoped({Store.Postgres, {TestRepo, table: table}}, "f7-output")
  end

  defp config(store, durability, id),
    do: Map.merge(runtime(store, durability, id), agent_binding("root"))

  defp runtime(store, durability, id) do
    %{id: id, store: store, durability: durability, lease_ms: 1_000, expires_at: nil}
  end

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

  defp candidate(keys, model \\ model()) do
    all = [
      output_repair: :lenient,
      output_schema_format: :compact,
      output_checks: [review: {:pure, fn _ -> :ok end}]
    ]

    output =
      if :output in keys,
        do: [Output.tool(@schema, name: "a"), Output.tool(@schema, name: "b")],
        else: @schema

    ExAgent.new([model: model, output: output, output_mode: :prompted] ++ Keyword.take(all, keys))
  end

  defp parent_of(child, opts \\ []) do
    tool =
      Coordination.delegation_tool(
        child,
        [name: "delegate", continuation: agent_binding("child")] ++ opts
      )

    call = %ToolCall{tool_name: "delegate", tool_call_id: "delegate", args: %{"prompt" => "go"}}
    model = model({:tool_calls, [call]})
    ExAgent.new(model: %{model | script: model.script ++ ["parent finished"]}, tools: [tool])
  end

  defp handoff_to(child, model \\ model()) do
    target = Handoff.new(id: "next", description: "Finish the turn", agent: child)
    ExAgent.new(model: model, handoffs: [target])
  end

  defp workflows(agent) do
    step =
      Map.merge(agent_binding("step"), %{
        id: "step",
        agent: agent,
        output_ref: ref("output")
      })

    [
      Composition.new(id: "composition", version: "1", steps: [step]),
      Flow.new(id: "flow", version: "1", kind: :parallel, steps: [step])
    ]
  end

  defp fingerprint(agent, binding) do
    Catalog.fingerprint(
      id: binding.definition["id"],
      agent: agent,
      policy: binding.policy,
      model_ref: binding.model_ref,
      model_codec: binding.model_codec
    )
  end

  defp model(response \\ "done") do
    owner = self()

    %TestModel{
      script: [
        fn ->
          send(owner, :model_dispatched)
          response
        end
      ]
    }
  end

  defp select_target(ref, catalog) do
    Application.put_env(
      :exagent,
      :exagent_catalog_lock,
      {__MODULE__, :lock_target, [ref, catalog]}
    )
  end

  defp ref(id), do: %{"id" => id, "version" => "1"}
end
