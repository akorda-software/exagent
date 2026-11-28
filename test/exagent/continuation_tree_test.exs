defmodule ExAgent.ContinuationTreeTest do
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Coordination, Permissions, Store, TestRepo, Tool}
  alias ExAgent.Continuation.{Deferral, Record, Transition}
  alias ExAgent.Message.{Part, Response}

  defmodule BoundModel do
    @behaviour ExAgent.Model
    defstruct [:binding, script: [], index: 0]
    def model_name(_), do: "test"
    def system(_), do: "test"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}
    def validate_resume(_, _, _, _), do: :ok
    def continuation_binding(model), do: {:ok, model.binding}

    def request(model, messages, settings, params) do
      {:ok, response, next} =
        ExAgent.Models.Test.request(
          %ExAgent.Models.Test{script: model.script, index: model.index},
          messages,
          settings,
          params
        )

      {:ok, response, %{model | index: next.index}}
    end
  end

  defmodule Legacy do
    @behaviour ExAgent.Capability
    def before_tool_execute(_cap, _ctx, call), do: call
  end

  defmodule PrepareDelegation do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def before_tool_call(cap, %Part.ToolCall{tool_name: "delegate"} = call, _ctx) do
      send(cap.owner, :delegate_prepared)
      {:ok, %{call | args: %{"prompt" => "prepared task"}}}
    end
  end

  defmodule RefuseChildTool do
    use ExAgent.Capability

    @impl true
    def before_tool_call(_, %Part.ToolCall{tool_name: "child_deferred"}, _),
      do: {:error, :preparation_refused}

    def before_tool_call(_, call, _), do: {:ok, call}
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "tree")}
  end

  for backend <- [:ets, :postgres] do
    @tag backend
    test "a parent reports a confirmed child rejection before dispatch on #{backend}", context do
      {root, config, reason} = refusing_tree(unquote(backend), context.store, [])

      assert {:error, %ExAgent.RunError{reason: ^reason, partial: partial}} =
               ExAgent.run(root, "parent task", continuation: config)

      assert %{request_count: 3, tool_calls: 3} = partial
      refute Record.unresolved?(rejected_child_execution(config))
      refute_received :child_deferred
    end

    @tag backend
    test "a child with a rejected call and an unconfirmed write stays uncertain on #{backend}",
         context do
      write = killed_write(self())

      {root, config, _} = refusing_tree(unquote(backend), context.store, [write])

      assert_unconfirmed_write(root, config)
    end

    for level <- [:root, :nested] do
      @tag backend
      test "a sibling delegate's unconfirmed write at #{level} blocks a clean rejection on #{backend}",
           context do
        write = killed_write(self())
        sibling = batch_agent([write], [call(write.name, "write")])

        {root, config, _} =
          refusing_tree(unquote(backend), context.store, [], fn leaf ->
            parent = delegating_agent([{"leaf", leaf}, {"sibling", sibling}])
            if unquote(level) == :root, do: parent, else: delegating_agent([{"child", parent}])
          end)

        assert_unconfirmed_write(root, config)
      end
    end

    @tag backend
    test "an intermediate delegate's own unconfirmed write blocks a clean rejection on #{backend}",
         context do
      write = killed_write(self())

      {root, config, _} =
        refusing_tree(unquote(backend), context.store, [], fn leaf ->
          child = delegating_agent([{"leaf", leaf}], [write], [call(write.name, "write")])
          delegating_agent([{"child", child}])
        end)

      assert_unconfirmed_write(root, config)
    end

    @tag backend
    test "an open deferral in the rejecting child blocks a clean rejection on #{backend}",
         context do
      deferred = external_deferral(self())
      {root, config, _} = refusing_tree(unquote(backend), context.store, [deferred])

      assert_open_deferral(root, config)
    end

    @tag backend
    test "an open deferral in a sibling delegate blocks a clean rejection on #{backend}",
         context do
      deferred = external_deferral(self())
      sibling = batch_agent([deferred], [call(deferred.name, "defer")])

      {root, config, _} =
        refusing_tree(unquote(backend), context.store, [], fn leaf ->
          delegating_agent([{"leaf", leaf}, {"sibling", sibling}])
        end)

      assert_open_deferral(root, config)
    end
  end

  defp killed_write(owner) do
    Tool.new(
      name: "child_write",
      effect: :write,
      call: fn _, _ ->
        send(owner, :child_write)
        Process.exit(self(), :kill)
      end
    )
  end

  defp external_deferral(owner) do
    Tool.new(
      name: "external_job",
      effect: :write,
      call: fn _, _ ->
        send(owner, :external_job_started)
        {:defer, %{"job" => "1"}}
      end
    )
  end

  defp assert_unconfirmed_write(root, config) do
    assert {:error, %ExAgent.RunError{reason: :execution_uncertain}} =
             ExAgent.run(root, "parent task", continuation: config)

    execution = rejected_child_execution(config)
    assert Record.unresolved?(execution)

    assert [
             %{
               "state" => "running",
               "intent" => %{"payload" => %{"phase" => "dispatch"}},
               "outcome" => nil
             }
           ] =
             Enum.filter(
               Map.values(execution["effects"]),
               &(&1["intent"]["call_id"] == "write")
             )

    assert_received :child_write
    refute_received :child_write
    refute_received :child_deferred
  end

  defp assert_open_deferral(root, config) do
    assert {:error, %ExAgent.RunError{reason: :execution_uncertain}} =
             ExAgent.run(root, "parent task", continuation: config)

    execution = rejected_child_execution(config)
    refute Record.unresolved?(execution)

    assert [
             {_,
              %{
                "state" => "confirmed",
                "intent" => %{
                  "payload" => %{"phase" => "dispatch", "tool_name" => "external_job"}
                },
                "outcome" => %{"status" => "deferred", "data" => %{"kind" => "external"}}
              }}
           ] = Deferral.open(execution)

    assert_received :external_job_started
    refute_received :external_job_started
    refute_received :child_deferred
  end

  test "a confirmed unknown child outcome reports uncertainty after the claim is released",
       %{store: store} do
    write =
      Tool.new(name: "child_write", effect: :write, call: fn _, _ -> {:unknown, :lost_ack} end)

    {root, config, _} = refusing_tree(:ets, store, [write])

    assert {:error, %ExAgent.RunError{reason: :execution_uncertain}} =
             ExAgent.run(root, "parent task", continuation: config)

    assert {:ok, %{status: :uncertain, effects: effects}} = Continuation.get(store, config.id)

    assert %{state: :uncertain, effect: :write} =
             Enum.find(effects, &(&1.tool_name == write.name))

    refute_received :child_deferred
  end

  defp refusing_tree(backend, store, sibling_tools, build_tree \\ &nested_refusing_tree/1) do
    {store, durability, capabilities, reason} =
      case backend do
        :ets ->
          {store, :ephemeral, [RefuseChildTool],
           {:capability_failed, RefuseChildTool, :before_tool_call, :preparation_refused}}

        :postgres ->
          {deferral_store(false), :durable, [], {:store_migration_required, 7}}
      end

    owner = self()

    blocked =
      Tool.new(
        name: "child_deferred",
        requires_deferral: true,
        call: fn _, _ ->
          send(owner, :child_deferred)
          {:defer, %{}}
        end
      )

    calls = [call(blocked.name, "refused") | Enum.map(sibling_tools, &call(&1.name, "write"))]

    leaf = batch_agent([blocked | sibling_tools], calls, capabilities)

    config =
      Map.merge(refs("root"), %{
        store: store,
        id: "refused-child",
        durability: durability,
        expires_at: nil,
        lease_ms: 60_000
      })

    {build_tree.(leaf), config, reason}
  end

  defp nested_refusing_tree(leaf) do
    child = delegating_agent([{"leaf", leaf}])
    delegating_agent([{"child", child}])
  end

  defp delegating_agent(children, tools \\ [], calls \\ []) do
    {delegates, delegations} =
      children
      |> Enum.map(fn {name, child} ->
        tool = Coordination.delegation_tool(child, name: name, continuation: refs(name))
        {tool, call(name, name, %{"prompt" => name})}
      end)
      |> Enum.unzip()

    batch_agent(delegates ++ tools, delegations ++ calls)
  end

  defp batch_agent(tools, calls, capabilities \\ []) do
    ExAgent.new(
      model: %ExAgent.Models.Test{script: [{:tool_calls, calls}, "done"]},
      tools: tools,
      capabilities: capabilities
    )
  end

  defp rejected_child_execution(config) do
    assert {:ok, %{"execution" => execution}} = Store.load_record(config.store, :agent, config.id)

    assert [
             %{
               "state" => "confirmed",
               "intent" => %{"payload" => %{"phase" => "pre_dispatch"}},
               "outcome" => %{"status" => "not_executed", "data" => %{"phase" => "final"}}
             }
           ] =
             Enum.filter(
               Map.values(execution["effects"]),
               &(&1["intent"]["call_id"] == "refused")
             )

    execution
  end

  for {backend, durability} <- [{:ets, :ephemeral}, {:postgres, :durable}],
      {boundary, limit, size} <- [{:tool_return, nil, 2_000_000}, {:checkpoint, 85_000, 19_999}] do
    @tag backend
    test "a child deferral rejects an over-budget #{boundary} on #{backend} without settling it",
         %{
           store: store
         } do
      store =
        case unquote(backend) do
          :ets ->
            store

          :postgres ->
            deferral_store()
        end

      {agent, config, request, tool} =
        pause_deferred_child(store, unquote(limit), unquote(durability))

      assert_receive :child_deferred
      assert {:ok, before} = Store.load_record(store, :agent, config.id)

      options = [
        actor: :host,
        authorize: fn :host, :supply_result, _ -> {:ok, "reviewer"} end,
        tool: tool
      ]

      assert {:error,
              {:invalid_result, {:retention_limit_exceeded, %{boundary: unquote(boundary)}}}} =
               Continuation.supply_result(
                 store,
                 request,
                 {:succeeded, String.duplicate("x", unquote(size))},
                 options
               )

      assert {:ok, ^before} = Store.load_record(store, :agent, config.id)
      revision = request.revision
      effect_id = request.deferral_id

      assert {:ok, [%{revision: ^revision, deferral_id: ^effect_id}]} =
               Continuation.pending(store, config.id)

      assert {:ok, %{continuation: reference, replayed: false}} =
               Continuation.supply_result(store, request, {:succeeded, "receipt"}, options)

      assert {:ok, %{continuation: ^reference, replayed: true}} =
               Continuation.supply_result(store, request, {:succeeded, "receipt"}, options)

      assert {:ok, %{status: :succeeded, output: "parent done"}} =
               ExAgent.resume(agent, reference, continuation: config)

      refute_received :child_deferred
    end
  end

  test "a delegated supply that reaches the record limit drops only its inspector field", %{
    store: store
  } do
    {_, config, request, _} = pause_deferred_child(store, nil)
    assert {:ok, record} = Store.load_record(store, :agent, config.id)
    key = {store.namespace, :agent, config.id}
    operation = request.operation_id
    path = ["execution", "effects", request.deferral_id, "intent", "payload", "padding"]
    record = put_in(record, path, "")

    assert {:ok, payload, part, _} =
             Deferral.supplied_payload(
               record,
               request.deferral_id,
               request.deferred_hash,
               :succeeded,
               String.duplicate("r", 1_024)
             )

    command = %{
      "record_id" => record["record_id"],
      "operation" => "supply_result",
      "operation_id" => operation,
      "actor_id" => "reviewer",
      "payload" => payload
    }

    apply = &Transition.apply(&1, key, record["revision"], command, record["updated_at"])
    assert {:ok, %{record: projected, receipt: %{"tool_resolution" => field}}} = apply.(record)
    assert field["effect_id"] == request.deferral_id

    padding =
      Record.max_bytes() - Record.cleanup_reserve_bytes(projected) -
        byte_size(Jason.encode!(projected)) + 1

    tight = put_in(record, path, String.duplicate("x", padding))
    assert :ok = Record.validate(tight, key)
    assert {:ok, %{record: committed, receipt: receipt, replayed: false}} = apply.(tight)
    refute Map.has_key?(receipt, "tool_resolution")
    assert committed["receipts"][operation] == receipt
    assert committed["execution"]["state"] == "ready"

    assert committed["execution"]["effects"][request.deferral_id]["outcome"]["status"] ==
             "succeeded"

    node =
      ExAgent.Continuation.Frame.node(
        committed["execution"]["progress"]["runtime"],
        request.run_id
      )

    assert ExAgent.Continuation.Frame.outcome(node, request.call_id) == part

    assert {:error, :record_limit} =
             committed
             |> put_in(["receipts", operation, "tool_resolution"], field)
             |> Record.validate(key)

    assert {:ok, %{record: ^committed, receipt: ^receipt, replayed: true}} = apply.(committed)
    assert_receive :child_deferred
    refute_received :child_deferred
  end

  defp deferral_store(timer_index? \\ true) do
    table = "tree_" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    assert :ok = Store.Postgres.migrate(TestRepo, table)

    on_exit(fn ->
      for version <- [7, 6, 2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: TestRepo.query!(sql)
    end)

    # A requires_deferral tool can return a timer, so its preflight needs Store SQL 7.
    if timer_index? do
      for sql <- Store.Postgres.migration_sql(:up, version: 7, table: table),
          do: TestRepo.query!(sql)
    end

    Store.scoped({Store.Postgres, {TestRepo, table: table}}, "tree-result")
  end

  defp pause_deferred_child(store, limit, durability \\ :ephemeral) do
    owner = self()

    tool =
      Tool.new(
        name: "child_deferred",
        requires_deferral: true,
        call: fn _, _ ->
          send(owner, :child_deferred)
          {:defer, %{}}
        end
      )

    child =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [{:tool_calls, [call(tool.name, "child-call")]}, "child done"]
        },
        tools: [tool]
      )

    delegate = Coordination.delegation_tool(child, name: "delegate", continuation: refs("child"))

    root =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [
            {:tool_calls, [call(delegate.name, "parent-call", %{"prompt" => "child task"})]},
            "parent done"
          ]
        },
        tools: [delegate]
      )

    config =
      Map.merge(refs("root"), %{
        store: store,
        id: "deferred",
        durability: durability,
        expires_at: nil,
        lease_ms: 60_000
      })

    config = if limit, do: Map.put(config, :max_checkpoint_bytes, limit), else: config
    assert {:ok, %{status: :paused}} = ExAgent.run(root, "parent task", continuation: config)

    assert {:ok, [%Continuation.DeferredCall{} = request]} =
             Continuation.pending(store, config.id)

    {root, config, request, tool}
  end

  test "a delegate updated past the guard of ExAgent.new/1 raises, or fails before the child runs",
       %{store: store} do
    owner = self()
    child = %{ExAgent.new(model: model(owner, :child, ["child done"])) | capabilities: [Legacy]}

    assert_raise ArgumentError, ~r/before_tool_execute/, fn ->
      Coordination.delegation_tool(child, name: "delegate", continuation: refs("child"))
    end

    # A durable builder's agent takes the path of any invalid builder result.
    [invalid, bypass] =
      for {id, built} <- [{"invalid", :not_an_agent}, {"bypass", child}] do
        delegate =
          Coordination.delegation_tool(fn _, _ -> built end,
            name: "delegate",
            continuation: refs("child")
          )

        root =
          ExAgent.new(
            model: model(owner, :root, [call("delegate", "d1", %{"prompt" => "task"}), "done"]),
            tools: [delegate]
          )

        config =
          Map.merge(refs("root"), %{
            store: store,
            id: id,
            durability: :ephemeral,
            expires_at: nil,
            lease_ms: 60_000
          })

        assert {:error, %ExAgent.RunError{reason: reason, partial: partial}} =
                 ExAgent.run(root, "root task", continuation: config)

        assert [%Part.ToolReturn{status: :failed}] =
                 for(
                   %ExAgent.Message.Request{parts: parts} <- partial.messages,
                   %Part.ToolReturn{} = part <- parts,
                   do: part
                 )

        reason
      end

    assert bypass == invalid
    refute_received {:model, :child, _}
  end

  test "public delegated pause retains confirmed sibling and resumes without parent callable or double admission",
       %{store: store} do
    owner = self()

    child =
      ExAgent.new(
        model: %BoundModel{
          binding: %{"target" => "child"},
          script: model(owner, :child, [call("child-effect", "child-call"), "child done"]).script
        },
        tools: [tool(owner, "child-effect")]
      )

    delegate =
      Coordination.delegation_tool(child,
        name: "delegate",
        permissions: Permissions.new!(default: :ask),
        continuation: refs("child")
      )

    delegate = %{
      delegate
      | call: fn _, _ ->
          send(owner, :parent_callable)
          raise "parent callable replay"
        end
    }

    root =
      ExAgent.new(
        model:
          model(owner, :root, [
            %Response{
              finish_reason: :tool_calls,
              parts: [
                call("delegate", "delegate-call", %{"prompt" => "child task"}),
                call("sibling", "sibling-call")
              ]
            },
            "root done"
          ]),
        tools: [delegate, tool(owner, "sibling")]
      )

    config =
      Map.merge(refs("root"), %{
        store: store,
        id: "conversation",
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 30_000
      })

    task = Task.async(fn -> ExAgent.run(root, "root task", continuation: config) end)
    assert {:ok, paused} = Task.await(task, 10_000)
    assert paused.status == :paused
    refute Process.alive?(task.pid)
    assert paused.request_count == 2
    assert paused.tool_calls == 3
    assert_receive {:model, :root, 0}
    assert_receive {:model, :child, 0}
    assert_receive {:effect, "sibling"}
    refute_receive {:effect, "child-effect"}
    refute_receive :parent_callable

    {:ok, %{record: record, status: :pending}} =
      Continuation.get(store, "conversation", diagnostics: true)

    frame = record["execution"]["progress"]["runtime"]
    assert frame["frame_version"] == 3
    assert map_size(frame["children"]) == 1
    [{child_id, node}] = Map.to_list(frame["children"])
    assert node["status"] == "paused"
    assert node["parent_run_id"] == paused.run_id
    assert node["frame"]["run_id"] == child_id

    assert Enum.all?(record["execution"]["effects"], fn {_, effect} ->
             effect["state"] == "confirmed"
           end)

    refute Enum.any?(record["execution"]["effects"], fn {_, effect} ->
             effect["intent"]["call_id"] == "delegate-call"
           end)

    [{approval_id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])
    assert approval["run_id"] == child_id

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, "conversation", :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve-child",
        approval_id: approval_id,
        payload_hash: approval["payload_hash"],
        actor: :host,
        authorize: fn :host, :approve, _ -> {:ok, "human"} end
      )

    reference = %{paused.continuation | revision: approved["revision"]}
    bad_child = %{child | model: %{child.model | binding: %{"target" => "other"}}}
    bad_delegate = %{delegate | delegation: %{delegate.delegation | delegate: bad_child}}
    bad_root = %{root | tools: [bad_delegate, tool(owner, "sibling")]}
    assert {:error, _} = ExAgent.resume(bad_root, reference, continuation: config)

    assert {:ok, %{record: unchanged}} =
             Continuation.get(store, "conversation", diagnostics: true)

    assert unchanged == approved
    refute_receive {:model, _, _}, 0
    refute_receive {:effect, _}, 0
    assert {:ok, result} = ExAgent.resume(root, reference, continuation: config)
    assert result.status == :succeeded
    assert result.output == "root done"
    assert result.request_count == 4
    assert result.tool_calls == 3
    assert_receive {:effect, "child-effect"}
    assert_receive {:model, :child, 1}
    assert_receive {:model, :root, 1}
    refute_receive {:effect, "sibling"}
    refute_receive {:effect, "child-effect"}
    refute_receive {:model, _, 0}
    refute_receive :parent_callable
  end

  defp refs(id),
    do: %{
      definition: %{"id" => id, "version" => "1"},
      policy: %{"id" => id <> "-policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

  for decision <- [:allow, :deny] do
    test "a bound, edited delegation honors #{decision} without preparing again", %{store: store} do
      owner = self()
      child_effect = tool(owner, "child-effect")

      child =
        ExAgent.new(
          model: %ExAgent.Models.Test{
            script: [
              fn messages, _ ->
                send(owner, {:child_prompt, List.last(messages)})
                {:tool_calls, [call(child_effect.name, "write")]}
              end,
              "child done"
            ]
          },
          tools: [child_effect]
        )

      delegate =
        Coordination.delegation_tool(child,
          name: "delegate",
          continuation: refs("child")
        )

      root =
        ExAgent.new(
          model: model(owner, :root, [call("delegate", "d1", %{"prompt" => "task"}), "done"]),
          tools: [delegate],
          capabilities: [%PrepareDelegation{owner: owner}]
        )

      config =
        Map.merge(refs("root"), %{
          store: store,
          id: "delegation-admission",
          durability: :ephemeral,
          expires_at: nil,
          lease_ms: 60_000
        })

      permissions =
        Permissions.new!(default: :allow, rules: [{"delegate", :ask}, {"child-effect", :ask}])

      opts = [continuation: config, permissions: permissions]
      review = [actor: :host, authorize: fn :host, _, _ -> {:ok, "reviewer"} end]
      edited = %{"prompt" => "approved task"}

      assert {:ok, %{status: :paused}} = ExAgent.run(root, "root task", opts)
      assert_received :delegate_prepared
      assert {:ok, [delegation]} = Continuation.pending(store, config.id)
      assert delegation.args == %{"prompt" => "prepared task"}

      assert {:ok, %{continuation: approved}} =
               Continuation.decide(
                 store,
                 delegation,
                 {:approve, args: edited},
                 [tool: delegate] ++ review
               )

      assert {:ok, %{status: :paused}} = ExAgent.resume(root, approved, opts)
      assert_received :delegate_prepared

      assert_received {:child_prompt,
                       %ExAgent.Message.Request{parts: [%Part.User{content: "approved task"}]}}

      assert {:ok, [effect]} = Continuation.pending(store, config.id)
      assert effect.tool_name == child_effect.name
      refute_received {:effect, "child-effect"}

      assert {:ok, %{continuation: ready}} =
               Continuation.decide(store, effect, :approve, review)

      case unquote(decision) do
        :allow ->
          assert {:ok, %{status: :succeeded}} = ExAgent.resume(root, ready, opts)
          assert_received {:effect, "child-effect"}
          refute_received {:effect, "child-effect"}

        :deny ->
          revoked =
            Permissions.new!(
              default: :allow,
              rules: [{"delegate", :deny}, {"child-effect", :ask}]
            )

          assert {:error, %ExAgent.RunError{reason: :execution_uncertain}} =
                   ExAgent.resume(root, ready, Keyword.put(opts, :permissions, revoked))

          refute_received {:effect, "child-effect"}
      end

      refute_received :delegate_prepared
      refute_received {:child_prompt, _}
    end
  end

  test "two children and depth two keep colliding call IDs and per-ancestor prices distinct", %{
    store: store
  } do
    owner = self()
    {root, config} = deep_tree(owner, store)

    old_price = fn _ ->
      send(owner, :old_price)
      2
    end

    {:ok, paused} = ExAgent.run(root, "tree", continuation: config, estimate_cost: old_price)
    assert paused.status == :paused
    assert paused.request_count == 5
    assert paused.tool_calls == 6
    assert paused.usage.accounting["cost"]["subtotal_cents"] == 10
    for _ <- 1..5, do: assert_receive(:old_price)
    refute_receive :old_price
    assert_receive {:effect, "right-effect"}
    assert_receive {:effect, "sibling"}
    refute_receive {:effect, "leaf-effect"}
    {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    assert map_size(pending["execution"]["progress"]["runtime"]["children"]) == 3
    reference = approve(store, pending, paused.continuation)

    new_price = fn _ ->
      send(owner, :new_price)
      11
    end

    assert {:ok, result} =
             ExAgent.resume(root, reference, continuation: config, estimate_cost: new_price)

    assert result.output == "root done"
    assert result.request_count == 8
    assert result.tool_calls == 6
    assert result.usage.accounting["cost"]["subtotal_cents"] == 43
    for _ <- 1..3, do: assert_receive(:new_price)
    refute_receive :new_price
    refute_receive :old_price
    assert_receive {:effect, "leaf-effect"}
    refute_receive {:effect, "right-effect"}
    refute_receive {:effect, "sibling"}

    {:ok, %{record: completed, status: :completed}} =
      Continuation.get(store, "conversation", diagnostics: true)

    children = completed["execution"]["progress"]["runtime"]["children"]

    assert Enum.all?(children, fn {_, node} ->
             node["status"] == "completed" and node["outcome"]["data"]["phase"] == "final"
           end)

    assert Enum.count(completed["execution"]["effects"], fn {_, e} ->
             e["intent"]["kind"] == "tool" and e["intent"]["call_id"] == "shared-call"
           end) == 2
  end

  test "restored reservations revalidate root and intermediate limits without a new debit", %{
    store: store
  } do
    {root, config} = deep_tree(self(), store)
    {:ok, paused} = ExAgent.run(root, "tree", continuation: config)
    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, record, paused.continuation)

    variants = [
      {[root_limits: %ExAgent.UsageLimits{tool_calls_limit: 5}],
       {:usage_limit_exceeded, :tool_calls, 6}},
      {[middle_limits: %ExAgent.UsageLimits{tool_calls_limit: 1}],
       {:usage_limit_exceeded, :tool_calls, 2}},
      {[middle_limits: %ExAgent.UsageLimits{request_limit: 1}],
       {:usage_limit_exceeded, :requests, 2}},
      {[middle_deadline: System.monotonic_time(:millisecond) - 1], :deadline_exceeded}
    ]

    for {options, reason} <- variants do
      {restricted, _} = deep_tree(self(), store, options)

      assert {:error, %{reason: ^reason}} =
               ExAgent.resume(restricted, reference, continuation: config)

      refute_receive {:effect, "leaf-effect"}
      refute_receive {:model, :leaf, 1}
      {:ok, %{record: unchanged}} = Continuation.get(store, "conversation", diagnostics: true)
      assert unchanged["revision"] == reference.revision
    end

    assert {:ok, result} = ExAgent.resume(root, reference, continuation: config)
    assert result.request_count == 8 and result.tool_calls == 6
    assert_receive {:effect, "leaf-effect"}
    refute_receive {:effect, "leaf-effect"}
  end

  test "corrupt delegated graph, linked journal and parent/child outcomes reject before model IO",
       %{store: store} do
    {root, config} = deep_tree(self(), store)
    {:ok, paused} = ExAgent.run(root, "tree", continuation: config)
    {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, pending, paused.continuation)
    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    frame = record["execution"]["progress"]["runtime"]

    {right, right_node} =
      Enum.find(frame["children"], fn {_, n} -> n["definition"]["id"] == "right" end)

    {middle, _} = Enum.find(frame["children"], fn {_, n} -> n["definition"]["id"] == "middle" end)
    {leaf, _} = Enum.find(frame["children"], fn {_, n} -> n["definition"]["id"] == "leaf" end)
    path = ["execution", "progress", "runtime"]

    corruptions = [
      update_in(record, path ++ ["children"], &Map.delete(&1, leaf)),
      put_in(record, path ++ ["children", leaf, "parent_run_id"], leaf),
      put_in(record, path ++ ["scope", "nodes", middle, "parent_run_id"], leaf),
      put_in(record, path ++ ["children", leaf, "parent_request_id"], "unknown-request"),
      put_in(record, path ++ ["children", right, "parent_result"], nil),
      put_in(record, path ++ ["children", right, "result"], "forged"),
      put_in(
        record,
        path ++ ["outcomes"],
        Map.delete(frame["outcomes"], right_node["call"]["call_id"])
      ),
      put_in(record, path ++ ["children", leaf, "frame", "run_step"], 0),
      put_in(record, path ++ ["children", leaf, "frame", "model_data"], %{"index" => 0})
    ]

    for corrupt <- corruptions do
      import_record(store, corrupt)
      assert {:error, _} = ExAgent.resume(root, reference, continuation: config)
      refute_receive {:effect, "leaf-effect"}
      refute_receive {:model, :leaf, 1}
      refute_receive {:model, :middle, 1}
    end

    import_record(store, record)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(root, reference, continuation: config)
  end

  test "human wait does not preserve a dead lease as a child deadline and all child workers are gone",
       %{store: store} do
    {root, config} = deep_tree(self(), store)
    config = %{config | lease_ms: 1_000}
    {:ok, paused} = ExAgent.run(root, "tree", continuation: config)

    for label <- [:middle, :leaf, :right] do
      assert_receive {:model_pid, ^label, pid}
      refute Process.alive?(pid)
    end

    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)

    assert Enum.all?(record["execution"]["progress"]["runtime"]["children"], fn {_, node} ->
             is_nil(node["deadline_at"])
           end)

    Process.sleep(1_050)
    reference = approve(store, record, paused.continuation)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(root, reference, continuation: config)
  end

  test "reverse journal and approval edges reject deletion of an otherwise coherent subtree", %{
    store: store
  } do
    {root, config} = deep_tree(self(), store)
    {:ok, paused} = ExAgent.run(root, "tree", continuation: config)
    assert_receive {:model, :leaf, 0}
    {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, pending, paused.continuation)
    {:ok, %{record: record}} = Continuation.get(store, "conversation", diagnostics: true)
    frame = record["execution"]["progress"]["runtime"]
    {leaf, node} = Enum.find(frame["children"], fn {_, n} -> n["definition"]["id"] == "leaf" end)
    middle = node["parent_run_id"]
    scope = frame["scope"]

    nodes =
      scope["nodes"]
      |> Map.delete(leaf)
      |> Map.update!(
        middle,
        &%{&1 | "requests" => &1["requests"] - 1, "tools" => &1["tools"] - 1}
      )
      |> Map.update!(
        frame["run_id"],
        &%{&1 | "requests" => &1["requests"] - 1, "tools" => &1["tools"] - 1}
      )

    scope = %{
      scope
      | "nodes" => nodes,
        "operations" => Enum.reject(scope["operations"], &(&1["run_id"] == leaf)),
        "batches" => Enum.reject(scope["batches"], &(&1["run_id"] == leaf))
    }

    pruned = %{frame | "children" => Map.delete(frame["children"], leaf), "scope" => scope}
    assert :ok = ExAgent.Continuation.Frame.validate(pruned)
    corrupt = put_in(record, ["execution", "progress", "runtime"], pruned)

    approval_only =
      update_in(corrupt, ["execution", "effects"], fn effects ->
        Map.reject(effects, fn {_, e} -> e["intent"]["payload"]["run_id"] == leaf end)
      end)

    for variant <- [corrupt, approval_only] do
      import_record(store, variant)

      assert {:error, %{reason: :continuation_orphaned_evidence}} =
               ExAgent.resume(root, reference, continuation: config)

      refute_receive {:model, :leaf, 0}
      refute_receive {:effect, "leaf-effect"}
    end

    import_record(store, record)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(root, reference, continuation: config)
  end

  test "two resumers cannot dispatch the same delegated leaf", %{store: store} do
    owner = self()

    leaf_call = fn ctx, _ ->
      send(owner, {:leaf_entered, self(), ctx.continuation, ctx.execution_scope.pid})

      receive do
        :release_leaf -> "done"
      end
    end

    {root, config} = deep_tree(owner, store, leaf_call: leaf_call)
    {:ok, paused} = ExAgent.run(root, "tree", continuation: config)
    {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, pending, paused.continuation)
    first = Task.async(fn -> ExAgent.resume(root, reference, continuation: config) end)
    assert_receive {:leaf_entered, leaf, _, _}, 2_000

    assert {:error, %{reason: :continuation_conflict}} =
             ExAgent.resume(root, reference, continuation: config)

    send(leaf, :release_leaf)

    assert {:ok, %{status: :succeeded, request_count: 8, tool_calls: 6}} =
             Task.await(first, 5_000)

    refute_receive {:leaf_entered, _, _, _}
  end

  test "owner death fences the single writer and child effect reconciles at its own node", %{
    store: store
  } do
    owner = self()

    leaf_call = fn ctx, _ ->
      send(owner, {:leaf_entered, self(), ctx.continuation, ctx.execution_scope.pid})

      receive do
        :release_leaf -> "done"
      end
    end

    {root, config} = deep_tree(owner, store, leaf_call: leaf_call)
    config = %{config | lease_ms: 1_000, active_time_limit_ms: nil}
    {:ok, paused} = ExAgent.run(root, "tree", continuation: config)
    {:ok, %{record: pending}} = Continuation.get(store, "conversation", diagnostics: true)
    reference = approve(store, pending, paused.continuation)
    {:ok, runner} = Task.start(fn -> ExAgent.resume(root, reference, continuation: config) end)
    assert_receive {:leaf_entered, leaf, writer, scope}, 2_000
    monitors = Enum.map([runner, leaf, writer, scope], &{&1, Process.monitor(&1)})
    Process.exit(runner, :kill)

    for {pid, monitor} <- monitors,
        do: assert_receive({:DOWN, ^monitor, :process, ^pid, _}, 2_000)

    {:ok, %{record: abandoned}} = Continuation.get(store, "conversation", diagnostics: true)

    Process.sleep(
      max(abandoned["execution"]["lease_until"] - System.system_time(:millisecond) + 1, 0)
    )

    {:ok, %{record: uncertain}} =
      Continuation.recover(store, "conversation", admin(abandoned, "recover-tree"))

    assert uncertain["execution"]["state"] == "uncertain"

    [{effect_id, effect}] =
      Enum.filter(uncertain["execution"]["effects"], fn {_, e} -> e["state"] == "running" end)

    leaf_id = effect["intent"]["payload"]["run_id"]

    assert uncertain["execution"]["progress"]["runtime"]["children"][leaf_id]["definition"]["id"] ==
             "leaf"

    {:ok, %{record: reconciled}} =
      Continuation.reconcile(
        store,
        "conversation",
        effect_id,
        %{"status" => "succeeded", "data" => "done"},
        admin(uncertain, "reconcile-leaf")
      )

    assert reconciled["execution"]["state"] == "ready"

    assert is_binary(
             reconciled["execution"]["progress"]["runtime"]["children"][leaf_id]["frame"][
               "outcomes"
             ]["shared-call"]
           )

    assert is_nil(reconciled["execution"]["progress"]["runtime"]["outcomes"]["shared-call"])
    reference = %{reference | revision: reconciled["revision"]}

    assert {:ok, %{status: :succeeded, request_count: 8, tool_calls: 6}} =
             ExAgent.resume(root, reference, continuation: config)

    refute_receive {:leaf_entered, _, _, _}
  end

  @tag :tmp_dir
  test "a new VM rebuilds depth-two delegation only from disk bytes and trusted definitions", c do
    dir = Path.join(c.tmp_dir, "exagent-tree-vm-#{System.unique_integer([:positive])}")
    File.mkdir!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    elixir = System.find_executable("elixir")
    paths = Path.wildcard(Path.join([Mix.Project.build_path(), "lib", "*", "ebin"]))

    args =
      [
        "-i",
        "HOME=" <> System.user_home!(),
        "PATH=" <> System.get_env("PATH"),
        "LANG=C.UTF-8",
        "ERL_FLAGS=+S 8:8",
        "EXAGENT_OFFLINE=1",
        "HEX_OFFLINE=1",
        elixir
      ] ++ Enum.flat_map(paths, &["-pa", &1]) ++ ["test/support/continuation_restart_probe.exs"]

    {output, 0} = System.cmd("/usr/bin/env", args ++ ["tree-pause", dir], stderr_to_stdout: true)
    assert output =~ "TREE_PAUSED_ACK"

    first =
      File.read!(Path.join(dir, "effects.txt"))
      |> String.split("\n", trim: true)
      |> Enum.frequencies()

    assert map_size(first) == 7 and Enum.all?(first, fn {_, count} -> count == 1 end)
    refute Map.has_key?(first, "leaf-effect")
    bytes = File.read!(Path.join(dir, "record.json"))
    refute bytes =~ "#PID"
    refute bytes =~ "#Function"
    {output, 0} = System.cmd("/usr/bin/env", args ++ ["tree-resume", dir], stderr_to_stdout: true)
    assert output =~ "TREE_RESUMED_ONCE"

    effects =
      File.read!(Path.join(dir, "effects.txt"))
      |> String.split("\n", trim: true)
      |> Enum.frequencies()

    assert map_size(effects) == 11 and Enum.all?(effects, fn {_, count} -> count == 1 end)

    assert effects["leaf-effect"] == 1 and effects["right-effect"] == 1 and
             effects["sibling"] == 1
  end

  defp admin(record, operation),
    do: [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: operation,
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "human"} end,
      diagnostics: true
    ]

  defp import_record(store, record) do
    key = {store.namespace, :agent, "conversation"}
    {:ok, bytes} = ExAgent.Continuation.Record.encode(record, key)
    {:ok, physical} = ExAgent.Continuation.Record.key(key)
    :ets.insert(__MODULE__, {physical, bytes})
  end

  defp deep_tree(owner, store, opts \\ []) do
    leaf_effect = tool(owner, "leaf-effect")

    leaf_effect =
      if opts[:leaf_call], do: %{leaf_effect | call: opts[:leaf_call]}, else: leaf_effect

    leaf =
      ExAgent.new(
        model: model(owner, :leaf, [call("leaf-effect", "shared-call"), "leaf done"]),
        tools: [leaf_effect]
      )

    leaf_tool =
      Coordination.delegation_tool(leaf,
        name: "leaf",
        continuation: refs("leaf"),
        permissions: Permissions.new!(default: :ask)
      )

    middle =
      ExAgent.new(
        model:
          model(owner, :middle, [
            call("leaf", "shared-call", %{"prompt" => "leaf"}),
            "middle done"
          ]),
        tools: [leaf_tool],
        usage_limits: Keyword.get(opts, :middle_limits)
      )

    left =
      Coordination.delegation_tool(middle,
        name: "left",
        continuation: refs("middle"),
        estimate_cost: fn _ -> 7 end,
        permissions: Keyword.get(opts, :middle_permissions),
        deadline: Keyword.get(opts, :middle_deadline)
      )

    right =
      ExAgent.new(
        model: model(owner, :right, [call("right-effect", "shared-call"), "right done"]),
        tools: [tool(owner, "right-effect")]
      )

    right_tool =
      Coordination.delegation_tool(right,
        name: "right",
        continuation: refs("right"),
        estimate_cost: fn _ -> 5 end
      )

    root =
      ExAgent.new(
        model:
          model(owner, :root, [
            %Response{
              finish_reason: :tool_calls,
              parts: [
                call("left", "left-call", %{"prompt" => "left"}),
                call("right", "right-call", %{"prompt" => "right"}),
                call("sibling", "sibling-call")
              ]
            },
            "root done"
          ]),
        tools: [left, right_tool, tool(owner, "sibling")],
        usage_limits: Keyword.get(opts, :root_limits)
      )

    config =
      Map.merge(refs("root"), %{
        store: store,
        id: "conversation",
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 30_000
      })

    {root, config}
  end

  defp approve(store, record, reference) do
    [{id, approval}] =
      Enum.filter(record["execution"]["progress"]["approvals"], fn {_, a} ->
        is_nil(a["decision"])
      end)

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, "conversation", :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approval-#{record["revision"]}",
        approval_id: id,
        payload_hash: approval["payload_hash"],
        actor: :host,
        authorize: fn :host, :approve, _ -> {:ok, "human"} end
      )

    %{reference | revision: approved["revision"]}
  end

  defp tool(owner, name),
    do:
      Tool.new(
        name: name,
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, {:effect, name})
          "done"
        end
      )

  defp call(name, id, args \\ %{}),
    do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp model(owner, label, outputs) do
    script =
      Enum.with_index(outputs, fn output, index ->
        fn _, _ ->
          send(owner, {:model, label, index})
          send(owner, {:model_pid, label, self()})

          response =
            case output do
              %Part.ToolCall{} ->
                %Response{finish_reason: :tool_calls, parts: [output]}

              %Response{} ->
                output

              text when is_binary(text) ->
                %Response{finish_reason: :stop, parts: [%Part.Text{content: text}]}
            end

          %{response | usage: %ExAgent.Message.Usage{input_tokens: 1, output_tokens: 1}}
        end
      end)

    %ExAgent.Models.Test{script: script}
  end
end
