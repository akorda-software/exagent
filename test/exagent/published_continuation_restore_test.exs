defmodule ExAgent.PublishedContinuationRestoreTest do
  # Stored record bytes written by the published 2.3.0 runtime (agent Frame 3 tree
  # with a scope-1 child frame, a pending Frame 3 batch, composition Frame 10,
  # flow Frame 11, abort frame 2 and a Server lifetime at the receipt limit) must
  # keep restoring after prototype formats were removed. A 2.3 pending record
  # takes the 3.0 decision vocabulary: a denial is per call and resumes.
  use ExUnit.Case, async: false
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.{Continuation, Server, Store}
  alias ExAgent.PublishedContinuationFixture, as: Fixture
  alias ExAgent.Tool.Identity

  @fixtures Path.expand("../fixtures/published-2.3.0", __DIR__)

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    store = Store.scoped({Store.ETS, __MODULE__}, Fixture.namespace())
    for id <- Fixture.ids(), do: import!(id)
    %{store: store}
  end

  test "published journals can be listed after a verified, byte-preserving header rebuild", %{
    store: store
  } do
    namespace = Fixture.namespace()
    assert {:error, :run_header_missing} = Continuation.list_runs(store)

    assert {:error, {:run_header_missing, %{namespace: ^namespace, id: id}}} =
             Store.ETS.verify_run_headers(__MODULE__)

    assert id in Fixture.ids()
    assert :ok = Store.ETS.rebuild_run_headers(__MODULE__)
    assert :ok = Store.ETS.verify_run_headers(__MODULE__)
    assert :ok = Store.ETS.rebuild_run_headers(__MODULE__)
    assert {:ok, %{items: items, cursor: nil}} = Continuation.list_runs(store)
    assert Enum.sort(Enum.map(items, & &1.id)) == Enum.sort(Fixture.ids())

    for summary <- items do
      assert {:ok, details} = Continuation.get(store, summary.id)
      assert Map.take(details, Map.keys(summary)) == summary
      assert %{"id" => _, "version" => _} = details.definition
      assert %{"id" => _, "version" => _} = details.policy
      assert details.handoff_policies == %{}
      {:ok, physical} = ExAgent.Continuation.Record.key({Fixture.namespace(), :agent, summary.id})

      assert :ets.lookup_element(__MODULE__, physical, 2) ==
               File.read!(Path.join(@fixtures, summary.id <> ".json"))
    end
  end

  test "the 2.x single output descriptor still binds final_result to the host schema" do
    alias ExAgent.Continuation.{Frame, OutputResolution, Record}
    schema = %{"type" => "object"}

    descriptor = %{
      "mode" => "tool",
      "object" => nil,
      "allow_text" => false,
      "tools" => [%{"name" => "final_result", "parameters" => schema, "description" => "Output"}]
    }

    assert {:ok, ["final_result"]} = OutputResolution.output_config(%{"descriptor" => descriptor})
    {:ok, hash} = Record.digest(descriptor)

    params = %ExAgent.ModelRequestParameters{
      output_mode: :tool,
      allow_text_output: false,
      output_tools: [
        %ExAgent.Tool{
          name: "final_result",
          parameters_json_schema: schema,
          description: "Output",
          kind: :output
        }
      ]
    }

    assert :ok = Frame.validate_output(%{"output_fingerprint" => hash}, params)
  end

  test "a delegated Frame 3 tree approves and resumes without replaying confirmed work", c do
    {root, config} = Fixture.tree(self(), c.store)
    reference = approve(c.store, "tree", 3)

    assert {:ok, %{status: :succeeded, output: "root done"}} =
             ExAgent.resume(root, reference, continuation: config)

    assert_receive {:effect, "child-effect"}
    refute_receive {:effect, "sibling"}
  end

  test "a paused Frame 10 sequence approves and resumes at its paused step", c do
    {definition, opts} = Fixture.sequence(self(), c.store)
    reference = approve(c.store, "sequence", 10)

    assert {:ok, %{status: :succeeded, output: "B output"}} =
             Composition.resume(definition, reference, opts)

    assert_receive {:effect, "b-effect"}
  end

  for {id, module} <- [{"sequence", Composition}, {"flow", Flow}] do
    @tag id: id, workflow: module
    test "#{id} reads pending and cancelled states without claiming", %{
      store: store,
      id: id,
      workflow: module
    } do
      {definition, opts} = apply(Fixture, String.to_existing_atom(id), [self(), store])
      {:ok, record} = Store.load_record(store, :agent, id)
      ref = ExAgent.SequenceApprovalFixture.reference(record) |> Map.put(:id, id)

      assert {:error, %ExAgent.RunError{reason: {:continuation_not_ready, :pending}}} =
               module.resume(definition, ref, opts)

      assert {:ok, ^record} = Store.load_record(store, :agent, id)

      assert {:ok, %{record: cancelled}} =
               Continuation.decide(store, id, :cancel,
                 actor: "host",
                 authorize: fn a, _, _ -> {:ok, a} end,
                 diagnostics: true,
                 operation_id: "cancel",
                 record_id: ref.record_id,
                 revision: ref.revision
               )

      assert {:error, %ExAgent.RunError{reason: :continuation_conflict}} =
               module.resume(definition, ref, opts)

      assert {:error, %ExAgent.RunError{reason: :cancelled, partial: %{status: :cancelled}}} =
               module.resume(definition, %{ref | revision: cancelled["revision"]}, opts)

      assert {:ok, ^cancelled} = Store.load_record(store, :agent, id)
      refute_received {:effect, _}
    end
  end

  test "a paused Frame 11 flow approves and resumes its paused branch", c do
    {definition, opts} = Fixture.flow(self(), c.store)
    reference = approve(c.store, "flow", 11)
    assert {:ok, %{status: :succeeded, output: output}} = Flow.resume(definition, reference, opts)
    assert Enum.map(output, &{&1["id"], &1["output"]}) == [{"A", "A done"}, {"B", "B done"}]
    assert_receive {:effect, "b-effect"}
  end

  # Generated by v2.3.0 with a bare Enum.map/2 merge and merge_version "1".
  test "a published Frame 11 resumes with the tagged merge and its original fingerprint", c do
    import!("flow-merge")
    {base, opts} = Fixture.flow(self(), c.store)

    flow =
      Flow.new(
        id: "flow-merge",
        version: "1",
        kind: :parallel,
        steps: base.steps,
        max_concurrency: 2,
        merge_version: "1",
        merge: fn outcomes -> {:ok, Enum.map(outcomes, & &1["output"])} end
      )

    opts = Keyword.update!(opts, :continuation, &Map.put(&1, :id, "flow-merge"))
    {:ok, record} = Store.load_record(c.store, :agent, "flow-merge")
    assert Flow.binding(flow) == record["execution"]["progress"]["runtime"]["binding"]
    reference = approve(c.store, "flow-merge", 11)
    assert {:ok, %{output: ["A done", "B done"]}} = Flow.resume(flow, reference, opts)
    assert_receive {:effect, "b-effect"}
  end

  test "Frame 11 with a missing branch or at a sequence restore boundary is rejected", c do
    {flow, opts} = Fixture.flow(self(), c.store)
    {:ok, record} = Store.load_record(c.store, :agent, "flow")

    writer =
      spawn_link(fn ->
        for _ <- 1..2 do
          receive do
            {:"$gen_call", from, :attempt_deadline} -> GenServer.reply(from, {:ok, nil})
          end
        end
      end)

    assert {:error, :invalid_composition_restore} =
             ExAgent.prepare_flow_restore(
               writer,
               nil,
               record,
               opts[:continuation],
               %{flow | steps: []},
               opts
             )

    assert {:error, :invalid_composition_restore} =
             ExAgent.restore_composition_step(
               writer,
               nil,
               record,
               opts[:continuation],
               nil,
               nil,
               :structural_tree,
               opts
             )
  end

  test "Flow.resume bounds exceptions while rebuilding a branch", c do
    {flow, opts} = Fixture.flow(self(), c.store)
    reference = approve(c.store, "flow", 11)
    [a, b] = flow.steps
    broken = %{flow | steps: [a, %{b | agent: %{b.agent | instructions: :invalid}}]}

    assert {:error,
            %ExAgent.RunError{
              reason: {:composition_step_failed, %ArgumentError{}},
              partial: %{error_phase: :prepare}
            }} =
             Flow.resume(broken, reference, opts)

    refute_received {:effect, _}
  end

  test "a pending Frame 3 batch denies one call with a message and completes", c do
    {root, config, opts} = Fixture.pending_agent(self(), c.store)
    {:ok, requests} = Continuation.pending(c.store, "agent")
    assert Enum.all?(requests, &(&1.decisions == [:approve, :edit, :deny]))
    a = Enum.find(requests, &(&1.tool_name == "effect-a"))
    b = Enum.find(requests, &(&1.tool_name == "effect-b"))
    {:ok, original} = Store.load_record(c.store, :agent, "agent")

    server =
      start_supervised!(
        {Server,
         agent: root,
         agent_id: "agent",
         namespace: Fixture.namespace(),
         store: c.store,
         continuation: Map.drop(config, [:store, :id])}
      )

    assert {:ok, items} = ExAgent.Runtime.pending(server)
    assert Enum.map(items, & &1.tool) |> Enum.sort() == ["effect-a", "effect-b"]
    request_id = original["execution"]["progress"]["runtime"]["model_request_id"]

    for request <- [a, b] do
      assert request.call_ref == Identity.call_ref(request.run_id, request_id, request.call_id)
      assert Enum.any?(items, &(&1.tool == request.tool_name and &1.call_ref == request.call_ref))
    end

    refute inspect(items) =~ a.call_id
    refute inspect(items) =~ b.call_id
    assert {:ok, ^original} = Store.load_record(c.store, :agent, "agent")
    stop_supervised!({:exagent_server, "agent"})

    assert {:ok, %{pending: 1}} = decide(c.store, a, {:deny, message: "Not this one."})
    assert {:ok, %{status: :approved, continuation: ref}} = decide(c.store, b, :approve)

    assert {:ok, %{status: :succeeded, output: "agent done"} = result} =
             ExAgent.resume(root, ref, opts)

    assert_receive {:effect, "effect-b"}
    refute_receive {:effect, "effect-a"}

    assert %ExAgent.Message.Part.ToolReturn{status: :denied, content: "Not this one."} =
             result.messages
             |> ExAgent.Message.parts()
             |> Enum.find(&match?(%{tool_name: "effect-a", status: :denied}, &1))

    assert {:ok, %{status: :completed, effects: effects}} = Continuation.get(c.store, "agent")
    assert %{status: :denied, call_ref: call_ref} = Enum.find(effects, &(&1.call_id == a.call_id))
    assert call_ref == a.call_ref
  end

  test "a delegated Frame 3 tree denies its child's call and completes", c do
    {root, config} = Fixture.tree(self(), c.store)
    {:ok, [request]} = Continuation.pending(c.store, "tree")

    assert {:ok, %{status: :approved, continuation: ref}} =
             decide(c.store, request, {:deny, message: "Skip the child effect."})

    assert {:ok, %{status: :succeeded, output: "root done"}} =
             ExAgent.resume(root, ref, continuation: config)

    refute_receive {:effect, _}
  end

  test "C7 reads project a legacy reference when the request evidence is absent", c do
    assert {:ok, original} = Store.load_record(c.store, :agent, "agent")
    assert {:ok, [request | _]} = Continuation.pending(c.store, "agent")

    effect = %{
      "intent" => %{
        "kind" => "tool",
        "call_id" => request.call_id,
        "payload" => %{"run_id" => request.run_id, "tool_name" => request.tool_name}
      },
      "state" => "confirmed",
      "outcome" => %{"status" => "succeeded", "data" => nil}
    }

    record =
      original
      |> put_in(~w(execution progress runtime model_request_id), nil)
      |> put_in(~w(execution effects), %{"legacy-effect" => effect})

    {:ok, physical} = Continuation.Record.key({Fixture.namespace(), :agent, "agent"})
    :ets.insert(__MODULE__, {physical, Jason.encode!(record)})

    legacy = Identity.legacy_call_ref(request.run_id, request.call_id)
    refute request.call_ref == legacy
    assert {:ok, [%{call_ref: ^legacy} | _]} = Continuation.pending(c.store, "agent")

    assert {:ok, %{effects: [%{call_ref: ^legacy, effect_id: "legacy-effect"}]}} =
             Continuation.get(c.store, "agent")
  end

  test "a paused Frame 10 sequence denies its call with a message and finishes the step", c do
    {definition, opts} = Fixture.sequence(self(), c.store)
    {:ok, [request]} = Continuation.pending(c.store, "sequence")
    assert request.decisions == [:approve, :deny]

    assert {:ok, %{status: :approved, continuation: ref}} =
             decide(c.store, request, {:deny, message: "Skip the effect."})

    assert {:ok, %{status: :succeeded, output: "B output"}} =
             Composition.resume(definition, ref, opts)

    refute_receive {:effect, _}
  end

  test "a paused Frame 11 flow denies its branch call with a message and merges", c do
    {definition, opts} = Fixture.flow(self(), c.store)
    {:ok, [request]} = Continuation.pending(c.store, "flow")

    assert {:ok, %{status: :approved, continuation: ref}} =
             decide(c.store, request, {:deny, message: "Skip the effect."})

    assert {:ok, %{status: :succeeded, output: output}} = Flow.resume(definition, ref, opts)
    assert Enum.map(output, &{&1["id"], &1["output"]}) == [{"A", "A done"}, {"B", "B done"}]
    refute_receive {:effect, _}
  end

  test "a paused Frame 11 flow expires once its deadline passes" do
    key = {Fixture.namespace(), :agent, "flow"}
    {:ok, record} = Continuation.Record.decode(File.read!(Path.join(@fixtures, "flow.json")), key)
    record = put_in(record, ["execution", "expires_at"], record["updated_at"] + 1)

    command = %{
      "record_id" => record["record_id"],
      "operation" => "expire",
      "operation_id" => "expire",
      "actor_id" => "host",
      "payload" => %{}
    }

    assert {:error, :invalid_transition} =
             Continuation.Transition.apply(
               record,
               key,
               record["revision"],
               command,
               record["updated_at"]
             )

    assert {:ok, %{record: expired}} =
             Continuation.Transition.apply(
               record,
               key,
               record["revision"],
               command,
               record["updated_at"] + 1
             )

    assert expired["execution"]["state"] == "expired"
    assert Continuation.Record.receipt_reserve(expired["execution"]) == 0
  end

  test "a paused Frame 11 flow is cancelled and pruned; effect recovery does not exist", c do
    {:ok, %{status: :pending, effects: effects, record: record}} =
      Continuation.get(c.store, "flow", diagnostics: true)

    id_options = [
      record_id: record["record_id"],
      revision: record["revision"],
      actor: "host",
      authorize: fn actor, _, _ -> {:ok, actor} end
    ]

    for %{kind: :tool, effect_id: effect_id} <- effects do
      assert {:error, :unsupported_operation} =
               Continuation.reconcile(
                 c.store,
                 "flow",
                 effect_id,
                 %{"status" => "succeeded", "data" => "x"},
                 id_options ++ [operation_id: "reconcile"]
               )
    end

    assert {:ok, %{status: :cancelled, continuation: nil, pending: 0}} =
             Continuation.decide(c.store, "flow", :cancel, id_options ++ [operation_id: "cancel"])

    {:ok, %{record: cancelled}} = Continuation.get(c.store, "flow", diagnostics: true)
    {:ok, page} = Continuation.prune_page(c.store, cancelled["updated_at"] + 1, "host")
    assert %{id: "flow", outcome: :deleted} in page.items
    assert {:error, :not_found} = Continuation.get(c.store, "flow")
  end

  test "a Server lifetime at the 2.3 receipt limit starts its next turn", c do
    {:ok, stuck} = Store.load_record(c.store, :agent, "receipts")
    assert map_size(stuck["receipts"]) == 1020
    server = start_supervised!({Server, Fixture.receipts_options({Store.ETS, __MODULE__})})
    assert {:ok, %{output: "turn"}} = Server.chat(server, "next", message_history: [])
    {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)
    previous = Enum.max_by(stuck["receipts"], fn {_, r} -> r["revision"] end)

    assert [^previous] =
             Enum.filter(record["receipts"], fn {key, _} -> key == elem(previous, 0) end)

    # The last receipt of each of the 64 most recent 2.3 runs, plus this turn's.
    current = record["execution"]["run_id"]
    earlier = Enum.reject(record["receipts"], fn {_, r} -> r["run_id"] == current end)
    assert length(earlier) == ExAgent.Continuation.Record.retained_runs()
    assert earlier |> Enum.map(fn {_, r} -> r["run_id"] end) |> Enum.uniq() |> length() == 64
    assert Enum.all?(earlier, fn {key, receipt} -> stuck["receipts"][key] === receipt end)
  end

  test "an abort frame 2 record restores the Server model and stays cancelled", c do
    {:ok, record} = Store.load_record(c.store, :agent, "abort")
    assert record["execution"]["progress"]["runtime"]["abort_frame_version"] == 2
    opts = Fixture.server_options(self(), {Store.ETS, __MODULE__}, "abort")
    server = start_supervised!({Server, opts})

    assert {:ok, %{status: :cancelled, record: ^record}} =
             Server.continuation(server, diagnostics: true)

    assert {:ok, %{output: "done"}} = Server.chat(server, "after abort")
  end

  defp decide(store, request, decision),
    do:
      Continuation.decide(store, request, decision,
        actor: "human",
        authorize: fn actor, _, _ -> {:ok, actor} end
      )

  defp import!(id) do
    key = {Fixture.namespace(), :agent, id}
    {:ok, physical} = Continuation.Record.key(key)
    bytes = File.read!(Path.join(@fixtures, id <> ".json"))
    {:ok, _} = Continuation.Record.decode(bytes, key)
    :ets.insert(__MODULE__, {physical, bytes})
  end

  defp approve(store, id, frame_version) do
    {:ok, record} = Store.load_record(store, :agent, id)
    assert record["execution"]["progress"]["runtime"]["frame_version"] == frame_version
    [{approval_id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    {:ok, %{record: approved}} =
      ExAgent.Test.Review.decide(store, id, :approve,
        record_id: record["record_id"],
        revision: record["revision"],
        operation_id: "approve-#{id}",
        actor: "human",
        authorize: fn actor, _, _ -> {:ok, actor} end,
        approval_id: approval_id,
        payload_hash: approval["payload_hash"]
      )

    %{
      version: 1,
      id: id,
      record_id: approved["record_id"],
      revision: approved["revision"],
      run_id: approved["execution"]["run_id"]
    }
  end
end
