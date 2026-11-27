defmodule ExAgent.ContinuationDeferralTest do
  # K6 C4: a tool that returns `{:defer, meta}` pauses a durable Frame 3 run
  # until the host supplies its result; the callable never runs again.
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Coordination, Permissions, Store, Tool}
  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall, Record}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.UsageLimits.Budget

  defmodule ObservePreparation do
    use ExAgent.Capability
    defstruct [:owner]

    def before_tool_call(hook, %{tool_name: "delegate"} = call, _ctx) do
      send(hook.owner, {:prepared, call.tool_call_id})
      {:ok, call}
    end

    def before_tool_call(_, call, _), do: {:ok, call}
  end

  @namespace "deferrals"

  setup do
    start_supervised!(Supervisor.child_spec({Store.ETS, name: __MODULE__}, id: :first))
    %{store: Store.scoped({Store.ETS, __MODULE__}, @namespace)}
  end

  test "C4a: a deferral pauses, survives a restart and resumes once with the supplied result",
       %{store: store} do
    owner = self()
    events = Enum.to_list(ExAgent.run_stream(declared_agent(owner), "render", options(store)))
    assert {:result, %ExAgent.Result{status: :paused}} = List.last(events)

    assert {:tool_call_started, %{args_source: :model, call_ref: reference}} =
             List.keyfind(events, :tool_call_started, 0)

    assert {:tool_call_finished,
            %{return: %{status: :deferred, content: nil}, call_ref: ^reference}} =
             List.keyfind(events, :tool_call_finished, 0)

    assert {:approval_requested,
            %{pending: [%{kind: :deferred, call_ref: ^reference, tool: "render"}]}} =
             List.keyfind(events, :approval_requested, 0)

    assert_received {:effect, "render"}

    {:ok, %{status: :pending, pending: 1, effects: effects}} = Continuation.get(store, "run")
    assert [effect] = Enum.filter(effects, &(&1.kind == :tool))

    assert %{
             tool_name: "render",
             phase: :deferred,
             state: :confirmed,
             status: :deferred,
             call_ref: ^reference
           } = effect

    # Same bytes in a new table and Store process; new tool closures.
    start_supervised!(Supervisor.child_spec({Store.ETS, name: :c4a_restart}, id: :second))
    fresh = Store.scoped({Store.ETS, :c4a_restart}, @namespace)
    copy!(__MODULE__, :c4a_restart)

    assert {:ok, [%DeferredCall{} = call]} = Continuation.pending(fresh, "run")

    assert %{
             tool_name: "render",
             call_id: "render-call",
             call_ref: ^reference,
             kind: :external,
             meta: %{"job_id" => "job-1"},
             args: %{"script" => "intro"}
           } = call

    assert call.deferral_id == effect.effect_id
    refute inspect(call) =~ "job-1"
    refute inspect(call) =~ "intro"

    assert {:error, :tool_mismatch} =
             supply(fresh, call, {:succeeded, "result"}, agent(owner, :external))

    agent = declared_agent(owner)

    assert {:ok, %{status: :approved, pending: 0, continuation: ref}} =
             supply(fresh, call, {:succeeded, %{"url" => "https://cdn.test/v.mp4"}}, agent)

    assert {:ok, %{status: :succeeded, output: "done"}} =
             ExAgent.resume(agent, ref, options(fresh))

    refute_received {:effect, "render"}
    assert_received {:model, 2, messages}

    assert [%Part.ToolReturn{status: :succeeded, content: %{"url" => "https://cdn.test/v.mp4"}}] =
             for(%Part.ToolReturn{} = p <- ExAgent.Message.parts(messages), do: p)

    {:ok, %{status: :completed, effects: effects}} = Continuation.get(fresh, "run")
    assert [done] = Enum.filter(effects, &(&1.kind == :tool))
    assert %{phase: :final, status: :succeeded, state: :confirmed, call_ref: ^reference} = done
  end

  test "C4b: a different result conflicts and the same operation replays", %{store: store} do
    owner = self()
    agent = agent(owner, :external)
    {:ok, %{status: :paused}} = ExAgent.run(agent, "render", options(store))
    {:ok, [call]} = Continuation.pending(store, "run")
    result = {:succeeded, %{"url" => "u"}}

    assert {:ok, %{replayed: false, revision: revision}} = supply(store, call, result, agent)
    assert {:ok, %{replayed: true, revision: ^revision}} = supply(store, call, result, agent)

    assert {:error, :decision_conflict} =
             supply(store, %{call | operation_id: "second"}, {:failed, "no"}, agent)

    assert {:error, {:invalid_result, _}} =
             supply(store, %{call | operation_id: "third"}, {:unknown, "x"}, agent)

    assert {:ok, %{revision: ^revision}} = Continuation.get(store, "run")
  end

  test "C4b: supply validation and authorization run before any write", %{store: store} do
    owner = self()
    agent = agent(owner, :external)
    {:ok, %{status: :paused}} = ExAgent.run(agent, "render", options(store))
    {:ok, [call]} = Continuation.pending(store, "run")
    {:ok, %{revision: revision}} = Continuation.get(store, "run")

    other =
      Tool.new(
        name: "render",
        parameters_json_schema: %{"type" => "object", "required" => ["script"]},
        call: fn _, _ -> :ok end
      )

    assert {:error, :tool_mismatch} =
             Continuation.supply_result(store, call, {:succeeded, "x"}, host(tool: other))

    assert_raise ArgumentError, ~r/missing required Continuation.supply_result options/, fn ->
      Continuation.supply_result(store, call, {:succeeded, "x"}, Keyword.delete(host(), :tool))
    end

    denied = [actor: :host, authorize: fn _, _, _ -> :deny end, tool: tool(owner, :external)]

    assert {:error, :unauthorized} =
             Continuation.supply_result(store, call, {:succeeded, "x"}, denied)

    other_scope = Store.scoped({Store.ETS, __MODULE__}, "elsewhere")

    assert {:error, :stale_request} =
             supply(other_scope, call, {:succeeded, "x"}, agent)

    assert {:ok, %{revision: ^revision}} = Continuation.get(store, "run")
  end

  test "C4c: cancel leaves an open external deferral uncertain and an input deferral cancelled",
       %{store: store} do
    owner = self()

    for {kind, id, expected} <- [
          {:external, "external", :uncertain},
          {:input, "input", :cancelled}
        ] do
      {:ok, %{status: :paused}} = ExAgent.run(agent(owner, kind), "ask", options(store, id))
      {:ok, %{record: record}} = Continuation.get(store, id, diagnostics: true)

      assert {:ok, %{status: ^expected, continuation: nil}} =
               Continuation.decide(store, id, :cancel,
                 record_id: record["record_id"],
                 revision: record["revision"],
                 operation_id: "cancel",
                 actor: :host,
                 authorize: fn :host, :cancel, _ -> {:ok, "operator"} end
               )
    end

    # The external work may have happened: the supplied result records it and
    # the cancelled run stays cancelled.
    {:ok, [call]} = Continuation.pending(store, "external")

    assert {:ok, %{status: :cancelled, continuation: nil}} =
             supply(store, call, {:succeeded, "rendered"}, agent(owner, :external))

    assert {:ok, %{status: :cancelled, retryable_effects: []}} =
             Continuation.get(store, "external")

    assert {:ok, []} = Continuation.pending(store, "external")
    assert {:ok, []} = Continuation.pending(store, "input")
  end

  test "C4e: past the deadline a supply is refused and an expired run stays expired",
       %{store: store} do
    owner = self()
    agent = agent(owner, :external)

    pay =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [
            {:tool_calls, [%Part.ToolCall{tool_name: "pay", tool_call_id: "pay", args: %{}}]}
          ]
        },
        tools: [side_tool(owner, "pay", {:unknown, :lost})]
      )

    expires = System.system_time(:millisecond) + 300
    opts = put_in(options(store), [:continuation, :expires_at], expires)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "render", opts)
    assert {:error, _} = ExAgent.run(pay, "pay", put_in(opts, [:continuation, :id], "lost"))
    Process.sleep(max(expires - System.system_time(:millisecond) + 1, 0))
    {:ok, [call]} = Continuation.pending(store, "run")
    {:ok, %{record: record}} = Continuation.get(store, "run", diagnostics: true)

    assert {:error, :expired} = supply(store, call, {:succeeded, "rendered"}, agent)
    assert {:ok, %{revision: revision}} = Continuation.get(store, "run")
    assert revision == record["revision"]

    assert {:ok, %{status: :uncertain}} =
             Continuation.decide(store, "run", :expire, admin(record, "expire"))

    {:ok, [call]} = Continuation.pending(store, "run")

    assert {:ok, %{status: :expired, continuation: nil}} =
             supply(store, call, {:succeeded, "rendered"}, agent)

    # Nothing left open: resolving the last uncertainty past the deadline
    # expires the run instead of offering a continuation that cannot run.
    {:ok, %{status: :uncertain, effects: effects, record: lost}} =
      Continuation.get(store, "lost", diagnostics: true)

    effect = Enum.find(effects, &(&1.tool_name == "pay"))
    outcome = %{"status" => "succeeded", "data" => "paid"}

    assert {:ok, %{status: :expired, continuation: nil}} =
             Continuation.reconcile(store, "lost", effect.effect_id, outcome, admin(lost, "rec"))
  end

  test "C4f: a deferral beside an unconfirmed call is supplied once that call is reconciled",
       %{store: store} do
    owner = self()
    agent = batch_agent(owner, side_tool(owner, "pay", {:unknown, :lost}))
    # The active-time budget still applies after a reconcile (see the guide).
    opts = put_in(options(store), [:continuation, :active_time_limit_ms], nil)
    assert {:error, _} = ExAgent.run(agent, "go", opts)
    assert_received {:effect, "render"}
    assert_received {:effect, "pay"}

    {:ok, %{status: :uncertain, effects: effects, record: record}} =
      Continuation.get(store, "run", diagnostics: true)

    pay = Enum.find(effects, &(&1.tool_name == "pay"))

    assert {:ok, %{status: :pending, pending: 1, continuation: nil}} =
             Continuation.reconcile(
               store,
               "run",
               pay.effect_id,
               %{"status" => "succeeded", "data" => "paid"},
               admin(record, "reconcile")
             )

    assert {:ok, [%DeferredCall{tool_name: "render"} = call]} =
             Continuation.pending(store, "run")

    assert {:ok, %{status: :approved, continuation: ref}} =
             supply(store, call, {:succeeded, "rendered"}, agent)

    assert {:ok, %{status: :succeeded, output: "done"}} = ExAgent.resume(agent, ref, opts)
    refute_received {:effect, _}
    assert_received {:model, 2, messages}

    assert returns(messages) == %{
             "render" => {:succeeded, "rendered"},
             "pay" => {:succeeded, "paid"}
           }
  end

  test "C4g: a supply retry replays its receipt after a sibling approval", %{store: store} do
    owner = self()
    agent = batch_agent(owner, side_tool(owner, "charge", {:ok, "charged"}))
    permissions = Permissions.new!(default: :allow, rules: [{"charge", :ask}])
    opts = [permissions: permissions] ++ options(store)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
    {:ok, items} = Continuation.pending(store, "run")
    call = Enum.find(items, &match?(%DeferredCall{}, &1))
    request = Enum.find(items, &match?(%ApprovalRequest{}, &1))
    result = {:succeeded, "rendered"}

    assert {:ok, %{replayed: false, status: :pending, revision: revision}} =
             supply(store, call, result, agent)

    assert {:ok, %{status: :approved, continuation: ref}} =
             Continuation.decide(store, request, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "human"} end
             )

    # The first supply's reply was lost: the same item replays its receipt.
    assert {:ok, %{replayed: true, revision: ^revision}} = supply(store, call, result, agent)
    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, ref, opts)
    assert_received {:effect, "charge"}
    assert_received {:model, 2, messages}
    assert returns(messages)["render"] == {:succeeded, "rendered"}
  end

  test "C4d: without a continuation a deferral fails the run and the call stays unknown" do
    owner = self()

    assert {:error, %ExAgent.RunError{reason: {:deferral_unsupported, "render"}} = error} =
             ExAgent.run(agent(owner, :external), "render")

    assert_received {:effect, "render"}
    refute_received {:model, 2, _}

    assert [%Part.ToolReturn{status: :unknown}] =
             for(%Part.ToolReturn{} = p <- ExAgent.Message.parts(error.partial.messages), do: p)
  end

  test "declared deferral stops before dispatch in a volatile run and stream" do
    agent = declared_agent(self())

    assert {:error, %ExAgent.RunError{reason: {:tool_requires_deferral, "render"}} = error} =
             ExAgent.run(agent, "render")

    assert %{"render" => {:not_executed, _}} = returns(error.partial.messages)
    refute ExAgent.RunError.unconfirmed_effect?(error)
    events = Enum.to_list(ExAgent.run_stream(agent, "render"))

    assert {:error, %ExAgent.RunError{reason: {:tool_requires_deferral, "render"}}} =
             List.last(events)

    refute List.keymember?(events, :tool_call_started, 0)
    refute_received {:effect, "render"}
    refute_received {:model, 2, _}

    unused = %{agent | model: %ExAgent.Models.Test{script: ["plain answer"]}}
    assert {:ok, %{output: "plain answer"}} = ExAgent.run(unused, "answer")
  end

  test "the flag is a boolean execution control private to the host" do
    assert_raise ArgumentError, ~r/requires_deferral/, fn -> Tool.new(requires_deferral: nil) end
    [declared] = declared_agent(self()).tools
    ordinary = tool(self(), :external)
    assert Tool.definition(declared) == Tool.definition(ordinary)
    assert {:ok, ordinary_data} = ExAgent.Continuation.Frame.fingerprint_data(ordinary)
    refute Map.has_key?(ordinary_data, "requires_deferral")

    assert ExAgent.Continuation.Frame.fingerprint_data(declared) ==
             {:ok, Map.put(ordinary_data, "requires_deferral", true)}
  end

  test "a Server checks the running conversation's continuation", %{store: store} do
    alias ExAgent.Server
    agent = declared_agent(self())
    opts = [agent: agent, namespace: @namespace, store: {Store.ETS, __MODULE__}]
    plain = start_supervised!({Server, [agent_id: "plain"] ++ opts})

    assert {:error, %ExAgent.RunError{reason: {:tool_requires_deferral, "render"}}} =
             Server.chat(plain, "render")

    refute_received {:effect, "render"}

    config = Map.drop(options(store)[:continuation], [:store, :id])

    durable =
      start_supervised!(
        Supervisor.child_spec(
          {Server, [agent_id: "durable", continuation: config] ++ opts},
          id: :durable
        )
      )

    assert {:ok, %{status: :paused}} = Server.chat(durable, "render")

    assert {:ok, [%DeferredCall{tool_name: "render", call_id: "render-call"} = call]} =
             Server.pending(durable)

    assert {:ok, [%{tool: "render", call_ref: reference}]} = ExAgent.Runtime.pending(durable)
    assert reference == call.call_ref
    refute reference == call.call_id
    assert_received {:effect, "render"}

    assert {:ok, %{status: :approved}} =
             Server.supply_result(
               durable,
               %{call | call_ref: "caller-supplied"},
               {:succeeded, "result"},
               host(tool: hd(agent.tools))
             )

    assert {:ok, %{items: events}} = Server.events_since(durable, nil)

    assert [%{call_ref: ^reference, tool: "render", status: :succeeded}] =
             for(
               %ExAgent.Event{type: :deferred_result_supplied, payload: payload} <- events,
               do: payload
             )

    refute_received {:effect, "render"}
  end

  test "a volatile delegated child requiring a deferral is refused before dispatch", %{
    store: store
  } do
    config = options(store)[:continuation]
    refs = Map.take(config, [:definition, :policy, :model_ref, :model_codec])
    child = %{declared_agent(self()) | name: "deferring-child"}
    delegate = ExAgent.Coordination.delegation_tool(child, continuation: refs)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:exagent, :run, :exception], &__MODULE__.child_error/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    call = %Part.ToolCall{
      tool_name: "delegate",
      tool_call_id: "delegate",
      args: %{"prompt" => "render"}
    }

    parent =
      ExAgent.new(model: %ExAgent.Models.Test{script: [{:tool_calls, [call]}]}, tools: [delegate])

    assert {:error,
            %ExAgent.RunError{
              reason: {:tool_execution_failed, "delegate", {:tool_requires_deferral, "render"}}
            }} = ExAgent.run(parent, "go")

    assert_received {:child_failed, %{type: "tool_requires_deferral"}}
    refute_received {:effect, "render"}
  end

  test "the root settles a grandchild deferral and keeps its shared budget across resume",
       %{store: store} do
    owner = self()
    start_supervised!({Budget.ETS, name: :deferred_budget, limit_cents: 5, window_ms: 60_000})
    budget = Budget.new(adapter: {Budget.ETS, :deferred_budget}, reservation_cents: 0.1)
    render = %{tool(owner, :external) | requires_deferral: true, reservation_cents: 0.5}
    leaf = priced_batch([render, side_tool(owner, "leaf_sibling", "once")], "rendered")
    child = priced_batch([delegate(store, leaf, "leaf")], "child done")

    root =
      priced_batch(
        [side_tool(owner, "root_sibling", "once"), delegate(store, child, "child")],
        "done"
      )

    root = %{root | spend_budget: budget, capabilities: [%ObservePreparation{owner: owner}]}
    opts = options(store)

    assert {:ok, %{status: :paused, run_id: root_id, usage: usage}} =
             ExAgent.run(root, "go", opts)

    assert %{"availability" => %{"input" => "partial"}, "cost" => %{"cents" => nil}} =
             usage.accounting

    assert_received {:prepared, "delegate"}
    assert_received {:effect, "root_sibling"}
    assert_received {:effect, "leaf_sibling"}
    assert_received {:effect, "render"}

    assert {:ok, %{charged_cents: nil, held_cents: 0.5, partial?: true}} =
             Budget.balance(budget, [])

    assert {:ok, %{status: :pending, pending: 1, revision: revision}} =
             Continuation.get(store, "run")

    assert {:ok,
            [
              %DeferredCall{
                id: "run",
                revision: ^revision,
                tool_name: "render",
                definition: %{"id" => "leaf"},
                run_id: leaf_id,
                delegation_path: path
              } = call
            ]} = Continuation.pending(store, "run")

    assert [
             %{parent_run_id: ^root_id, run_id: child_id, call_id: "delegate"},
             %{parent_run_id: child_id, run_id: ^leaf_id, call_id: "delegate"}
           ] = path

    authorizer = fn :host, :supply_result, target ->
      send(owner, {:supply_target, target})
      {:ok, "webhook"}
    end

    # The routing fields in the authorized target come from the journal.
    assert {:ok, %{status: :approved, continuation: ready}} =
             Continuation.supply_result(
               store,
               %{call | delegation_path: [], run_id: "untrusted"},
               {:succeeded, "render result"},
               host(tool: render, authorize: authorizer)
             )

    assert_received {:supply_target,
                     %{
                       run_id: ^leaf_id,
                       revision: ^revision,
                       delegation_path: ^path,
                       definition: %{"id" => "leaf"}
                     }}

    assert {:ok, %{record: settled}} = Continuation.get(store, "run", diagnostics: true)

    assert %{"supplied_revision" => supplied_revision} =
             get_in(settled, ["execution", "effects", call.deferral_id, "outcome", "data"])

    assert supplied_revision == ready.revision

    assert {:ok, %{status: :succeeded, output: "done", tool_calls: 5, usage: usage}} =
             ExAgent.resume(root, ready, opts)

    assert %{"availability" => %{"input" => "partial"}, "cost" => %{"cents" => nil}} =
             usage.accounting

    assert {:ok, %{charged_cents: nil, held_cents: 0.5, partial?: true}} =
             Budget.balance(budget, [])

    refute_received {:prepared, _}
    refute_received {:effect, _}
  end

  def child_error(_, _, %{agent: "deferring-child", reason: reason}, owner),
    do: send(owner, {:child_failed, reason})

  def child_error(_, _, _, _), do: :ok

  defp delegate(store, agent, id) do
    refs = options(store)[:continuation] |> Map.take([:policy, :model_ref, :model_codec])
    refs = Map.put(refs, :definition, %{"id" => id, "version" => "1"})
    Coordination.delegation_tool(agent, name: "delegate", continuation: refs)
  end

  defp priced_batch(tools, output) do
    calls =
      for tool <- tools do
        %Part.ToolCall{
          tool_name: tool.name,
          tool_call_id: tool.name,
          args: if(tool.delegation, do: %{"prompt" => "go"}, else: %{})
        }
      end

    usage = Usage.with_cost(%Usage{input_tokens: 1, output_tokens: 1}, 0, "req_llm", true)
    model = %ExAgent.Models.Test{script: [{:tool_calls, calls}, output], usage: usage}
    ExAgent.new(model: model, tools: tools)
  end

  defp declared_agent(owner) do
    agent = agent(owner, :external)
    [render] = agent.tools
    %{agent | tools: [%{render | requires_deferral: true}]}
  end

  defp agent(owner, kind) do
    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [
           %Part.ToolCall{
             tool_name: "render",
             tool_call_id: "render-call",
             args: %{"script" => "intro"}
           }
         ]},
        fn messages, _ ->
          send(owner, {:model, 2, messages})
          "done"
        end
      ]
    }

    ExAgent.new(model: model, tools: [tool(owner, kind)])
  end

  defp tool(owner, kind) do
    Tool.new(
      name: "render",
      parameters_json_schema: %{"type" => "object"},
      call: fn _, _ ->
        send(owner, {:effect, "render"})

        case kind do
          :external -> {:defer, %{"job_id" => "job-1"}}
          :input -> {:defer, %{"question" => "Which voice?"}, kind: :input}
        end
      end
    )
  end

  # A deferring render beside another tool in one batch, run one at a time.
  defp batch_agent(owner, other) do
    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [
           %Part.ToolCall{tool_name: "render", tool_call_id: "render-call", args: %{}},
           %Part.ToolCall{tool_name: other.name, tool_call_id: "other-call", args: %{}}
         ]},
        fn messages, _ ->
          send(owner, {:model, 2, messages})
          "done"
        end
      ]
    }

    render = %{tool(owner, :external) | concurrency: :exclusive}
    ExAgent.new(model: model, tools: [render, other])
  end

  defp side_tool(owner, name, outcome) do
    Tool.new(
      name: name,
      parameters_json_schema: %{"type" => "object"},
      concurrency: :exclusive,
      call: fn _, _ ->
        send(owner, {:effect, name})
        outcome
      end
    )
  end

  defp returns(messages),
    do:
      for(
        %Part.ToolReturn{} = part <- ExAgent.Message.parts(messages),
        into: %{},
        do: {part.tool_name, {part.status, part.content}}
      )

  defp supply(store, call, result, agent) do
    tool = Enum.find(agent.tools, &(&1.name == call.tool_name))
    Continuation.supply_result(store, call, result, host(tool: tool))
  end

  defp admin(record, operation),
    do: [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: operation,
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "operator"} end
    ]

  defp host(extra \\ []) do
    [
      actor: :host,
      authorize: fn :host, :supply_result, _ -> {:ok, "webhook"} end,
      tool: tool(self(), :external)
    ]
    |> Keyword.merge(extra)
  end

  defp options(store, id \\ "run"),
    do: [
      continuation: %{
        store: store,
        id: id,
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: 30_000,
        definition: %{"id" => "deferrals", "version" => "1"},
        policy: %{"id" => "policy", "version" => "1"},
        model_ref: %{"id" => "test-model", "version" => "1"},
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]

  defp copy!(from, to) do
    {:ok, physical} = Record.key({@namespace, :agent, "run"})
    bytes = :ets.lookup_element(from, physical, 2)
    true = :ets.insert(to, {physical, bytes})
  end
end
