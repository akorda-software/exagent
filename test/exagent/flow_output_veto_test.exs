defmodule ExAgent.FlowOutputVetoTest do
  use ExUnit.Case, async: false

  alias ExAgent.Coordination.Flow
  alias ExAgent.Continuation.{Frame, Record, Writer}
  alias ExAgent.{Continuation, Message, RunError, Store, TestRepo, Tool}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}

  defmodule GatedStore do
    def capabilities(%{backend: backend}), do: Store.capabilities(backend)

    def load_record(%{backend: {mod, config}}, key), do: mod.load_record(config, key)

    def scan_records(%{backend: {mod, config}}, ns, query),
      do: mod.scan_records(config, ns, query)

    def transition(%{backend: {mod, config}} = gate, key, revision, command) do
      if command["operation"] == gate.operation do
        send(gate.owner, {:before_checkpoint, self(), revision, command})

        receive do
          :commit_checkpoint -> :ok
        after
          10_000 -> exit(:checkpoint_gate_timeout)
        end

        result = mod.transition(config, key, revision, command)
        send(gate.owner, {:checkpoint_result, result})
        result
      else
        mod.transition(config, key, revision, command)
      end
    end
  end

  @schema %{
    "type" => "object",
    "properties" => %{"value" => %{"type" => "integer"}},
    "required" => ["value"],
    "additionalProperties" => false
  }

  @veto_error %{
    "code" => "runtime_error",
    "message" => "Output rejected by a validator.",
    "details" => %{"reason" => "output_validation_failed", "validator_reason" => "business_rule"},
    "omitted" => nil
  }

  test "collect sends a confirmed structured output veto to the merge and runs the queued branch" do
    config = config(ets())
    flow = flow(self())

    result = Flow.run(flow, "input", continuation: config)
    record = load(config)
    root = runtime(record)

    assert match?({:ok, %{status: :succeeded}}, result),
           """
           Expected a collect result, got #{inspect(result, limit: 15)}
           Execution: #{record["execution"]["state"]}
           Node statuses: #{inspect(Enum.map(root["children"], fn {_, node} -> {node["link"]["step_id"], node["status"]} end))}
           Effects: #{inspect(Enum.map(record["execution"]["effects"], fn {_, effect} -> {effect["intent"]["kind"], effect["state"]} end))}
           """

    {:ok, result} = result
    assert result.request_count == 2 and result.tool_calls == 0
    assert [a, b] = result.output
    assert %{"id" => "A", "status" => "failed", "output" => nil, "error" => @veto_error} = a
    assert %{"id" => "B", "status" => "succeeded", "output" => "B"} = b
    assert [step_a, _] = result.steps

    assert [
             %ToolReturn{tool_call_id: "typed", status: :failed},
             %ToolReturn{tool_call_id: "skip", status: :not_executed}
           ] = Enum.filter(Message.parts(step_a.messages), &match?(%ToolReturn{}, &1))

    assert_received {:merge, [^a, ^b]}
    assert_received {:request, "A"}
    assert_received {:request, "B"}
    assert_received :validator
    refute_received {:request, _}
    refute_received :tool
    assert record["execution"]["state"] == "completed"
    ref = result.continuation
    assert {:ok, ^result} = Flow.resume(flow, ref, continuation: config)
    refute_received :validator
    refute_received {:merge, _}
  end

  test "fail_fast keeps the live veto reason and closes without the queued branch or merge" do
    config = config(ets())
    flow = flow(self(), failure_policy: :fail_fast)

    assert {:error,
            %RunError{reason: {:output_validation_failed, :business_rule}, partial: result}} =
             Flow.run(flow, "input", continuation: config)

    assert result.error_step_id == "A" and result.error_phase == :execute
    assert [%{status: :failed, error: @veto_error}, %{status: :not_started}] = result.steps
    assert result.request_count == 1 and result.tool_calls == 0
    assert load(config)["execution"]["state"] == "failed"

    assert {:error, %RunError{reason: {:workflow_failed, @veto_error}}} =
             Flow.resume(flow, result.continuation, continuation: config)

    assert_received {:request, "A"}
    assert_received :validator
    refute_received :validator
    refute_received {:request, _}
    refute_received {:merge, _}
    refute_received :tool
  end

  test "a router applies collect to its selected branch's veto" do
    config = config(ets())
    flow = flow(self(), kind: :router)

    assert {:ok, result} = Flow.run(flow, "input", continuation: config)
    assert [%{"id" => "A", "status" => "failed", "error" => @veto_error}] = result.output
    assert [%{status: :failed}, %{status: :not_started}] = result.steps
    assert result.request_count == 1
    refute_received {:request, "B"}
  end

  test "collect closes a veto while a different branch still has an open Model intent" do
    config = config(ets())
    owner = self()

    flow = flow(owner, max_concurrency: 2, before_a: gate(owner, "A"), before_b: gate(owner, "B"))
    wrapped = %{config | store: gated(config.store, "flow_branch_done")}
    task = Task.async(fn -> Flow.run(flow, "input", continuation: wrapped) end)

    assert_receive {:request, "A"}, 5_000
    assert_receive {:branch_waiting, "A", a}, 5_000
    assert_receive {:request, "B"}, 5_000
    assert_receive {:branch_waiting, "B", b}, 5_000
    send(a, :release_model)
    assert_receive {:before_checkpoint, writer, _, _}, 5_000

    send(writer, :commit_checkpoint)
    assert_receive {:checkpoint_result, {:ok, %{record: closed}}}, 5_000

    assert [%{"status" => "failed", "error" => @veto_error}] =
             Enum.filter(Map.values(runtime(closed)["children"]), &(&1["link"]["step_id"] == "A"))

    assert Record.unresolved?(closed["execution"])
    send(b, :release_model)
    assert {:ok, %{request_count: 2}} = Task.await(task, 5_000)
  end

  test "expiry preserves a certified fail-fast drain when the owner dies during a sibling model" do
    config = %{config(ets(), 1_500) | expires_at: System.system_time(:millisecond) + 2_000}
    owner = self()

    flow =
      flow(owner,
        failure_policy: :fail_fast,
        max_concurrency: 2,
        before_a: gate(owner, "A"),
        before_b: gate(owner, "B")
      )

    wrapped = %{config | store: gated(config.store, "flow_branch_done")}
    {attempt, monitor} = spawn_monitor(fn -> Flow.run(flow, "input", continuation: wrapped) end)
    on_exit(fn -> if Process.alive?(attempt), do: Process.exit(attempt, :kill) end)

    assert_receive {:branch_waiting, "A", a}, 5_000
    assert_receive {:branch_waiting, "B", b}, 5_000
    send(a, :release_model)
    assert_receive {:before_checkpoint, writer, _, _}, 5_000

    stopped = load(config)
    assert %{"reason" => "fatal", "state" => "draining"} = runtime(stopped)["frontier"]
    assert Record.model_only_uncertainty?(stopped["execution"])
    writer_monitor = Process.monitor(writer)
    b_monitor = Process.monitor(b)
    Process.exit(attempt, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^attempt, :killed}, 5_000
    assert_receive {:DOWN, ^writer_monitor, :process, ^writer, :killed}, 5_000
    assert_receive {:DOWN, ^b_monitor, :process, ^b, _}, 5_000

    Process.sleep(max(config.expires_at - System.system_time(:millisecond) + 15, 0))

    admin = [
      record_id: stopped["record_id"],
      revision: stopped["revision"],
      operation_id: "recover-fatal-drain",
      actor: "host",
      authorize: fn actor, _, _ -> {:ok, actor} end
    ]

    assert {:ok, %{status: :uncertain, revision: recovered_rev}} =
             Continuation.recover(config.store, config.id, admin)

    close_opts = Keyword.merge(admin, revision: recovered_rev, operation_id: "expire-fatal-drain")

    assert {:ok, %{status: :expired}} =
             Continuation.decide(config.store, config.id, :expire, close_opts)

    expired = load(config)
    assert runtime(expired) === runtime(stopped)

    assert {:error,
            %RunError{reason: :expired, partial: %{request_count: 2, usage_status: :unknown}}} =
             Flow.resume(flow, Record.runtime_reference(expired, config.id), continuation: config)

    refute_received {:merge, _}
  end

  defp gate(owner, id) do
    fn ->
      send(owner, {:branch_waiting, id, self()})

      receive do
        :release_model -> :ok
      end
    end
  end

  test "a closure drain includes live descendants and excludes sibling workers" do
    child = %{"children" => %{"descendant" => %{"parent_run_id" => "parent"}}}
    parent = %{"link" => %{"kind" => "step", "step_id" => "A"}}
    root = put_in(child, ["children", "parent"], parent)
    monitor = make_ref()
    reply = make_ref()
    from = {self(), reply}
    identity = {"attempt", "descendant", "request", "tool-call", :tool}
    worker = %{pid: self(), monitor: monitor, done: true, down: false}

    state = %{
      record: %{"execution" => %{"progress" => %{"runtime" => root}}},
      workers: %{
        identity => worker,
        {"attempt", "branch:B", nil, nil, :branch} => %{worker | monitor: make_ref()}
      },
      drain_waiters: []
    }

    assert {:noreply, waiting} = Writer.handle_call({:drain_node, "branch:A"}, from, state)

    assert {:noreply, drained} =
             Writer.handle_info({:DOWN, monitor, :process, self(), :normal}, waiting)

    assert drained.drain_waiters == []
    assert_received {^reply, :ok}
  end

  for {name, expects_hint?} <- [ordinary: true, mixed: true, raised: false, invalid_return: false] do
    @validator_case name
    @expects_hint expects_hint?

    test "#{name} failure cannot certify a veto" do
      config = config(ets())
      flow = flow(self(), validators: validators(@validator_case))

      assert {:error, %RunError{reason: {:output_validation_failed, reason}} = error} =
               Flow.run(flow, "input", continuation: config)

      if @expects_hint do
        assert reason == :business_rule
        assert Exception.message(error) =~ "{:pure, fun/1}"
        assert error.hint == :flow_output_veto_requires_pure_validators
      else
        refute Exception.message(error) =~ "{:pure, fun/1}"
        assert error.hint == nil
      end

      record = load(config)
      assert record["execution"]["state"] == "claimed"
      assert runtime(record)["output_resolutions"] == %{}
      refute_received {:request, "B"}
      refute_received {:merge, _}
    end
  end

  defp validators(:ordinary), do: [fn _, _ -> {:error, :business_rule} end]

  defp validators(:mixed),
    do: [fn value, _ -> {:ok, value} end, {:pure, fn _ -> {:error, :business_rule} end}]

  defp validators(:raised), do: [{:pure, fn _ -> raise "checker failed" end}]
  defp validators(:invalid_return), do: [{:pure, fn _ -> :unknown end}]

  test "schema rejection retains the retry path even with pure validators" do
    config = config(ets())
    flow = flow(self(), args: %{"value" => "invalid"}, output_retries: 0)

    assert {:ok, %{output: [a, _]}} = Flow.run(flow, "input", continuation: config)

    assert %{
             "status" => "failed",
             "error" => %{"details" => %{"reason" => "output_retries_exhausted"}}
           } = a

    assert [%{"decision" => "retry"}] = Map.values(runtime(load(config))["output_resolutions"])
    refute_received :validator
  end

  test "ETS restarts between veto certification and closure with exact record bindings" do
    assert_restart(config(ets()), check_tampering: true)
  end

  test "ETS resumes a fail-fast veto before closing the branch or workflow" do
    assert_restart(config(ets()), failure_policy: :fail_fast)
  end

  test "a previous confirmed response can be validated without replaying a model or tool" do
    config = config(ets())

    original =
      flow(self(),
        first_tool: true,
        validators: [fn %{"value" => 7}, _ -> {:error, :business_rule} end]
      )

    assert {:error, %RunError{reason: {:output_validation_failed, :business_rule}}} =
             Flow.run(original, "input", continuation: config)

    assert_received {:request, "A tool"}
    assert_received :tool
    assert_received {:request, "A"}
    refute_received {:request, "B"}

    record = load(config)
    assert runtime(record)["output_resolutions"] == %{}
    ready = recover(config, record)
    ref = Record.runtime_reference(ready, config.id)

    assert {:ok, %{request_count: 3, tool_calls: 1, output: [%{"error" => @veto_error}, _]}} =
             Flow.resume(flow(self(), first_tool: true), ref, continuation: config)

    assert_received {:load, "A"}
    assert_received :validator
    assert_received {:request, "B"}
    refute_received {:request, _}
    refute_received :tool
  end

  for {representation, segmented?} <- [inline: false, segmented: true] do
    @tag :postgres
    @tag segmented: segmented?
    test "private PostgreSQL #{representation} restarts between veto certification and closure",
         c do
      table = "flow_veto_#{System.unique_integer([:positive])}"
      :ok = Store.Postgres.migrate(TestRepo, table)

      if c.segmented do
        for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
            do: TestRepo.query!(sql)
      end

      on_exit(fn ->
        for version <- [2, 1],
            sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
            do: TestRepo.query!(sql)
      end)

      cfg = config({Store.Postgres, {TestRepo, table: table, segments: c.segmented}}, 3_000)
      assert_restart(cfg)
    end
  end

  defp assert_restart(config, opts \\ []) do
    policy = opts[:failure_policy] || :collect
    flow = flow(self(), first_tool: true, failure_policy: policy)
    wrapped = %{config | store: gated(config.store, "flow_branch_done")}
    {attempt, monitor} = spawn_monitor(fn -> Flow.run(flow, "input", continuation: wrapped) end)

    assert_receive {:before_checkpoint, writer, revision, close}, 5_000
    assert %{"operation" => "flow_branch_done", "payload" => %{"branch_id" => "A"}} = close
    assert_received {:request, "A tool"}
    assert_received :tool
    assert_received {:request, "A"}
    assert_received :validator
    refute_received {:request, "B"}
    refute_received {:merge, _}

    stopped = load(config)
    assert stopped["revision"] == revision
    assert stopped["execution"]["state"] == "claimed"
    assert Record.unresolved?(stopped["execution"]) == false
    root = runtime(stopped)

    assert [%{"status" => "running"}] =
             Enum.filter(Map.values(root["children"]), &(&1["link"]["kind"] == "step"))

    assert %{"kind" => "output", "error" => @veto_error, "run_id" => run, "request_id" => request} =
             root["flow"]["failures"]["A"]

    assert %{
             "decision" => "veto",
             "veto" => %{"output_ref" => %{"id" => "output-A", "version" => "1"}}
           } =
             root["output_resolutions"][request]

    writer_monitor = Process.monitor(writer)
    assert {:monitored_by, monitors} = Process.info(writer, :monitored_by)
    assert self() in monitors
    Process.exit(attempt, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^attempt, :killed}, 5_000
    assert_receive {:DOWN, ^writer_monitor, :process, ^writer, :killed}, 5_000
    assert load(config) == stopped
    if opts[:check_tampering], do: assert_bound_veto(config, stopped, run, request)

    ready = recover(config, stopped)
    ref = Record.runtime_reference(ready, config.id)
    changed = flow(self(), first_tool: true, failure_policy: policy, output_version: "2")

    assert {:error, %RunError{reason: :composition_definition_changed}} =
             Flow.resume(changed, ref, continuation: config)

    assert load(config) == ready

    assert {:error, :conflict} =
             Store.transition(config.store, :agent, config.id, revision, close)

    case Flow.resume(flow, ref, continuation: config) do
      {:ok, result} when policy == :collect ->
        assert result.request_count == 3 and result.tool_calls == 1

        assert [%{"status" => "failed", "error" => @veto_error}, %{"output" => "B"}] =
                 result.output

        assert_received {:request, "B"}
        assert_received {:merge, _}

      {:error, %RunError{reason: {:workflow_failed, @veto_error}, partial: result}}
      when policy == :fail_fast ->
        assert result.request_count == 2 and result.tool_calls == 1
        assert [%{status: :failed, error: @veto_error}, %{status: :not_started}] = result.steps
        refute_received {:merge, _}

      other ->
        flunk("Unexpected resumed outcome: #{inspect(other, limit: 10)}")
    end

    refute_received {:request, _}
    refute_received :tool
    refute_received :validator
    refute_received {:load, "A"}
  end

  defp assert_bound_veto(config, record, run, request) do
    key = {config.store.namespace, :agent, config.id}
    path = ~w(execution progress runtime output_resolutions) ++ [request, "veto"]
    assert :ok = Record.validate(record, key)

    for {field, value} <- [
          {"output_ref", %{"id" => "output-A", "version" => "2"}},
          {"call_hash", String.duplicate("a", 64)}
        ] do
      assert {:error, :invalid_record} =
               Record.validate(put_in(record, path ++ [field], value), key)
    end

    assert Frame.branch_closable11?(record, "A")

    pending =
      record
      |> put_in(~w(execution progress runtime children) ++ ["descendant"], %{
        "parent_run_id" => run
      })
      |> put_in(["execution", "effects", "pending"], %{
        "state" => "running",
        "intent" => %{"payload" => %{"run_id" => "descendant"}}
      })

    refute Frame.branch_closable11?(pending, "A")
  end

  defp recover(config, record) do
    record = expire_test_claim(config, record)

    assert {:ok, %{status: :ready, record: ready}} =
             Continuation.recover(config.store, config.id,
               record_id: record["record_id"],
               revision: record["revision"],
               operation_id: "recover-before-close",
               actor: "host",
               authorize: fn actor, :recover, _ -> {:ok, actor} end,
               diagnostics: true
             )

    assert ready["execution"]["effects"] == record["execution"]["effects"]
    ready
  end

  defp expire_test_claim(%{store: %{store: {Store.ETS, table}} = store, id: id}, record) do
    key = {store.namespace, :agent, id}
    {:ok, physical} = Record.key(key)
    expired = put_in(record, ["execution", "lease_until"], record["updated_at"])
    {:ok, bytes} = Record.encode(expired, key)
    true = :ets.insert(table, {physical, bytes})
    expired
  end

  defp expire_test_claim(_, record) do
    wait = max(record["execution"]["lease_until"] - System.system_time(:millisecond) + 20, 0)
    Process.sleep(wait)
    record
  end

  defp flow(owner, opts \\ []) do
    request = fn id, response, gate ->
      fn _, _ ->
        send(owner, {:request, id})
        if gate, do: gate.()
        response
      end
    end

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        takes_ctx: false,
        call: fn _ ->
          send(owner, :tool)
          "confirmed"
        end
      )

    typed = %ToolCall{
      tool_name: "final_result",
      tool_call_id: "typed",
      args: opts[:args] || %{"value" => 7}
    }

    skipped = %ToolCall{tool_name: "effect", tool_call_id: "skip", args: %{}}
    first = %ToolCall{skipped | tool_call_id: "once"}
    script = [request.("A", {:tool_calls, [typed, skipped]}, opts[:before_a])]

    script =
      if opts[:first_tool],
        do: [request.("A tool", {:tool_calls, [first]}, nil) | script],
        else: script

    a =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: script},
        tools: [tool],
        output: @schema,
        output_retries: Keyword.get(opts, :output_retries, 1),
        output_validators:
          opts[:validators] ||
            [
              {:pure,
               fn %{"value" => 7} ->
                 send(owner, :validator)
                 {:error, :business_rule}
               end}
            ]
      )

    b = ExAgent.new(model: %ExAgent.Models.Test{script: [request.("B", "B", opts[:before_b])]})
    kind = opts[:kind] || :parallel

    Flow.new(
      id: "output-veto",
      version: "1",
      kind: kind,
      select_version: if(kind == :router, do: "1"),
      select: if(kind == :router, do: fn _ -> {:ok, "A"} end),
      max_concurrency: opts[:max_concurrency] || 1,
      failure_policy: opts[:failure_policy] || :collect,
      merge_version: "1",
      merge: fn outcomes ->
        send(owner, {:merge, outcomes})
        {:ok, outcomes}
      end,
      steps: [step("A", a, opts[:output_version] || "1", owner), step("B", b, "1", owner)]
    )
  end

  defp step(id, agent, version, owner) do
    %{
      id: id,
      agent: agent,
      definition: ref(id),
      policy: ref("policy"),
      model_ref: ref("model"),
      output_ref: %{"id" => "output-" <> id, "version" => version},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, d ->
          send(owner, {:load, id})
          {:ok, %{m | index: d["index"]}}
        end
      }
    }
  end

  defp config(backend, lease_ms \\ 30_000) do
    store = Store.scoped(backend, "flow-veto-test")

    %{
      store: store,
      id: "flow-#{System.unique_integer([:positive])}",
      policy: ref("policy"),
      durability: Store.capabilities(store).durability,
      expires_at: nil,
      lease_ms: lease_ms
    }
  end

  defp ets do
    start_supervised!({Store.ETS, name: __MODULE__})
    {Store.ETS, __MODULE__}
  end

  defp gated(store, operation) do
    Store.scoped(
      {GatedStore, %{backend: store.store, owner: self(), operation: operation}},
      store.namespace
    )
  end

  defp load(config) do
    assert {:ok, record} = Store.load_record(config.store, :agent, config.id)
    record
  end

  defp runtime(record), do: record["execution"]["progress"]["runtime"]
  defp ref(id), do: %{"id" => id, "version" => "1"}
end
