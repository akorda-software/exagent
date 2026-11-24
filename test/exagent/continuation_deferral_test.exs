defmodule ExAgent.ContinuationDeferralTest do
  # K6 C4: a tool that returns `{:defer, meta}` pauses a durable Frame 3 run
  # until the host supplies its result; the callable never runs again.
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Store, Tool}
  alias ExAgent.Continuation.{DeferredCall, Record}
  alias ExAgent.Message.Part

  @namespace "deferrals"

  setup do
    start_supervised!(Supervisor.child_spec({Store.ETS, table: __MODULE__}, id: :first))
    %{store: Store.scoped({Store.ETS, __MODULE__}, @namespace)}
  end

  test "C4a: a deferral pauses, survives a restart and resumes once with the supplied result",
       %{store: store} do
    owner = self()
    events = Enum.to_list(ExAgent.run_stream(agent(owner, :external), "render", options(store)))
    assert {:result, %ExAgent.Result{status: :paused}} = List.last(events)

    assert {:tool_call_started, %{args_source: :model}} =
             List.keyfind(events, :tool_call_started, 0)

    assert {:tool_call_finished, %{return: %{status: :deferred, content: nil}}} =
             List.keyfind(events, :tool_call_finished, 0)

    assert {:approval_requested, %{pending: [%{kind: :deferred, call_id: "render-call"}]}} =
             List.keyfind(events, :approval_requested, 0)

    assert_received {:effect, "render"}

    {:ok, %{status: :pending, pending: 1, effects: effects}} = Continuation.get(store, "run")
    assert [effect] = Enum.filter(effects, &(&1.kind == :tool))
    assert %{tool_name: "render", phase: :deferred, state: :confirmed, status: :deferred} = effect

    # Same bytes in a new table and Store process; new tool closures.
    start_supervised!(Supervisor.child_spec({Store.ETS, table: :c4a_restart}, id: :second))
    fresh = Store.scoped({Store.ETS, :c4a_restart}, @namespace)
    copy!(__MODULE__, :c4a_restart)

    assert {:ok, [%DeferredCall{} = call]} = Continuation.pending(fresh, "run")

    assert %{
             tool_name: "render",
             call_id: "render-call",
             kind: :external,
             meta: %{"job_id" => "job-1"},
             args: %{"script" => "intro"}
           } = call

    assert call.deferral_id == effect.effect_id
    refute inspect(call) =~ "job-1"
    refute inspect(call) =~ "intro"

    agent = agent(owner, :external)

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
    assert %{phase: :final, status: :succeeded, state: :confirmed} = done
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
      {:ok, %{record: record}} = Continuation.get(store, id)

      assert {:ok, %{status: ^expected, continuation: nil}} =
               Continuation.decide(store, id, :cancel,
                 record_id: record["record_id"],
                 revision: record["revision"],
                 operation_id: "cancel",
                 actor: :host,
                 authorize: fn :host, :cancel, _ -> {:ok, "operator"} end
               )
    end

    # The external work may have happened: the supplied result records it.
    {:ok, [call]} = Continuation.pending(store, "external")

    assert {:ok, %{status: :approved, continuation: %{id: "external"}}} =
             supply(store, call, {:succeeded, "rendered"}, agent(owner, :external))

    assert {:ok, []} = Continuation.pending(store, "input")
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

  defp supply(store, call, result, agent) do
    [tool] = agent.tools
    Continuation.supply_result(store, call, result, host(tool: tool))
  end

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
    [{^physical, bytes}] = :ets.lookup(from, physical)
    true = :ets.insert(to, {physical, bytes})
  end
end
