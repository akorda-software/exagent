defmodule ExAgent.CatalogTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Continuation, Server, Store, TestRepo, Tool}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test

  defmodule SummaryStore do
    @behaviour Store

    @impl true
    defdelegate save_agent_snapshot(table, snapshot), to: Store.ETS
    @impl true
    defdelegate load_agent_snapshot(table, id), to: Store.ETS
    @impl true
    defdelegate list_agent_snapshots(table), to: Store.ETS
    @impl true
    defdelegate delete_agent_snapshot(table, id), to: Store.ETS
    @impl true
    defdelegate capabilities(table), to: Store.ETS
    @impl true
    defdelegate load_record(table, key), to: Store.ETS
    @impl true
    defdelegate transition(table, key, expected, command), to: Store.ETS

    @impl true
    def scan_records(table, namespace, %{projection: :headers} = query) do
      with {:ok, %{headers: headers} = page} <- Store.ETS.scan_records(table, namespace, query) do
        summaries =
          Enum.map(headers, &Map.take(&1, [:id, :revision, :updated_at, :status, :pending]))

        {:ok, %{page | headers: summaries}}
      end
    end

    def scan_records(table, namespace, query), do: Store.ETS.scan_records(table, namespace, query)
  end

  setup do
    %{namespace: "catalog-#{System.unique_integer([:positive])}"}
  end

  test "resolves an exact reference, including the saved leaf's policy and model" do
    {old, old_agent, old_binding} = entry("1")
    {new, new_agent, _} = newer = entry("2")
    catalog = Catalog.new([{old, old_agent, old_binding, old_agent.tools}, newer])

    assert {:ok, %{agent: ^old_agent, binding: ^old_binding, tools: %{"review" => %Tool{}}}} =
             Catalog.resolve(catalog, old)

    assert {:ok, %{agent: ^new_agent}} = Catalog.resolve(catalog, new)
    assert {:ok, %{binding: ^old_binding}} = Catalog.resolve(catalog, old_binding)

    assert {:error, {:definition_incompatible, :policy}} =
             Catalog.resolve(catalog, %{old_binding | policy: ref("policy", "2")})

    assert {:error, {:definition_incompatible, :model_ref}} =
             Catalog.resolve(catalog, %{old_binding | model_ref: ref("model", "2")})

    absent = ref("agent", "3")
    assert {:error, {:definition_unavailable, ^absent}} = Catalog.resolve(catalog, absent)

    assert_raise ArgumentError, ~r/:definition/, fn -> Catalog.new([newer, newer]) end

    assert_raise ArgumentError, ~r/:binding/, fn ->
      Catalog.new([{new, old_agent, old_binding}])
    end
  end

  test "a catalog can resume derived and explicit host bindings", %{namespace: namespace} do
    call = %ToolCall{tool_name: "review_note", tool_call_id: "call", args: %{"note" => "old"}}

    tool =
      Tool.new(
        name: "review_note",
        description: "Return a note after approval",
        requires_approval: true,
        parameters_json_schema: %{
          "type" => "object",
          "properties" => %{"note" => %{"type" => "string"}},
          "required" => ["note"]
        },
        call: fn _, %{"note" => note} -> {:ok, note} end
      )

    agent = ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "resumed"]}, tools: [tool])

    codec = %{
      dump: fn model -> {:ok, %{"index" => model.index}} end,
      load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
    }

    fixed = ref("chat", "1")

    binding = %{
      policy: ref("chat-policy", "1"),
      model_ref: ref("chat-model", "1"),
      model_codec: codec
    }

    assert {:ok, derived} =
             Catalog.fingerprint([id: "chat", agent: agent] ++ Map.to_list(binding))

    entries = [
      {derived, agent, Map.put(binding, :definition, derived)},
      {fixed, agent, %{definition: fixed, policy: fixed, model_ref: fixed, model_codec: codec}}
    ]

    catalog = Catalog.new(entries)
    store = Store.scoped(:ets, namespace)

    for {reference, _, _} = entry <- entries do
      config = runtime(store, reference["version"], :ephemeral)
      ready = config |> pause(entry) |> approve(store)

      assert {:ok, %{output: "resumed"}} = ExAgent.resume(catalog, ready, continuation: config)

      assert {:ok, %{status: :completed, definition: ^reference}} =
               Continuation.get(store, config.id)
    end
  end

  test "resume checks the exact ready revision before dispatch and streams the same version",
       %{namespace: namespace} do
    store = Store.scoped(:ets, namespace)
    {old, _, _} = older = entry("1")
    newer = entry("2")
    catalog = Catalog.new([older, newer])
    only_new = Catalog.new([newer])

    for id <- ["sync", "stream"] do
      config = runtime(store, id, :ephemeral)
      ready = pause(config, older) |> approve(store)

      assert {:error, %ExAgent.RunError{reason: :continuation_conflict}} =
               ExAgent.resume(only_new, %{ready | revision: ready.revision - 1},
                 continuation: config
               )

      assert {:error,
              %ExAgent.RunError{
                reason: {:definition_unavailable, ^old},
                partial: %{request_count: 0, usage_status: :unknown}
              }} = ExAgent.resume(only_new, ready, continuation: config)

      assert {:ok, %{status: :approved, definition: ^old}} = Continuation.get(store, id)
      refute_received {:dispatched, _}

      result =
        case id do
          "sync" ->
            ExAgent.resume(catalog, ready, continuation: config)

          "stream" ->
            stream = ExAgent.resume_stream(catalog, ready, continuation: config)
            refute_received {:dispatched, _}
            assert {:result, value} = Enum.to_list(stream) |> List.last()
            {:ok, value}
        end

      assert {:ok, %{output: "done 1"}} = result
      assert_received {:dispatched, "1"}
      refute_received {:dispatched, _}
    end
  end

  for {module, kind, options} <- [
        {Composition, :composition, []},
        {Flow, :flow, [kind: :parallel]}
      ] do
    @workflow module
    @kind kind
    @workflow_options options

    test "#{kind} uses the saved workflow and delegate versions", %{namespace: namespace} do
      store = Store.scoped(:ets, namespace)
      {old, child, child_binding} = entry("1")
      child = %{child | max_payload_bytes: 16_384}
      newer = entry("2")

      tool =
        ExAgent.Coordination.delegation_tool(
          fn _, _ -> flunk("catalogue must resolve the delegate") end,
          name: "delegate",
          continuation: child_binding
        )

      call = %ToolCall{
        tool_name: "delegate",
        tool_call_id: "delegate",
        args: %{"prompt" => "review"}
      }

      agent =
        ExAgent.new(
          model: %Test{script: [{:tool_calls, [call]}, "parent done"]},
          tools: [tool],
          max_payload_bytes: 16_384
        )

      step =
        %{child_binding | definition: ref("parent", "1")}
        |> Map.merge(%{id: "parent", agent: agent, output_ref: ref("output", "1")})

      module = @workflow
      kind = @kind
      opts = [id: "workflow", version: "1", steps: [step]] ++ @workflow_options
      definition = module.new(opts)
      next_definition = module.new(Keyword.put(opts, :version, "2"))
      context = runtime(store, "run", :ephemeral) |> Map.put(:policy, ref("workflow-policy", "1"))
      root = ref("workflow", "1")
      next = ref("workflow", "2")

      catalog =
        Catalog.new([
          {old, child, child_binding},
          newer,
          {root, definition, %{definition: root, policy: context.policy}},
          {next, next_definition, %{definition: next, policy: context.policy}}
        ])

      assert {:ok, %{status: :paused}} =
               module.run(definition, "root",
                 continuation: context,
                 delegate_definitions: catalog
               )

      assert {:ok, %{open: 1, groups: groups}} = Continuation.census(store)

      assert Enum.sort(Enum.map(groups, &{&1.definition["id"], &1.kind, &1.count})) ==
               [{"agent", :agent, 1}, {"parent", :agent, 1}, {"workflow", kind, 1}]

      assert {:ok, [request]} = Continuation.pending(store, "run")
      reference = approve(request, store)

      assert {:ok, %{continuation: ^reference, definition: ^root, kind: ^kind} = saved} =
               Continuation.get(store, "run")

      assert {:ok, %{workflow: ^definition}} = Catalog.resolve(catalog, saved)

      assert {:error, %ExAgent.RunError{reason: {:definition_unavailable, ^old}}} =
               module.resume(definition, reference,
                 continuation: context,
                 delegate_definitions: Catalog.new([newer])
               )

      refute_received {:dispatched, _}

      assert {:ok, %{status: :succeeded}} =
               module.resume(definition, reference,
                 continuation: context,
                 delegate_definitions: catalog
               )

      assert_received {:dispatched, "1"}
      assert {:ok, %{open: 0, groups: []}} = Continuation.census(store)
    end
  end

  test "a catalogue rejects a changed tool under the same reference before approving",
       %{namespace: namespace} do
    store = Store.scoped(:ets, namespace)
    {ref, agent, binding} = version = entry("1")
    [tool] = agent.tools
    changed = %{agent | tools: [%{tool | description: "different"}]}
    bad = Catalog.new([{ref, changed, binding, [tool]}])
    good = Catalog.new([version])
    request = pause(runtime(store, "chat", :ephemeral), version)
    opts = [catalog: bad, actor: :test, authorize: fn :test, :approve, _ -> {:ok, "test"} end]

    assert {:error, {:definition_incompatible, :tools}} =
             Continuation.decide(store, request, :approve, opts)

    assert {:ok, %{status: :pending, revision: revision}} = Continuation.get(store, "chat")
    assert revision == request.revision
    refute_received {:dispatched, _}

    assert {:ok, %{status: :approved}} =
             Continuation.decide(store, request, :approve, Keyword.put(opts, :catalog, good))
  end

  test "Server uses its configured catalogue for decisions", %{namespace: namespace} do
    {adapter, durability} = adapter(:ets)
    store = Store.scoped(adapter, namespace)
    {ref, agent, binding} = version = entry("1")
    [tool] = agent.tools
    changed = %{agent | tools: [%{tool | description: "different"}]}
    bad = Catalog.new([{ref, changed, binding}])
    request = pause(runtime(store, "chat", durability), version)

    server_opts = [
      agent: agent,
      namespace: namespace,
      agent_id: "chat",
      store: adapter,
      continuation:
        Map.merge(binding, Map.drop(runtime(store, "chat", durability), [:store, :id]))
    ]

    assert_raise ArgumentError,
                 ~r/unknown or duplicate Server options: \[:continuation_catalog\]/,
                 fn ->
                   Server.start_link([continuation_catalog: bad] ++ server_opts)
                 end

    args = %{"edited" => true}
    authority = [actor: :test, authorize: fn :test, :edit, %{args: ^args} -> {:ok, "test"} end]
    decision = {:approve, args: args}
    server = start_supervised!({Server, server_opts})

    assert_raise ArgumentError, ~r/missing required Continuation.decide options: \[:tool\]/, fn ->
      Server.decide(server, request, decision, authority)
    end

    assert Process.alive?(server)
    stop_supervised!({:exagent_server, "chat"})
    server = start_supervised!({Server, [catalog: bad] ++ server_opts})

    assert {:error, {:definition_incompatible, :tools}} =
             Server.decide(server, request, decision, authority)

    assert {:ok, %{status: :pending, revision: revision}} = Continuation.get(store, "chat")
    assert revision == request.revision
    refute_received {:dispatched, _}

    stop_supervised!({:exagent_server, "chat"})
    server = start_supervised!({Server, [catalog: Catalog.new([version])] ++ server_opts})

    assert {:ok, %{status: :approved}} =
             Server.decide(server, request, decision, [catalog: bad] ++ authority)
  end

  test "opening an adopted Server names the missing catalogue option", %{namespace: namespace} do
    Process.flag(:trap_exit, true)
    {adapter, durability} = adapter(:ets)
    store = Store.scoped(adapter, namespace)
    config = runtime(store, "conversation", durability)
    older = entry("1")
    {definition, agent, binding} = entry("2")
    agent = %{agent | model: %Test{script: ["done 2"]}}
    newer = {definition, agent, binding}
    catalog = Catalog.new([older, newer])
    ref = pause(config, older) |> approve(store)
    assert {:ok, _} = ExAgent.resume(catalog, ref, continuation: config)

    assert {:ok, %{record_id: record_id, revision: revision}} = Continuation.get(store, config.id)

    assert {:ok, _} =
             Continuation.adopt(store, config.id, catalog,
               definition: definition,
               record_id: record_id,
               revision: revision,
               operation_id: "adopt",
               actor: :test,
               authorize: fn :test, :adopt, _ -> {:ok, "test"} end
             )

    opts = [
      agent: agent,
      namespace: namespace,
      agent_id: config.id,
      store: adapter,
      continuation: Map.merge(binding, Map.drop(config, [:store, :id]))
    ]

    assert {:error, {:restore_failed, {:adopted_definition_requires, :catalog}}} =
             Server.start_link(opts)

    server = start_supervised!({Server, [catalog: catalog] ++ opts})
    assert {:ok, %{output: "done 2"}} = Server.chat(server, "after adoption")
  end

  test "adoption keeps the settled effect history and fences the next start",
       %{namespace: namespace} do
    store = Store.scoped(:ets, namespace)
    config = runtime(store, "conversation", :ephemeral)
    {older_ref, old_agent, old_binding} = older = entry("1")
    {new_ref, _, _} = newer = entry("2")
    catalog = Catalog.new([older, newer])
    ref = pause(config, older) |> approve(store)
    assert {:ok, _} = ExAgent.resume(catalog, ref, continuation: config)
    assert_received {:dispatched, "1"}

    assert {:ok, %{record: settled, effects: effects}} =
             Continuation.get(store, config.id, diagnostics: true)

    opts = [
      definition: new_ref,
      record_id: settled["record_id"],
      revision: settled["revision"],
      operation_id: "adoption",
      actor: :test,
      diagnostics: true
    ]

    assert {:error, :unauthorized} =
             Continuation.adopt(store, config.id, catalog, [
               {:authorize, fn _, _, _ -> :deny end} | opts
             ])

    assert {:ok, %{groups: [%{definition: ^older_ref}]}} =
             Continuation.census(store, include_closed: true)

    opts = [
      {:authorize, fn :test, :adopt, %{payload: %{"definition" => ^new_ref}} -> {:ok, "test"} end}
      | opts
    ]

    assert {:ok, %{record: adopted, receipt: %{"operation" => "adopt"}}} =
             Continuation.adopt(store, config.id, catalog, opts)

    assert adopted["snapshot"] == settled["snapshot"]
    assert adopted["execution"] == settled["execution"]
    assert {:ok, %{replayed: true}} = Continuation.adopt(store, config.id, catalog, opts)
    assert {:ok, %{effects: ^effects}} = Continuation.get(store, config.id)

    assert {:ok, %{groups: [%{definition: ^new_ref}]}} =
             Continuation.census(store, include_closed: true)

    assert {:error,
            %ExAgent.RunError{
              reason: {:continuation_checkpoint_failed, :continuation_adoption_required}
            }} =
             ExAgent.run(old_agent, "stale", continuation: Map.merge(config, old_binding))

    refute_received {:dispatched, _}

    assert {:ok, %{phase: :closing}} = ExAgent.Retention.Subject.access(store, config.id, :fence)

    assert {:error, :subject_erased} =
             Continuation.adopt(
               store,
               config.id,
               catalog,
               Keyword.merge(opts, operation_id: "after-fence", revision: adopted["revision"])
             )

    assert {:ok, receipt} = ExAgent.Retention.erase(store, config.id, [])
    assert %{journal: :deleted, tombstone: :sealed} = Map.new(receipt)

    assert {:ok, %{open: 0, closed: 0, groups: []}} =
             Continuation.census(store, include_closed: true)
  end

  for backend <- [:ets, :inline, :segments] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} census groups open journal headers and Doctor reports missing bindings",
         %{namespace: namespace, backend: backend} do
      {adapter, durability} = adapter(backend)
      store = Store.scoped(adapter, namespace)
      other = Store.scoped(adapter, namespace <> "-outside")
      {old, _, old_binding} = older = entry("1")
      {new, _, new_binding} = newer = entry("2")

      pause(runtime(store, "a", durability), older)
      pause(runtime(store, "b", durability), older) |> approve(store)
      pause(runtime(store, "c", durability), newer)
      pause(runtime(other, "a", durability), older)

      config = runtime(store, "z-finished", durability)
      ready = pause(config, newer) |> approve(store)
      assert {:ok, _} = ExAgent.resume(Catalog.new([newer]), ready, continuation: config)
      assert_received {:dispatched, "2"}

      first = %{
        kind: :agent,
        definition: old,
        policy: old_binding.policy,
        model_ref: old_binding.model_ref,
        count: 2,
        statuses: %{approved: 1, pending: 1}
      }

      second = %{
        kind: :agent,
        definition: new,
        policy: new_binding.policy,
        model_ref: new_binding.model_ref,
        count: 1,
        statuses: %{pending: 1}
      }

      assert {:ok, %{open: 3, unclassified: 0, groups: [^first, ^second]}} =
               Continuation.census(store, page_size: 1)

      assert {:ok, %{open: 4, closed: 1, unclassified: 0}} =
               Continuation.census([store, other, store], page_size: 1, include_closed: true)

      assert {:ok, %{items: [summary | _]}} = Continuation.list_runs(store)
      assert map_size(summary) == 5

      assert %{status: :warning, required: false, details: %{missing: [^first]}} =
               doctor(store, Catalog.new([newer]))

      assert %{status: :ok, required: false} = doctor(store, Catalog.new([older, newer]))
    end
  end

  test "census and Doctor flag a custom Store's summaries without version references",
       %{namespace: namespace} do
    start_supervised!({Store.ETS, name: SummaryStore})
    store = Store.scoped({SummaryStore, SummaryStore}, namespace)
    version = entry("1")
    pause(runtime(store, "a", :ephemeral), version)

    assert {:ok, %{items: [%{id: "a", status: :pending}], cursor: nil}} =
             Continuation.list_runs(store)

    assert {:ok, %{open: 1, closed: 0, unclassified: 1, groups: []}} =
             Continuation.census(store)

    assert %{status: :unverified, action: action, details: %{unclassified: 1}} =
             doctor(store, Catalog.new([version]))

    assert action =~ "saved version references"
  end

  @tag :postgres
  test "an imported 2.x journal needs a header backfill before it can be classified",
       %{namespace: namespace} do
    {{Store.Postgres, config} = adapter, durability} = adapter(:inline)
    {_, opts} = config
    table = Keyword.fetch!(opts, :table)
    store = Store.scoped(adapter, namespace)
    {ref, _, _} = version = entry("1")
    pause(runtime(store, "a", durability), version)

    # Enrollment adds a NULL projection to journals written by 2.x.
    assert %{rows: [[key]]} =
             TestRepo.query!(
               "UPDATE #{table} SET continuation_header = NULL WHERE continuation_header IS NOT NULL RETURNING key"
             )

    assert {:error, :run_header_missing} = Continuation.list_runs(store)
    assert {:error, :run_header_missing} = Continuation.census(store)

    assert {:error, {:run_header_missing, %{namespace: ^namespace, id: "a"}}} =
             Store.Postgres.verify_run_headers(config)

    catalog = Catalog.new([version])
    assert %{status: :unverified, action: action} = doctor(store, catalog)
    assert action =~ "Rebuild run headers"
    assert :ok = Store.Postgres.rebuild_run_headers(config)
    assert :ok = Store.Postgres.verify_run_headers(config)
    assert %{status: :ok} = doctor(store, catalog)
    assert {:ok, %{items: [%{id: "a", status: :pending}]}} = Continuation.list_runs(store)

    # The catalogue census reads the projection without opening the journal.
    TestRepo.query!("UPDATE #{table} SET data = $1 WHERE key = $2", [
      ~s({"record_version":1}),
      key
    ])

    assert {:error, _} = Continuation.get(store, "a")

    assert {:ok, %{open: 1, unclassified: 0, groups: [%{definition: ^ref, count: 1}]}} =
             Continuation.census(store)
  end

  defp doctor(store, catalog) do
    ExAgent.Mix.Doctor.report(:exagent,
      model: "test",
      store: store,
      catalog: catalog,
      check_catalog: true
    )
    |> Map.fetch!(:checks)
    |> Enum.find(&(&1.id == "store.catalog"))
  end

  defp adapter(:ets), do: {:ets, :ephemeral}

  defp adapter(backend) do
    table = "catalog_#{System.unique_integer([:positive])}"
    config = {TestRepo, table: table, segments: backend == :segments}
    :ok = Store.Postgres.migrate(TestRepo, table)

    if backend == :segments do
      Enum.each(Store.Postgres.migration_sql(:up, table: table, version: 3), &TestRepo.query!/1)
    end

    on_exit(fn -> TestRepo.query!("DROP TABLE #{table} CASCADE") end)
    {{Store.Postgres, config}, :durable}
  end

  defp entry(version) do
    owner = self()

    tool =
      Tool.new(
        name: "review",
        requires_approval: true,
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, {:dispatched, version})
          {:ok, version}
        end
      )

    call = %ToolCall{tool_name: "review", tool_call_id: "call", args: %{}}

    agent =
      ExAgent.new(model: %Test{script: [{:tool_calls, [call]}, "done #{version}"]}, tools: [tool])

    definition = ref("agent", version)

    codec = %{
      dump: fn m -> {:ok, %{"index" => m.index}} end,
      load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
    }

    {definition, agent,
     %{
       definition: definition,
       policy: ref("policy", version),
       model_ref: ref("model", version),
       model_codec: codec
     }}
  end

  defp pause(config, {_, agent, binding}) do
    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent, "review", continuation: Map.merge(config, binding))

    assert {:ok, [request]} = Continuation.pending(config.store, config.id)
    request
  end

  defp approve(request, store) do
    assert {:ok, %{continuation: ref}} =
             Continuation.decide(store, request, :approve,
               actor: :test,
               authorize: fn :test, :approve, _ -> {:ok, "test"} end
             )

    ref
  end

  defp runtime(store, id, durability),
    do: %{id: id, store: store, durability: durability, lease_ms: 60_000, expires_at: nil}

  defp ref(id, version), do: %{"id" => id, "version" => version}
end
