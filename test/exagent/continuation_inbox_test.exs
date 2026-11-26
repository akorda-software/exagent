defmodule ExAgent.ContinuationInboxTest do
  # K6 C1 and C5: one `admin_reply` for every mutation, `:approved` derived
  # from the last receipt, the typed `effects` projection and receipts that
  # compact at `start`.
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Permissions, Server, Store, Tool}
  alias ExAgent.Continuation.{Record, Transition}
  alias ExAgent.Message.Part
  import ExAgent.Test.ContinuationFixtures

  @reply [:continuation, :pending, :replayed, :revision, :status]
  @namespace "inbox"

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, @namespace)}
  end

  test "C1: mutations return admin_reply and the status follows the last receipt", %{
    store: store
  } do
    owner = self()
    agent = agent(owner)
    opts = options(store)
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "go", opts)
    {:ok, [request]} = Continuation.pending(store, "run")

    assert {:ok, %{status: :approved, pending: 0, continuation: ref} = reply} =
             Continuation.decide(store, request, :approve, host())

    assert Map.keys(reply) |> Enum.sort() == @reply
    assert {:ok, %{status: :approved}} = Continuation.get(store, "run")

    assert {:ok, %{replayed: true} = diagnostic} =
             Continuation.decide(store, request, :approve, host() ++ [diagnostics: true])

    assert Map.keys(diagnostic) |> Enum.sort() == Enum.sort([:record, :receipt | @reply])

    # The resumed owner dies inside the effect; the lease lapses.
    {runner, monitor} = spawn_monitor(fn -> ExAgent.resume(agent, ref, opts) end)
    assert_receive {:effect, task}, 2_000
    task_monitor = Process.monitor(task)
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^runner, :killed}
    assert_receive {:DOWN, ^task_monitor, :process, ^task, _}, 2_000
    {:ok, %{record: claimed}} = Continuation.get(store, "run", diagnostics: true)
    wait_until(claimed["execution"]["lease_until"])

    assert {:ok, %{status: :uncertain, continuation: nil} = reply} =
             Continuation.recover(store, "run", admin(claimed, "recover"))

    assert Map.keys(reply) |> Enum.sort() == @reply

    # C5 (d): the unconfirmed intent is projected without its arguments.
    {:ok,
     %{status: :uncertain, effects: effects, retryable_effects: retryable, record: uncertain}} =
      Continuation.get(store, "run", diagnostics: true)

    assert [effect] = Enum.filter(effects, &(&1.kind == :tool))

    assert %{state: :uncertain, phase: :intent, status: nil, tool_name: "effect"} = effect
    assert effect.effect_id in Enum.map(retryable, & &1.effect_id)
    refute inspect(effects) =~ "secret"

    assert {:ok, %{status: :ready, continuation: %{id: "run"}} = reply} =
             Continuation.reconcile(
               store,
               "run",
               effect.effect_id,
               %{"status" => "succeeded", "data" => "saved"},
               admin(uncertain, "reconcile")
             )

    assert Map.keys(reply) |> Enum.sort() == @reply
    # Approvals remain decided, but the last receipt is a reconcile.
    assert {:ok, %{status: :ready, record: ready}} =
             Continuation.get(store, "run", diagnostics: true)

    assert {:ok, %{status: :cancelled, continuation: nil} = reply} =
             Continuation.decide(store, "run", :cancel, admin(ready, "cancel"))

    assert Map.keys(reply) |> Enum.sort() == @reply
  end

  @tag timeout: 300_000
  test "C5 (a): a durable Server keeps chatting past 1024 lifetime receipts", %{store: store} do
    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: %ExAgent.Models.Test{label: "turn"}),
         agent_id: "chat",
         namespace: @namespace,
         store: {Store.ETS, __MODULE__},
         continuation: Map.drop(options(store)[:continuation], [:store, :id])}
      )

    for _ <- 1..2_000 do
      assert {:ok, %{output: "turn"}} = Server.chat(server, "next", message_history: [])
    end

    {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)
    runs = record["receipts"] |> Map.values() |> Enum.map(& &1["run_id"]) |> Enum.uniq()
    assert length(runs) <= 65
    assert map_size(record["receipts"]) < 64 + 16
  end

  test "C5 (b): start keeps one receipt per recent run and rejects their identifiers" do
    {:ok, %{record: claimed}} = Transition.apply(ready(), key(), 1, claim(10_000_000), 1_001)
    first = finish(claimed, 1_002)
    last = Enum.reduce(2..66, first, fn n, r -> r |> start(n, n * 10) |> run(n, n * 10) end)
    # Run 66's start, claim and finish, plus the last receipt of runs 2 to 65.
    assert map_size(last["receipts"]) == 3 + 64

    for run <- [66, 2] do
      assert {:error, :invalid_start} = apply_start(last, run, 70, 1_000)
      assert {:error, :invalid_start} = apply_start(last, 70, run, 1_000)
    end

    # Run 1 left the documented 64-run window: its identifiers are accepted.
    assert {:ok, %{record: started}} = apply_start(last, 1, 1, 1_000)
    assert map_size(started["receipts"]) == 65
    assert Record.run_receipts(started) == 1
  end

  # The block of the guide's "Use persisted approval", with its values.
  test "the guide's pause, pending, decide and resume flow" do
    owner = self()

    refund =
      Tool.new(
        name: "refund",
        parameters_json_schema: %{"type" => "object"},
        requires_approval: true,
        call: fn _, _ ->
          send(owner, :refunded)
          {:ok, "refunded"}
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls, [%Part.ToolCall{tool_name: "refund", tool_call_id: "c1", args: %{}}]},
        "done"
      ]
    }

    agent = ExAgent.new(model: model, tools: [refund])

    codec = %{
      dump: fn model -> {:ok, %{"index" => model.index}} end,
      load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
    }

    config = %{
      store: Store.scoped({Store.ETS, __MODULE__}, "workspace-a"),
      id: "order-42",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000,
      definition: %{"id" => "support", "version" => "1"},
      policy: %{"id" => "support", "version" => "1"},
      model_ref: %{"id" => "support-model", "version" => "1"},
      model_codec: codec
    }

    {:ok, %{status: :paused}} = ExAgent.run(agent, "Refund order 42", continuation: config)
    refute_received :refunded
    {:ok, [request]} = Continuation.pending(config.store, "order-42")
    authorize = fn actor, _operation, _target -> {:ok, actor} end

    {:ok, %{status: :approved, continuation: ref}} =
      Continuation.decide(config.store, request, :approve, actor: "alice", authorize: authorize)

    {:ok, %ExAgent.Result{status: :succeeded}} =
      ExAgent.resume(agent, ref, continuation: config)

    assert_received :refunded
    {:ok, %{record: record}} = Continuation.get(config.store, "order-42", diagnostics: true)
    [approval] = Map.values(record["execution"]["progress"]["approvals"])
    assert approval["decision"]["actor_id"] == "alice"
  end

  defp start(r, n, now) do
    {:ok, %{record: started}} = apply_start(r, n, n, now)
    started
  end

  defp apply_start(r, run, continuation, now) do
    execution =
      Map.merge(execution(), %{
        "run_id" => "run-#{run}",
        "continuation_id" => "continuation-#{continuation}",
        "request_id" => "request-#{run}"
      })

    command = command("start", %{"execution" => execution}, "start-#{run}-#{continuation}")
    Transition.apply(r, key(), r["revision"], command, 2_000_000 + now)
  end

  defp run(r, n, now) do
    {:ok, %{record: claimed}} =
      Transition.apply(
        r,
        key(),
        r["revision"],
        claim(10_000_000, "attempt-#{n}"),
        2_000_001 + now
      )

    finish(claimed, 2_000_002 + now)
  end

  defp finish(r, now) do
    payload = worker(r, %{"snapshot" => r["snapshot"], "progress" => r["execution"]["progress"]})
    cmd = command("finish", payload, "finish-#{r["execution"]["run_id"]}")
    {:ok, %{record: done}} = Transition.apply(r, key(), r["revision"], cmd, now)
    done
  end

  defp agent(owner) do
    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, {:effect, self()})
          receive do: (:release -> {:ok, "saved"})
        end
      )

    model = %ExAgent.Models.Test{
      script: [
        {:tool_calls,
         [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{"k" => "secret"}}]},
        "done"
      ]
    }

    ExAgent.new(model: model, tools: [tool])
  end

  defp options(store),
    do: [
      permissions: Permissions.new!(default: :ask),
      continuation: %{
        store: store,
        id: "run",
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 300,
        active_time_limit_ms: nil,
        definition: %{"id" => "inbox", "version" => "1"},
        policy: %{"id" => "policy", "version" => "1"},
        model_ref: %{"id" => "test-model", "version" => "1"},
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]

  defp host, do: [actor: :host, authorize: fn :host, _, _ -> {:ok, "human"} end]

  defp admin(record, operation),
    do:
      [record_id: record["record_id"], revision: record["revision"], operation_id: operation] ++
        host()

  defp wait_until(time) do
    receive do
    after
      max(0, time - System.system_time(:millisecond) + 1) -> :ok
    end
  end
end
