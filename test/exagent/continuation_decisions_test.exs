defmodule ExAgent.ContinuationDecisionsTest do
  # K6 C3: rich reviewer decisions on a Frame 3 run. The tamper test comes
  # first: an intent may carry arguments other than the model's tool call only
  # when an exact edit decision binds them, and nothing replays on restore.
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Permissions, Store, Tool}
  alias ExAgent.Continuation.{ApprovalRequest, Record}
  alias ExAgent.Message.Part

  @namespace "decisions"

  setup do
    start_supervised!(Supervisor.child_spec({Store.ETS, name: __MODULE__}, id: :first))
    %{store: Store.scoped({Store.ETS, __MODULE__}, @namespace)}
  end

  describe "C3a: decision arguments bind the recorded intent" do
    test "a tampered edit fails the restore before any model or tool IO", %{store: store} do
      owner = self()
      agent = agent(owner, [{"charge", %{"amount" => 10}}, {"receipt", %{"amount" => 1}}])
      opts = options(store, Permissions.new!(default: :ask))

      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "pay", opts)
      assert_received {:model, 1}
      {:ok, requests} = Continuation.pending(store, "run")
      charge = Enum.find(requests, &(&1.tool_name == "charge"))
      receipt = Enum.find(requests, &(&1.tool_name == "receipt"))
      edit = {:approve, args: %{"amount" => 7}}
      assert {:ok, %{pending: 1}} = decide(store, charge, edit, tool: tool(owner, "charge"))
      assert {:ok, %{status: :approved, continuation: ref}} = decide(store, receipt, :approve)

      # The edited charge runs once; the receipt's outcome is lost, so the run
      # stops uncertain with the charge intent bound to the edited arguments.
      assert {:error, _} = ExAgent.resume(agent, ref, opts)
      assert_received {:effect, "charge", %{"amount" => 7}}
      assert_received {:effect, "receipt", %{"amount" => 1}}
      {:ok, %{status: :uncertain, effects: effects, record: uncertain}} = get(store)

      assert %{args_source: :reviewer, state: :confirmed} =
               Enum.find(effects, &(&1.tool_name == "charge"))

      %{effect_id: lost} = Enum.find(effects, &(&1.tool_name == "receipt"))

      assert {:ok, %{status: :ready, continuation: ref}} =
               Continuation.reconcile(
                 store,
                 "run",
                 lost,
                 %{"status" => "succeeded", "data" => "receipt 1"},
                 admin(uncertain, "reconcile")
               )

      {:ok, %{record: ready}} = get(store)
      approval_id = charge.approval_id
      path = ["execution", "progress", "approvals", approval_id, "decision"]
      decision = get_in(ready, path)
      assert decision["args"] == %{"amount" => 7}

      # The hash no longer matches: structural validation rejects the record.
      unhashed = put_in(ready, path ++ ["args"], %{"amount" => 8})
      # A consistent hash passes structure; the intent still records 7.
      rehashed = put_in(ready, path, edited(decision, %{"amount" => 8}))
      # Without the edit the intent's arguments differ from the tool call.
      plain = put_in(ready, path, Map.drop(decision, ~w(args args_hash)))

      for {tampered, reason} <- [
            {unhashed, :invalid_record},
            {rehashed, :continuation_outcome_mismatch},
            {plain, :continuation_outcome_mismatch}
          ] do
        bytes = write!(tampered)
        assert {:error, %{reason: ^reason}} = ExAgent.resume(agent, ref, opts)
        refute_received {:effect, _, _}
        refute_received {:model, _}
        assert raw() == bytes
      end

      write!(ready)
      assert {:ok, %{status: :succeeded, output: "done"}} = ExAgent.resume(agent, ref, opts)
      assert_received {:model, 2}
      refute_received {:effect, _, _}
    end
  end

  describe "C3b: per-call decisions in one batch" do
    test "an edit, a denial with message and an allowed call resume with new processes and Store",
         %{store: store} do
      owner = self()

      calls = [
        {"charge", %{"amount" => 10}},
        {"wipe", %{"amount" => 2}},
        {"lookup", %{"amount" => 3}}
      ]

      permissions = Permissions.new!(default: :ask, rules: [{"lookup", :allow}])

      assert {:ok, %{status: :paused}} =
               ExAgent.run(agent(owner, calls), "go", options(store, permissions))

      assert_received {:effect, "lookup", %{"amount" => 3}}
      refute_received {:effect, _, _}

      # Same bytes, a new table and Store process, new tool closures.
      bytes = raw()
      start_supervised!(Supervisor.child_spec({Store.ETS, name: :c3b_restart}, id: :second))
      fresh = Store.scoped({Store.ETS, :c3b_restart}, @namespace)
      insert!(:c3b_restart, bytes)

      {:ok, requests} = Continuation.pending(fresh, "run")
      assert Enum.map(requests, & &1.tool_name) |> Enum.sort() == ["charge", "wipe"]
      assert Enum.all?(requests, &(&1.decisions == [:approve, :edit, :deny]))
      charge = Enum.find(requests, &(&1.tool_name == "charge"))
      wipe = Enum.find(requests, &(&1.tool_name == "wipe"))

      assert {:ok, %{status: :pending, pending: 1, continuation: nil}} =
               decide(fresh, charge, {:approve, args: %{"amount" => 4}},
                 tool: tool(owner, "charge")
               )

      message = "Use the staging account."

      assert {:ok, %{status: :approved, pending: 0, continuation: ref}} =
               decide(fresh, wipe, {:deny, message: message})

      agent = agent(owner, calls)

      assert {:ok, %{status: :succeeded, output: "done"}} =
               ExAgent.resume(agent, ref, options(fresh, permissions))

      assert_received {:effect, "charge", %{"amount" => 4}}
      refute_received {:effect, _, _}
      assert_received {:model, 2, messages}

      returns =
        for %Part.ToolReturn{} = part <- ExAgent.Message.parts(messages),
            into: %{},
            do: {part.tool_name, {part.status, part.content}}

      assert returns["wipe"] == {:denied, message}
      assert returns["lookup"] == {:succeeded, "lookup 3"}
      assert returns["charge"] == {:succeeded, "charge 4"}

      # The model's tool call is not rewritten; the decision keeps the edit.
      assert [%Part.ToolCall{args: %{"amount" => 10}}] =
               for(
                 %Part.ToolCall{tool_name: "charge"} = c <- ExAgent.Message.parts(messages),
                 do: c
               )

      {:ok, %{status: :completed, effects: effects}} = Continuation.get(fresh, "run")
      # The denial resolves its call without a dispatch, so it has no source.
      sources =
        for %{kind: :tool} = e <- effects,
            into: %{},
            do: {e.tool_name, {e.args_source, e.status}}

      assert sources == %{
               "charge" => {:reviewer, :succeeded},
               "lookup" => {:model, :succeeded},
               "wipe" => {nil, :denied}
             }
    end
  end

  describe "C3c: decision validation" do
    test "invalid edits leave the revision unchanged and :edit is authorized apart", %{
      store: store
    } do
      owner = self()
      agent = agent(owner, [{"charge", %{"amount" => 10}}])

      assert {:ok, %{status: :paused}} =
               ExAgent.run(agent, "pay", options(store, Permissions.new!(default: :ask)))

      {:ok, [request]} = Continuation.pending(store, "run")
      {:ok, %{revision: revision}} = Continuation.get(store, "run")
      charge = tool(owner, "charge")

      assert {:error, {:invalid_args, _}} =
               decide(store, request, {:approve, args: %{"amount" => "ten"}}, tool: charge)

      assert {:error, {:invalid_args, _}} =
               decide(store, request, {:approve, args: %{"amount" => 1, "extra" => true}},
                 tool: charge
               )

      other =
        Tool.new(
          name: "charge",
          parameters_json_schema: %{"type" => "object"},
          call: fn _, _ -> :ok end
        )

      assert {:error, :tool_mismatch} =
               decide(store, request, {:approve, args: %{"amount" => 1}}, tool: other)

      assert {:error, :tool_mismatch} =
               decide(store, request, {:approve, args: %{"amount" => 1}},
                 tool: tool(owner, "wipe")
               )

      assert_raise ArgumentError,
                   ~r/missing required Continuation.decide options: \[:tool\]/,
                   fn ->
                     decide(store, request, {:approve, args: %{"amount" => 1}})
                   end

      for bad <- [{:deny, message: ""}, {:deny, message: <<255>>}, {:approve, args: [1]}, :edit] do
        assert {:error, :invalid_decision} = decide(store, request, bad, tool: charge)
      end

      no_edit = fn
        :host, :edit, _ -> :deny
        :host, _, _ -> {:ok, "human"}
      end

      assert {:error, :unauthorized} =
               Continuation.decide(store, request, {:approve, args: %{"amount" => 1}},
                 actor: :host,
                 authorize: no_edit,
                 tool: charge
               )

      assert {:ok, %{revision: ^revision}} = Continuation.get(store, "run")
      refute_received {:effect, _, _}

      # Arguments equal to the request's are a plain approval, which this
      # authorizer accepts.
      assert {:ok, %{status: :approved}} =
               Continuation.decide(store, request, {:approve, args: request.args},
                 actor: :host,
                 authorize: no_edit,
                 tool: charge
               )

      {:ok, %{record: record}} = get(store)
      [approval] = Map.values(record["execution"]["progress"]["approvals"])
      assert Map.keys(approval["decision"]) |> Enum.sort() == ~w(action actor_id at)
    end

    test "a request selects only its item: a stale cancel is refused and the target is the record's",
         %{store: store} do
      owner = self()
      opts = options(store, Permissions.new!(default: :ask))
      agent = fn -> agent(owner, [{"charge", %{"amount" => 10}}]) end
      assert {:ok, %{status: :paused}} = ExAgent.run(agent.(), "one", opts)
      {:ok, [first]} = Continuation.pending(store, "run")
      assert {:ok, %{continuation: ref}} = decide(store, first, :approve)
      assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent.(), ref, opts)

      assert {:ok, %{status: :paused}} = ExAgent.run(agent.(), "two", opts)
      {:ok, [second]} = Continuation.pending(store, "run")
      {:ok, %{revision: revision}} = get(store)
      refute second.run_id == first.run_id
      test_pid = self()

      seen = [
        actor: :host,
        authorize: fn :host, operation, target ->
          send(test_pid, {:target, operation, target.run_id, target.definition})
          {:ok, "human"}
        end
      ]

      # A request read in the first run never cancels the second.
      assert {:error, :stale_request} =
               Continuation.decide(store, %{first | operation_id: "late"}, :cancel, seen)

      refute_received {:target, _, _, _}
      assert {:ok, %{status: :pending, revision: ^revision}} = get(store)

      # Fields copied into a request do not reach the authorizer.
      forged = %{second | run_id: first.run_id, definition: %{"id" => "x", "version" => "9"}}

      assert {:ok, %{status: :approved}} = Continuation.decide(store, forged, :approve, seen)
      assert_received {:target, :approve, run_id, %{"id" => "decisions"}}
      assert run_id == second.run_id
    end

    test "persisted edited arguments that fail validation on resume fail the run without the call",
         %{store: store} do
      owner = self()
      agent = agent(owner, [{"charge", %{"amount" => 10}}])
      opts = options(store, Permissions.new!(default: :ask))
      assert {:ok, %{status: :paused}} = ExAgent.run(agent, "pay", opts)
      {:ok, [request]} = Continuation.pending(store, "run")

      assert {:ok, %{continuation: ref}} =
               decide(store, request, {:approve, args: %{"amount" => 2}},
                 tool: tool(owner, "charge")
               )

      # A writer that bypassed `decide/4` stored arguments the tool rejects;
      # the hash is consistent, so only the loop's revalidation can refuse them.
      {:ok, %{record: ready}} = get(store)
      path = ["execution", "progress", "approvals", request.approval_id, "decision"]
      write!(put_in(ready, path, edited(get_in(ready, path), %{"amount" => "two"})))

      assert {:error, %{reason: {:tool_approval_failed, "charge", {:invalid_args, _}}}} =
               ExAgent.resume(agent, ref, opts)

      refute_received {:effect, _, _}
      refute_received {:model, 2}
    end
  end

  defp agent(owner, calls, opts \\ []) do
    schema = Keyword.get(opts, :schema, schema())
    names = calls |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    tool_calls =
      for {{name, args}, index} <- Enum.with_index(calls),
          do: %Part.ToolCall{tool_name: name, tool_call_id: "#{name}-#{index}", args: args}

    model = %ExAgent.Models.Test{
      script: [
        fn _, _ ->
          send(owner, {:model, 1})
          %ExAgent.Message.Response{finish_reason: :tool_calls, parts: tool_calls}
        end,
        fn messages, _ ->
          send(owner, {:model, 2})
          send(owner, {:model, 2, messages})
          "done"
        end
      ]
    }

    ExAgent.new(model: model, tools: Enum.map(names, &tool(owner, &1, schema)))
  end

  defp tool(owner, name, schema \\ schema()) do
    Tool.new(
      name: name,
      parameters_json_schema: schema,
      concurrency: :exclusive,
      call: fn _ctx, args ->
        send(owner, {:effect, name, args})

        if name == "receipt",
          do: {:unknown, :receipt_lost},
          else: {:ok, "#{name} #{args["amount"]}"}
      end
    )
  end

  defp schema,
    do: %{
      "type" => "object",
      "properties" => %{"amount" => %{"type" => "integer"}},
      "required" => ["amount"],
      "additionalProperties" => false
    }

  defp options(store, permissions),
    do: [
      permissions: permissions,
      continuation: %{
        store: store,
        id: "run",
        durability: :ephemeral,
        expires_at: nil,
        deadline_at: nil,
        lease_ms: 60_000,
        active_time_limit_ms: nil,
        definition: %{"id" => "decisions", "version" => "1"},
        policy: %{"id" => "policy", "version" => "1"},
        model_ref: %{"id" => "test-model", "version" => "1"},
        model_codec: %{
          dump: fn model -> {:ok, %{"index" => model.index}} end,
          load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
        }
      }
    ]

  defp decide(store, %ApprovalRequest{} = request, decision, extra \\ []) do
    Continuation.decide(
      store,
      request,
      decision,
      [actor: :host, authorize: fn :host, _, _ -> {:ok, "human"} end] ++ extra
    )
  end

  defp admin(record, operation),
    do: [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: operation,
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "operator"} end
    ]

  defp get(store), do: Continuation.get(store, "run", diagnostics: true)

  defp edited(decision, args) do
    {:ok, hash} = Record.digest(args)
    %{decision | "args" => args, "args_hash" => hash}
  end

  defp key, do: {@namespace, :agent, "run"}

  defp raw do
    {:ok, physical} = Record.key(key())
    [{^physical, bytes}] = :ets.lookup(__MODULE__, physical)
    bytes
  end

  defp insert!(table, bytes) do
    {:ok, physical} = Record.key(key())
    true = :ets.insert(table, {physical, bytes})
  end

  # Raw bytes, so the Store's own write validation cannot intervene.
  defp write!(record) do
    bytes = Jason.encode!(record)
    insert!(__MODULE__, bytes)
    bytes
  end
end
