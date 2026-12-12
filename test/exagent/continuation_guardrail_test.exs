defmodule ExAgent.ContinuationGuardrailTest do
  use ExUnit.Case, async: true

  alias ExAgent.{
    Continuation,
    Guardrail,
    Handoff,
    Message,
    Permissions,
    Run,
    RunError,
    Server,
    Store,
    Tool
  }

  alias ExAgent.Continuation.{GuardrailEvidence, Outcome, Record}
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test, as: TestModel

  @reviewer "reviewer"
  @review [actor: @reviewer, authorize: &__MODULE__.authorize/3]
  @ask Permissions.new!(default: :ask)
  @output_rejection {:guardrail_tripped, "delivery", :output, "private"}
  @tool_rejection {:guardrail_tripped, "receipt", :tool_output, "private"}
  @interrupted_request_lease_ms 5_000

  def authorize(@reviewer, _, _), do: {:ok, @reviewer}

  defmodule Loss do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record({table, _}, key), do: Store.ETS.load_record(table, key)

    def scan_records({table, _}, namespace, query),
      do: Store.ETS.scan_records(table, namespace, query)

    def transition({table, fault}, key, revision, command) do
      operation = command["operation"]

      mode =
        Agent.get_and_update(fault, fn
          {^operation, mode} -> {mode, nil}
          other -> {nil, other}
        end)

      case mode do
        :before ->
          {:error, :ack_lost}

        :after ->
          {:ok, _} = Store.ETS.transition(table, key, revision, command)
          {:error, :ack_lost}

        nil ->
          Store.ETS.transition(table, key, revision, command)
      end
    end
  end

  defmodule Wrap do
    use ExAgent.Capability
    defstruct [:owner, content: "wrapped-private"]

    @impl true
    def after_tool_call(cap, part, _call, _ctx) do
      send(cap.owner, :wrapped)
      {:ok, %{part | content: cap.content}}
    end
  end

  defmodule WaitInResultHook do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def after_tool_call(cap, part, _, _) do
      send(cap.owner, :wrapping)
      receive do: (:release -> {:ok, part})
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{config: config(Store.scoped({Store.ETS, __MODULE__}, "c7-guardrails"))}
  end

  test "stream policy survives approval and a veto settles only its own model intent", %{
    config: c
  } do
    assert_stream_veto_after_resume(c)
  end

  @tag :postgres
  test "PostgreSQL retains qualified usage and restores a stream veto", %{config: c} do
    store = Store.scoped({Store.Postgres, ExAgent.TestRepo}, Run.new_id("stream-veto"))
    assert_stream_veto_after_resume(%{c | store: store, durability: :durable})
  end

  for backend <- [:ets, :inline, :segmented], scenario <- [:stream, :output, :accepted] do
    if backend != :ets, do: @tag(:postgres)
    @tag :tmp_dir
    test "reconciled #{scenario} response passes the publication guards on #{backend}", %{
      config: c,
      tmp_dir: dir
    } do
      assert_reconciled_response(c, dir, unquote(backend), unquote(scenario))
    end
  end

  defp assert_reconciled_response(c, dir, backend, scenario) do
    c =
      c
      |> Map.put(:store, reconciliation_store(backend, c.store))
      |> Map.put(:lease_ms, @interrupted_request_lease_ms)

    c = %{c | durability: Store.capabilities(c.store).durability}
    parent = self()
    secret = "SECRETW25"
    text = if scenario == :accepted, do: "accepted!", else: secret
    commentary = if scenario == :stream, do: secret, else: "checking!"
    usage = %Message.Usage{input_tokens: 13, output_tokens: 5}

    response =
      Message.new_response(
        [%Part.Text{content: commentary, phase: :commentary}, %Part.Text{content: text}],
        finish_reason: :stop,
        usage: usage
      )

    stream =
      Guardrail.stream(
        "restore",
        fn window ->
          send(parent, {:restored_window, window})

          if window.commentary == secret,
            do: {:tripwire, "withheld"},
            else: :ok
        end,
        max_bytes: 9
      )

    output =
      Guardrail.output("delivery", fn answer ->
        send(parent, {:restored_output, answer})
        if answer == secret, do: {:tripwire, "private"}, else: :ok
      end)

    agent = agent([interrupted_request(parent)], [], [stream, output])
    reference = reconcile_interrupted_request(c, agent, response)

    refute_received {:restored_window, _}
    refute_received {:restored_output, _}
    before = load(c)
    server = start_supervised!({Server, server_options(c, agent)})
    assert {:ok, [%Request{}]} = Server.history(server)
    assert {:ok, %{items: [%Request{}]}} = Server.history_page(server)

    fixture_path = Path.join(dir, "restored.json")
    {:ok, fixture} = ExAgent.Fixture.open(fixture_path, mode: :record)

    result =
      ExAgent.resume_internal(agent, reference,
        continuation: c,
        fixture: fixture,
        on_event: &send(parent, {:resume_event, &1}),
        on_progress: &send(parent, {:resume_progress, &1})
      )

    assert_receive {:restored_window, %{commentary: ^commentary, text: ""}}
    after_resume = load(c)

    if scenario == :accepted do
      assert {:ok, %{output: "accepted!", request_count: 1, usage_status: :complete}} = result
      assert_received {:restored_output, "accepted!"}
      assert after_resume["execution"]["state"] == "completed"
    else
      reason =
        case scenario do
          :stream ->
            refute_received {:restored_output, _}
            {:guardrail_tripped, "restore", :stream, "withheld"}

          :output ->
            assert_received {:restored_output, ^secret}
            {:guardrail_tripped, "delivery", :output, "private"}
        end

      assert {:error, %RunError{reason: ^reason, partial: partial}} = result
      assert partial.usage_status == :complete

      assert %{input_tokens: 13, output_tokens: 5} =
               Message.Usage.known_measurements(partial.usage)

      refute inspect(partial.messages) =~ secret
      assert after_resume["execution"]["state"] == "failed"
      refute after_resume["snapshot"]["message_history"] =~ secret

      for message <- Process.info(self(), :messages) |> elem(1),
          match?({:resume_progress, _}, message) or match?({:resume_event, _}, message) do
        refute inspect(message) =~ secret
      end
    end

    assert before["execution"]["effects"] == after_resume["execution"]["effects"]
    refute_received :provider_started

    if scenario == :stream do
      assert {:error, :not_written} = ExAgent.Fixture.close(fixture)
      refute File.exists?(fixture_path)
    else
      assert {:ok, %{recorded: 0}} = ExAgent.Fixture.close(fixture)
      refute File.read!(fixture_path) =~ secret
    end
  end

  test "accepted reconciled commentary remains in the history of a later request failure", %{
    config: c
  } do
    c = %{c | lease_ms: @interrupted_request_lease_ms}
    parent = self()
    commentary = %Part.Text{phase: :commentary, content: "reviewed commentary"}
    response = Message.new_response([commentary], finish_reason: :stop)

    fail_later = fn ->
      send(parent, :follow_up)
      raise "fixture request failed"
    end

    stream = Guardrail.stream("restore", fn _ -> :ok end)
    output = Guardrail.output("delivery", fn _ -> :ok end)
    agent = agent([interrupted_request(parent), fail_later], [], [stream, output])
    reference = reconcile_interrupted_request(c, agent, response)

    assert {:error, %RunError{partial: partial}} =
             ExAgent.resume(agent, reference, continuation: c)

    assert_received :follow_up
    assert [%Request{}, %Message.Response{parts: [^commentary]}] = partial.messages
  end

  defp interrupted_request(parent) do
    TestModel.stream(
      [
        await: fn ->
          send(parent, :provider_started)
          Process.sleep(:infinity)
        end
      ],
      {:finish, Message.new_response([%Part.Text{content: "unused"}], finish_reason: :stop)}
    )
  end

  defp reconcile_interrupted_request(c, agent, response) do
    {owner, monitor} =
      spawn_monitor(fn -> ExAgent.run(agent, "input", continuation: c, stream_text: true) end)

    on_exit(fn -> Process.exit(owner, :kill) end)
    assert_receive :provider_started, 5_000
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 5_000
    record = load(c)

    Process.sleep(
      max(0, record["execution"]["lease_until"] - System.system_time(:millisecond) + 20)
    )

    assert {:ok, %{status: :uncertain}} =
             Continuation.recover(c.store, c.id, admin(record, "recover"))

    record = load(c)
    assert [{effect_id, _}] = Map.to_list(record["execution"]["effects"])

    assert {:ok, %{continuation: reference}} =
             Continuation.reconcile_model(
               c.store,
               c.id,
               effect_id,
               %{response: response, model_data: %{"index" => 1}},
               admin(record, "reconcile") ++ [agent: agent, continuation: c]
             )

    reference
  end

  defp reconciliation_store(:ets, store), do: store

  defp reconciliation_store(:inline, _) do
    Store.scoped({Store.Postgres, ExAgent.TestRepo}, Run.new_id("reconciled-stream-veto"))
  end

  defp reconciliation_store(:segmented, _) do
    repo = ExAgent.TestRepo
    table = "stream_veto_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    :ok = Store.Postgres.migrate(repo, table)

    for statement <- Store.Postgres.migration_sql(:up, version: 3, table: table),
        do: repo.query!(statement, [], log: false)

    on_exit(fn -> repo.query!("DROP TABLE IF EXISTS #{table} CASCADE", [], log: false) end)
    Store.scoped({Store.Postgres, {repo, table: table, segments: true}}, "stream-veto")
  end

  test "only the schema-valid edited arguments are checked and bound to the intent", %{config: c} do
    parent = self()
    tool = pay(parent)

    check =
      Guardrail.tool_input("limit", fn %{args: %{"amount" => amount}} ->
        send(parent, {:checked, amount})
        if amount > 10, do: {:tripwire, "above_limit"}, else: :ok
      end)

    agent = agent([call(42), "done"], [tool], [check])
    opts = [continuation: c, permissions: @ask]

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "approve", opts)
    refute_received {:checked, _}
    refute_received {:paid, _}
    ref = review(c, {:approve, args: %{"amount" => 4}}, tool)

    assert {:ok, %{output: "done", request_count: 2}} = ExAgent.resume(agent, ref, opts)
    assert_received {:checked, 4}
    assert_received {:paid, %{"amount" => 4}}
    refute_received {:checked, _}
    refute_received {:paid, _}

    record = load(c)
    {id, effect} = tool_effect(record)
    payload = effect["intent"]["payload"]
    cert = payload["guardrail_input"]
    assert cert["decision"] == "allow"
    assert {:ok, cert["value_hash"]} == Record.digest(%{"amount" => 4})
    assert cert["policy_hash"] === frame(record)["guardrail_policy"]["fingerprint"]

    forged =
      put_in(record, ["execution", "effects", id, "intent", "payload", "args"], %{"amount" => 5})

    assert {:error, :invalid_record} = Record.validate(forged, key(c))
  end

  test "a veto of an approval edit closes the call without a dispatch intent", %{config: c} do
    parent = self()
    tool = pay(parent)

    check =
      Guardrail.tool_input("limit", fn
        %{args: %{"amount" => n}} when n > 10 -> {:tripwire, "above_limit"}
        _ -> :ok
      end)

    agent =
      agent(
        [
          call(1),
          fn _, _ ->
            send(parent, :next_model)
            "done"
          end
        ],
        [tool],
        [check]
      )

    opts = [continuation: c, permissions: @ask]
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "approve", opts)
    ref = review(c, {:approve, args: %{"amount" => 40}}, tool)

    assert {:error,
            %RunError{
              reason: {:guardrail_tripped, "limit", :tool_input, "above_limit"},
              partial: %{request_count: 1, messages: messages}
            }} = ExAgent.resume(agent, ref, opts)

    assert [%{status: :not_executed}] = returns(messages)
    refute_received {:paid, _}
    refute_received :next_model

    record = load(c)
    assert record["execution"]["state"] == "failed"
    {id, effect} = tool_effect(record)
    assert effect["intent"]["payload"]["phase"] == "pre_dispatch"

    assert %{"decision" => "tripwire", "stage" => "tool_input", "value_hash" => hash} =
             effect["outcome"]["data"]["guardrail"]

    assert {:ok, ^hash} = Record.digest(%{"amount" => 40})
    assert %{"effect_id" => ^id} = terminal(record)
  end

  test "a changed ordered policy or version rejects resume without a claim or callback", %{
    config: c
  } do
    parent = self()
    tool = pay(parent)

    checks = [
      Guardrail.tool_input("a", fn _ ->
        send(parent, :checked)
        :ok
      end),
      Guardrail.output("b", fn _ ->
        send(parent, :checked)
        :ok
      end)
    ]

    agent = agent([call(1), "done"], [tool], checks)
    opts = [continuation: c, permissions: @ask]
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "approve", opts)
    ref = review(c, :approve, tool)
    saved = load(c)

    for {candidate, resume_opts} <- [
          {%{agent | capabilities: Enum.reverse(checks)}, opts},
          {%{agent | capabilities: []}, opts},
          {agent, Keyword.put(opts, :continuation, put_in(c, [:policy, "version"], "2"))}
        ] do
      assert {:error, %RunError{reason: :continuation_guardrail_policy_changed}} =
               ExAgent.resume(candidate, ref, resume_opts)

      assert load(c) === saved
    end

    refute_received :checked
    refute_received {:paid, _}
    assert {:ok, %{output: "done"}} = ExAgent.resume(agent, ref, opts)
  end

  test "a wrapped tool return is withheld after confirmation and before delivery", %{config: c} do
    parent = self()

    guard =
      Guardrail.tool_output("receipt", fn part ->
        send(parent, {:checked, part.content})
        {:tripwire, "private"}
      end)

    agent =
      agent(
        [
          call(8),
          fn _, _ ->
            send(parent, :next_model)
            "done"
          end
        ],
        [pay(parent)],
        [
          guard,
          %Wrap{owner: parent}
        ]
      )

    assert {:error, %RunError{reason: @tool_rejection, partial: partial}} =
             ExAgent.run_internal(agent, "pay",
               continuation: c,
               on_event: &send(parent, &1)
             )

    assert_received {:paid, %{"amount" => 8}}
    assert_received :wrapped
    assert_received {:checked, "wrapped-private"}
    refute_received :next_model

    assert [%{status: :succeeded, content_withheld: true, content: content}] =
             returns(partial.messages)

    assert content == Tool.Result.withheld()

    assert_received %ExAgent.RunEvent{
      type: :tool_call_finished,
      data: %{return: %{status: :succeeded, content_withheld: true, content: ^content}}
    }

    record = load(c)
    {id, effect} = tool_effect(record)
    assert effect["state"] == "confirmed"
    assert effect["outcome"]["status"] == "succeeded"
    assert effect["outcome"]["data"]["raw_hash"] != effect["outcome"]["data"]["result_hash"]
    assert effect["outcome"]["data"]["guardrail"]["decision"] == "tripwire"
    assert %{"effect_id" => ^id} = terminal(record)
    assert {:ok, %{status: :failed}} = Continuation.get(c.store, c.id)
    refute_received {:paid, _}

    [part] = returns(partial.messages)
    legacy = %{part | status: :tool_error, content_withheld: false}
    data = effect["outcome"]["data"]
    assert {:ok, legacy_outcome} = Outcome.new(legacy, "final", data["raw_hash"])
    legacy_outcome = Outcome.with_guardrail(legacy_outcome, data["guardrail"])
    assert GuardrailEvidence.finalize?(%{"data" => data}, legacy_outcome, legacy)
  end

  test "an owner lost after a raw receipt rechecks the pure policy, with no tool replay", %{
    config: c
  } do
    parent = self()
    seen = start_supervised!({Agent, fn -> false end})

    guard =
      Guardrail.tool_output("receipt", fn part ->
        if Agent.get_and_update(seen, &{&1, true}) do
          send(parent, {:rechecked, part.content})
          {:tripwire, "private"}
        else
          send(parent, {:waiting, part.content})
          receive do: (:finish -> {:tripwire, "private"})
        end
      end)

    c = %{c | lease_ms: 1_500}
    agent = agent([call(2), "done"], [pay(parent)], [guard])
    opts = [continuation: c]
    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(agent, "pay", opts) end)
    assert_receive {:waiting, "raw-private"}, 3_000
    assert_received {:paid, %{"amount" => 2}}
    raw = load(c)
    {_, raw_effect} = tool_effect(raw)
    assert %{"state" => "confirmed", "outcome" => %{"data" => %{"phase" => "raw"}}} = raw_effect

    assert %{status: :succeeded, content: "raw-private", content_withheld: false} =
             ExAgent.Continuation.Frame.outcome(frame(raw), "payment")

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    ref = recover(c, raw)
    assert {:error, %RunError{reason: @tool_rejection}} = ExAgent.resume(agent, ref, opts)
    assert_received {:rechecked, "raw-private"}
    refute_received {:paid, _}
    assert load(c)["execution"]["state"] == "failed"
  end

  test "a timed-out guard on restore keeps the confirmed receipt without replay", %{config: c} do
    parent = self()
    c = %{c | lease_ms: 1_500}

    guard =
      Guardrail.tool_output("receipt", fn %{content: "raw-private"} ->
        send(parent, :checking)
        receive do: (:finish -> :ok)
      end)

    agent = agent([call(2), "done"], [pay(parent)], [guard])
    opts = [continuation: c]
    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(agent, "pay", opts) end)
    assert_receive :checking, 3_000
    assert_received {:paid, _}
    raw = load(c)

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    ref = recover(c, raw)

    assert {:error, %RunError{partial: partial}} =
             ExAgent.resume(%{agent | tool_timeout: 250}, ref, opts)

    assert_received :checking
    refute_received {:paid, _}

    assert [%{status: :succeeded, content_withheld: true, content: notice}] =
             returns(partial.messages)

    assert notice == Tool.Result.withheld()

    assert {_, %{"state" => "confirmed", "outcome" => %{"status" => "succeeded"}}} =
             tool_effect(load(c))
  end

  test "a lost finalize acknowledgement preserves the rejection and skips both callbacks", %{
    config: c
  } do
    parent = self()
    fault = start_supervised!({Agent, fn -> {"finalize_call", :after} end})
    c = with_loss(c, fault, lease_ms: 1_500)

    guard =
      Guardrail.tool_output("receipt", fn _ ->
        send(parent, :checked)
        {:tripwire, "private"}
      end)

    agent = agent([call(1), "done"], [pay(parent)], [guard])
    opts = [continuation: c]
    assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, "pay", opts)
    token = partial.continuation_checkpoint
    assert is_map(token)
    assert_received {:paid, _}
    assert_received :checked

    assert {:ok, %{replayed: true, record: finalized}} =
             Continuation.retry_checkpoint(c.store, token)

    assert {_, %{"outcome" => %{"data" => %{"phase" => "final", "guardrail" => %{}}}}} =
             tool_effect(finalized)

    ref = recover(c, finalized)
    assert {:error, %RunError{reason: @tool_rejection}} = ExAgent.resume(agent, ref, opts)
    refute_received {:paid, _}
    refute_received :checked
    assert load(c)["execution"]["state"] == "failed"
  end

  test "a raw receipt with interrupted result hooks closes without replay or disclosure", %{
    config: c
  } do
    parent = self()

    guard =
      Guardrail.tool_output("receipt", fn _ ->
        send(parent, :checked)
        :ok
      end)

    c = %{c | lease_ms: 1_500}
    agent = agent([call(1), "done"], [pay(parent)], [guard, %WaitInResultHook{owner: parent}])
    opts = [continuation: c]
    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(agent, "pay", opts) end)
    assert_receive :wrapping, 3_000
    assert_received {:paid, _}
    raw = load(c)

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    ref = recover(c, raw)

    assert {:error,
            %RunError{reason: :continuation_guardrail_control_unconfirmed, partial: partial}} =
             ExAgent.resume(agent, ref, opts)

    assert [%{status: :succeeded, content_withheld: true, content: withheld}] =
             returns(partial.messages)

    assert withheld == Tool.Result.withheld()
    refute_received :wrapping
    refute_received :checked
    refute_received {:paid, _}
    assert load(c)["execution"]["state"] == "failed"
  end

  test "a guarded return reaches the model and event only with a finalized certificate", %{
    config: c
  } do
    parent = self()
    guard = Guardrail.tool_output("receipt", fn %{content: "wrapped-private"} -> :ok end)

    agent =
      agent(
        [
          call(1),
          fn messages, _ ->
            send(parent, {:model_returns, returns(messages)})
            "accepted"
          end
        ],
        [pay(parent)],
        [guard, %Wrap{owner: parent}]
      )

    on_event = fn
      %ExAgent.RunEvent{type: :tool_call_finished, data: data} ->
        send(parent, {:finished, data.return, tool_effect(load(c))})

      _ ->
        :ok
    end

    assert {:ok, %{output: "accepted"}} =
             ExAgent.run_internal(agent, "pay", continuation: c, on_event: on_event)

    assert_received {:finished, %{content: "wrapped-private"}, {id, effect}}

    assert %{"phase" => "final", "guardrail" => %{"decision" => "allow"}} =
             effect["outcome"]["data"]

    assert_received {:model_returns, [%{content: "wrapped-private", status: :succeeded}]}
    record = load(c)

    forged =
      update_in(
        record,
        ["execution", "effects", id, "outcome", "data"],
        &Map.delete(&1, "guardrail")
      )

    assert {:error, :invalid_record} = Record.validate(forged, key(c))
  end

  test "a result hook cannot expand the value past the guardrail certification limit", %{
    config: c
  } do
    parent = self()

    guard =
      Guardrail.tool_output("receipt", fn _ ->
        send(parent, :checked)
        :ok
      end)

    wrap = %Wrap{owner: parent, content: String.duplicate("private", 4_000)}
    agent = agent([call(9), "done"], [pay(parent)], [guard, wrap])
    agent = %{agent | max_payload_bytes: 8_192}

    assert {:error, %RunError{reason: {:retention_limit_exceeded, %{boundary: :tool_return}}}} =
             ExAgent.run(agent, "pay", continuation: c)

    assert_received {:paid, _}
    assert_received :wrapped
    refute_received :checked

    assert {_,
            %{
              "state" => "confirmed",
              "outcome" => %{"data" => %{"guardrail" => %{"decision" => "omitted"}}}
            }} =
             tool_effect(load(c))
  end

  test "reconciliation confirms the effect and leaves the returned value subject to its policy",
       %{config: c} do
    parent = self()

    tool = %{
      pay(parent)
      | call: fn _ ->
          send(parent, :effect)
          {:unknown, :lost_receipt}
        end
    }

    guard =
      Guardrail.tool_output("receipt", fn part ->
        send(parent, {:checked, part.content})
        {:tripwire, "private"}
      end)

    agent = agent([call(3), "done"], [tool], [guard])
    opts = [continuation: c]

    assert {:error, %RunError{}} = ExAgent.run(agent, "pay", opts)
    assert_received :effect
    uncertain = load(c)
    assert uncertain["execution"]["state"] == "uncertain"
    {effect_id, _} = tool_effect(uncertain)
    result = %{"status" => "succeeded", "data" => "host-private"}

    assert {:ok, %{status: :ready, continuation: ref}} =
             Continuation.reconcile(
               c.store,
               c.id,
               effect_id,
               result,
               admin(uncertain, "reconcile")
             )

    assert {^effect_id, %{"outcome" => %{"data" => %{"phase" => "raw"}}}} = tool_effect(load(c))
    assert {:error, %RunError{reason: @tool_rejection}} = ExAgent.resume(agent, ref, opts)
    assert_received {:checked, "host-private"}
    refute_received :effect
  end

  test "a deferred return is wrapped and checked on the first claim after supply", %{config: c} do
    parent = self()

    tool = %{
      pay(parent)
      | requires_deferral: true,
        call: fn _ ->
          send(parent, :deferred_effect)
          {:defer, %{"job" => "payment"}}
        end
    }

    guard =
      Guardrail.tool_output("receipt", fn part ->
        send(parent, {:checked, part.content})
        {:tripwire, "private"}
      end)

    agent = agent([call(7), "done"], [tool], [guard, %Wrap{owner: parent}])
    opts = [continuation: c]
    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "pay", opts)
    assert_received :deferred_effect
    refute_received :wrapped
    assert {:ok, [%Continuation.DeferredCall{} = deferred]} = Continuation.pending(c.store, c.id)

    assert {:ok, %{continuation: ref, revision: rev}} =
             Continuation.supply_result(
               c.store,
               deferred,
               {:succeeded, "supplied-private"},
               [tool: tool] ++ @review
             )

    assert {_, %{"outcome" => %{"data" => %{"supplied_revision" => ^rev}}}} = tool_effect(load(c))
    assert {:error, %RunError{reason: @tool_rejection}} = ExAgent.resume(agent, ref, opts)
    assert_received :wrapped
    assert_received {:checked, "wrapped-private"}
    refute_received :deferred_effect
  end

  test "C7 chat publishes the validated output on finish and drops a vetoed turn across restarts",
       %{config: c} do
    parent = self()

    guard =
      Guardrail.output("delivery", fn value ->
        send(parent, {:checked_output, value})
        if value == "private", do: {:tripwire, "private"}, else: :ok
      end)

    model = %TestModel{
      script: [
        "candidate",
        "second candidate",
        fn messages, _ ->
          send(parent, {:next_request, messages})
          "safe"
        end
      ]
    }

    agent =
      ExAgent.new(
        model: model,
        capabilities: [guard],
        output_validators: [
          fn
            "candidate", _ -> {:ok, "published"}
            "second candidate", _ -> {:ok, "private"}
            _, _ -> :ok
          end
        ]
      )

    opts = server_options(c, agent)
    server = start_supervised!({Server, opts}, id: :chat)
    assert {:ok, %{output: "published"}} = Server.chat(server, "first")
    assert_received {:checked_output, "published"}
    assert %{"output" => %{"decision" => "allow"}} = terminal(load(c))
    assert load(c)["snapshot"]["accepted_rows"] == [[1, "published"]]

    assert {:error, %RunError{reason: @output_rejection, partial: %{output: nil}}} =
             Server.chat(server, "rejected")

    assert_received {:checked_output, "private"}
    record = load(c)
    assert record["execution"]["state"] == "failed"
    assert %{"output" => %{"decision" => "tripwire", "value_hash" => hash}} = terminal(record)
    assert Outcome.hash?(hash)
    refute record["snapshot"]["message_history"] =~ "second candidate"
    assert record["snapshot"]["accepted_rows"] == [[1, "published"]]

    assert {:ok, %{items: ["first", "published"]}} =
             Server.history_page(server, projection: :chat)

    stop_supervised!(:chat)
    server = start_supervised!({Server, opts}, id: :chat)

    assert {:ok, %{items: ["first", "published"]}} =
             Server.history_page(server, projection: :chat)

    assert {:ok, %{output: "safe"}} = Server.chat(server, "next")
    assert_received {:next_request, messages}
    refute Message.to_json(messages) =~ "second candidate"
  end

  test "retrying a guarded finish after a lost ACK never rechecks or exposes the candidate", %{
    config: c
  } do
    parent = self()
    fault = start_supervised!({Agent, fn -> {"finish", :after} end})
    c = with_loss(c, fault)

    guard =
      Guardrail.output("delivery", fn _ ->
        send(parent, :checked)
        :ok
      end)

    agent = agent(["visible"], [], [guard])
    opts = server_options(c, agent)
    server = start_supervised!({Server, opts}, id: :chat)

    assert {:error, %RunError{partial: %{continuation_checkpoint: token}}} =
             Server.chat(server, "first")

    assert is_map(token)
    assert_received :checked
    assert {:ok, %{items: ["first", nil]}} = Server.history_page(server, projection: :chat)
    assert :ok = Server.checkpoint(server)
    assert {:ok, %{items: ["first", "visible"]}} = Server.history_page(server, projection: :chat)
    refute_received :checked
  end

  test "destination tool guards reject dynamic inventories and durable delegation before IO", %{
    config: c
  } do
    parent = self()

    model = %TestModel{
      script: [
        fn _, _ ->
          send(parent, :model_io)
          "done"
        end
      ]
    }

    guard = Guardrail.tool_output("receipt", fn _ -> :ok end)
    target = ExAgent.new(model: model, capabilities: [guard])

    rehydrate = fn _ ->
      send(parent, :tool_codec)
      {:ok, []}
    end

    for root <- [handoff([hd(model.script)], target), target] do
      assert {:error,
              %RunError{
                reason:
                  {:unsupported, {:guardrail, :tool_output, :agent_continuation_rehydrate_tools}}
              }} =
               ExAgent.run(root, "go", continuation: Map.put(c, :rehydrate_tools, rehydrate))
    end

    delegate =
      ExAgent.Coordination.delegation_tool(ExAgent.new(model: model),
        continuation: Map.take(c, [:definition, :policy, :model_ref, :model_codec])
      )

    root = handoff(model.script, %{target | tools: [delegate]})

    assert {:error,
            %RunError{
              reason: {:unsupported, {:guardrail, :tool_output, :agent_continuation_delegation}}
            }} = ExAgent.run(root, "go", continuation: c)

    refute_received :model_io
    refute_received :tool_codec
    assert {:error, :not_found} = Store.load_record(c.store, :agent, c.id)
  end

  test "destination tool-input certifies edited arguments under the phase policy", %{config: c} do
    parent = self()
    tool = pay(parent)
    target_tool = %{tool | requires_approval: true}
    before_transfer = %{hd(elem(call(1), 1)) | tool_call_id: "source-payment"}

    source_guard =
      Guardrail.tool_input("origin", fn %{args: args} ->
        send(parent, {:origin_guard, args})
        :ok
      end)

    target_guard =
      Guardrail.tool_input("destination", fn %{args: args} ->
        send(parent, {:target_guard, args})
        if args["amount"] > 10, do: {:tripwire, "above_limit"}, else: :ok
      end)

    target = agent([call(4), "unreachable"], [target_tool], [target_guard])
    root = handoff([{:tool_calls, [before_transfer, transfer()]}], target, [tool], [source_guard])

    assert {:ok, %{status: :paused}} = ExAgent.run(root, "go", continuation: c)
    assert_received {:paid, %{"amount" => 1}}
    refute_received {:target_guard, _}
    ref = review(c, {:approve, args: %{"amount" => 12}}, target_tool)

    assert {:error,
            %RunError{
              reason: {:guardrail_tripped, "destination", :tool_input, "above_limit"},
              partial: %{messages: history}
            }} = ExAgent.resume(root, ref, continuation: c)

    assert_received {:origin_guard, %{"amount" => 12}}
    assert_received {:target_guard, %{"amount" => 12}}
    refute_received {:paid, _}

    assert [%{status: :not_executed}] =
             Enum.filter(returns(history), &(&1.tool_call_id == "payment"))

    record = load(c)
    origin_policy = frame(record)["guardrail_policy"]["fingerprint"]
    {_, source} = effect_for(record, "source-payment")
    assert source["intent"]["payload"]["guardrail_input"]["policy_hash"] == origin_policy
    {id, target} = effect_for(record, "payment")
    assert target["intent"]["payload"]["phase"] == "pre_dispatch"
    cert = target["outcome"]["data"]["guardrail"]
    assert cert["policy_hash"] != origin_policy
    assert {:ok, cert["value_hash"]} == Record.digest(%{"amount" => 12})
    assert %{"effect_id" => ^id} = terminal(record)

    forged =
      put_in(
        record,
        ~w(execution effects) ++ [id] ++ ~w(outcome data guardrail policy_hash),
        origin_policy
      )

    assert {:error, :invalid_record} = Record.validate(forged, key(c))
  end

  test "recovery certifies a destination's raw return without replaying its effect", %{config: c} do
    parent = self()
    seen = start_supervised!({Agent, fn -> false end})

    guard =
      Guardrail.tool_output("receipt", fn part ->
        if Agent.get_and_update(seen, &{&1, true}) do
          send(parent, {:rechecked, part.content})
          {:tripwire, "private"}
        else
          send(parent, {:waiting, part.content})
          receive do: (:finish -> {:tripwire, "private"})
        end
      end)

    c = %{c | lease_ms: 1_500}
    target = agent([call(2), "unreachable"], [pay(parent)], [guard])
    root = handoff([{:tool_calls, [transfer()]}], target)
    opts = [continuation: c]
    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(root, "go", opts) end)
    assert_receive {:waiting, "raw-private"}, 3_000
    assert_received {:paid, %{"amount" => 2}}

    raw = load(c)

    {id,
     %{"state" => "confirmed", "outcome" => %{"data" => %{"phase" => "raw", "raw_hash" => hash}}}} =
      effect_for(raw, "payment")

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    ref = recover(c, raw)

    assert {:error, %RunError{reason: @tool_rejection, partial: partial}} =
             ExAgent.resume(root, ref, opts)

    assert_received {:rechecked, "raw-private"}
    refute_received {:paid, _}

    assert [%{status: :succeeded, content_withheld: true, content: content}] =
             Enum.filter(returns(partial.messages), &(&1.tool_call_id == "payment"))

    assert content == Tool.Result.withheld()
    record = load(c)

    assert {^id,
            %{
              "state" => "confirmed",
              "outcome" => %{
                "data" => %{"phase" => "final", "raw_hash" => ^hash, "guardrail" => cert}
              }
            }} = effect_for(record, "payment")

    assert cert["decision"] == "tripwire"
    assert record["execution"]["state"] == "failed"
  end

  test "a resumed batch keeps its run cap and journals only calls with an active slot", %{
    config: c
  } do
    owner = self()

    tool = %{
      pay(owner)
      | call: fn %{"amount" => n} ->
          send(owner, {:paying, n, self()})
          receive do: (:paid -> n)
        end
    }

    gate = %{pay(owner) | name: "gate", call: fn _ -> "ready" end, requires_approval: true}
    {:tool_calls, [call]} = call(0)
    first = %{call | tool_name: "gate", tool_call_id: "gate"}
    rest = for n <- 1..2, do: %{call | tool_call_id: "payment-#{n}", args: %{"amount" => n}}

    agent = %{
      agent([{:tool_calls, [first]}, {:tool_calls, rest}, "done"], [gate, tool], [])
      | max_concurrent_tools: 2
    }

    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent, "pay", continuation: c, max_concurrent_tools: 1)

    ref = review(c, :approve, gate)
    run = Task.async(fn -> ExAgent.resume(agent, ref, continuation: c) end)

    assert_receive {:paying, 1, first_worker}, 2_000
    refute_receive {:paying, 2, _}, 50
    record = load(c)

    assert {_, %{"state" => "running", "intent" => %{"payload" => %{"phase" => "dispatch"}}}} =
             effect_for(record, "payment-1")

    assert effect_for(record, "payment-2") == nil
    send(first_worker, :paid)
    assert_receive {:paying, 2, second_worker}, 2_000
    send(second_worker, :paid)

    assert {:ok, %{output: "done"}} = Task.await(run)

    for n <- 1..2 do
      assert {_, %{"state" => "confirmed"}} = effect_for(load(c), "payment-#{n}")
    end
  end

  test "a guardless handoff inherits the originating output policy in a streamed run", %{
    config: c
  } do
    parent = self()

    guard =
      Guardrail.output("delivery", fn value ->
        send(parent, {:checked_output, value})
        {:tripwire, "private"}
      end)

    transfer = %Part.ToolCall{
      tool_name: "transfer_to_target",
      tool_call_id: "transfer",
      args: %{}
    }

    destination = agent(["target candidate"], [], [])
    target = Handoff.new(id: "target", description: "Target", agent: destination)

    origin =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [transfer]}]},
        capabilities: [guard],
        handoffs: [target]
      )

    events = origin |> ExAgent.run_stream("route", continuation: c) |> Enum.to_list()

    assert {:error, %RunError{reason: @output_rejection, partial: %{handoff_target: "target"}}} =
             List.last(events)

    assert_received {:checked_output, "target candidate"}
    record = load(c)
    assert record["execution"]["state"] == "failed"
    assert record["snapshot"]["message_history"] == "[]"

    opts = server_options(c, origin)
    server = start_supervised!({Server, opts})
    assert {:ok, %{items: []}} = Server.history_page(server, projection: :chat)
  end

  test "a later handoff inherits earlier checks and certifies each request under its own phase",
       %{
         config: c
       } do
    parent = self()
    input = Guardrail.tool_input("transfer", fn _ -> :ok end)
    output = Guardrail.tool_output("receipt", fn _ -> :ok end)
    tool = %{pay(parent) | requires_approval: true}
    leaf = agent([call(3), "done"], [tool], [output])
    middle = handoff([{:tool_calls, [transfer()]}], leaf, [], [input])
    root = handoff([{:tool_calls, [transfer()]}], middle)
    opts = [continuation: c]

    assert {:ok, %{status: :paused, request_count: 3}} = ExAgent.run(root, "go", opts)
    ref = review(c, :approve, tool)

    saved = load(c)
    changed = put_in(c.policy["version"], "2")

    assert {:error, %RunError{reason: :continuation_guardrail_policy_changed}} =
             ExAgent.resume(root, ref, continuation: changed)

    assert load(c) === saved
    refute_received {:paid, _}

    assert {:ok, %{output: "done", request_count: 4}} = ExAgent.resume(root, ref, opts)
    assert_received {:paid, %{"amount" => 3}}
    refute_received {:paid, _}
    record = load(c)

    journal = frame(record)["handoff"]
    assert %{"target" => middle, "target/target" => leaf} = journal["guardrail_catalog"]

    assert [%{"guardrail_policy" => ^middle}, %{"guardrail_policy" => ^leaf}] =
             journal["transfers"]

    assert {:ok, details} = Continuation.get(c.store, c.id)
    assert details.handoff_policies === %{"target" => c.policy, "target/target" => c.policy}

    {_, payment} = effect_for(record, "payment")
    input = payment["intent"]["payload"]["guardrail_input"]
    output = payment["outcome"]["data"]["guardrail"]
    assert %{"decision" => "allow", "policy_hash" => hash} = input
    assert %{"decision" => "allow", "policy_hash" => ^hash} = output

    for {%{"request_id" => request}, guarded?} <- Enum.zip(journal["transfers"], [false, true]) do
      id =
        ExAgent.Continuation.ToolEvidence.effect_id(
          record["execution"]["run_id"],
          request,
          "transfer"
        )

      certificate = record["execution"]["effects"][id]["intent"]["payload"]["guardrail_input"]
      assert is_map(certificate) == guarded?
      if certificate, do: assert(certificate["policy_hash"] != hash)
    end
  end

  test "a completed legacy handoff restores before the next turn opts into destination guards", %{
    config: c
  } do
    target = agent(["published"], [], [])
    script = [{:tool_calls, [transfer()]}, {:tool_calls, [transfer()]}]
    legacy = handoff(script, target)
    opts = server_options(c, legacy)
    server = start_supervised!({Server, opts}, id: :chat)
    assert {:ok, %{output: "published"}} = Server.chat(server, "first")
    old = load(c)
    refute Map.has_key?(frame(old)["handoff"], "guardrail_catalog")
    assert [transfer] = frame(old)["handoff"]["transfers"]
    refute Map.has_key?(transfer, "guardrail_policy")

    stop_supervised!(:chat)
    guard = Guardrail.output("delivery", fn _ -> {:tripwire, "private"} end)
    current = handoff(script, %{target | capabilities: [guard]})
    server = start_supervised!({Server, server_options(c, current)}, id: :chat)
    assert load(c) === old

    assert {:ok, %{items: ["first", nil, nil, "published"]}} =
             Server.history_page(server, projection: :chat)

    assert {:error, %RunError{reason: @output_rejection}} = Server.chat(server, "second")

    assert {:ok, %{items: ["first", nil, nil, "published"]}} =
             Server.history_page(server, projection: :chat)
  end

  test "a destination output veto retains accepted rows across a Server restart", %{config: c} do
    assert_destination_output_veto(c)
  end

  for segments <- [false, true] do
    @tag :postgres
    test "PostgreSQL restores guarded destinations and accepted rows (segments=#{segments})", %{
      config: c
    } do
      namespace = Run.new_id("c7-destination")
      repo = ExAgent.TestRepo

      descriptor =
        if unquote(segments) do
          table = String.replace(namespace, "-", "_")
          :ok = Store.Postgres.migrate(repo, table)

          for stmt <- Store.Postgres.migration_sql(:up, version: 3, table: table),
              do: repo.query!(stmt, [], log: false)

          on_exit(fn ->
            for version <- [4, 2, 1],
                stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
                do: repo.query!(stmt, [], log: false)
          end)

          {Store.Postgres, {repo, table: table, segments: true}}
        else
          {Store.Postgres, repo}
        end

      assert_destination_output_veto(%{
        c
        | store: Store.scoped(descriptor, namespace),
          durability: :durable
      })
    end
  end

  @tag :postgres
  test "PostgreSQL restores withheld effects and accepted chat rows across C7 turns", %{config: c} do
    parent = self()
    namespace = Run.new_id("c7-guardrails-pg")
    store = Store.scoped({Store.Postgres, ExAgent.TestRepo}, namespace)
    c = %{c | store: store, durability: :durable}
    guard = Guardrail.tool_output("receipt", fn _ -> {:tripwire, "private"} end)
    agent = agent(["published", call(4), "new answer"], [pay(parent)], [guard])
    opts = server_options(c, agent)
    server = start_supervised!({Server, opts}, id: :chat)
    assert {:ok, %{output: "published"}} = Server.chat(server, "first")

    assert {:ok, %{status: :paused}} =
             Server.chat(server, "approve", permissions: @ask, max_concurrent_tools: 1)

    reference = review(c, :approve, pay(parent))

    assert {:error, %RunError{reason: @tool_rejection, partial: partial}} =
             Server.resume(server, reference)

    assert_received {:paid, _}
    record = load(c)

    assert [%{status: :succeeded, content_withheld: true}] = returns(partial.new_messages)
    assert frame(record)["limits"]["max_concurrent_tools"] == 1

    assert {_,
            %{
              "state" => "confirmed",
              "outcome" => %{"status" => "succeeded", "data" => %{"guardrail" => %{}}}
            }} =
             tool_effect(record)

    assert record["execution"]["state"] == "failed"

    stop_supervised!(:chat)
    server = start_supervised!({Server, opts}, id: :chat)

    assert {:ok, %{items: ["first", "published"]}} =
             Server.history_page(server, projection: :chat)

    assert {:ok, %{output: "new answer"}} = Server.chat(server, "next")
    refute_received {:paid, _}
  end

  defp assert_stream_veto_after_resume(c) do
    parent = self()
    tool = pay(parent)
    usage = %Message.Usage{input_tokens: 13, output_tokens: 5}
    terminal = Message.new_response([%Part.Text{content: "never"}], finish_reason: :stop)

    blocked =
      TestModel.stream(
        [
          commentary_delta: "reviewed!",
          usage: usage,
          text_delta: "PRI",
          text_delta: "VATE!!",
          await: fn -> send(parent, :past_veto) end
        ],
        {:finish, terminal}
      )

    rule =
      Guardrail.stream(
        "windows",
        fn
          %{text: "PRIVATE!!"} -> {:tripwire, "private"}
          _ -> :ok
        end,
        max_bytes: 9,
        max_ms: 100
      )

    definition = agent(["published", call(4), blocked], [tool], [rule])
    opts = server_options(c, definition)
    server = start_supervised!({Server, opts}, id: :stream_chat)
    assert {:ok, %{output: "published"}} = Server.chat(server, "first")
    assert {:ok, %{status: :paused}} = Server.chat(server, "approve", permissions: @ask)
    reference = review(c, :approve, tool)

    change = %{rule | window: %{rule.window | max_bytes: 10}}

    assert {:error, %RunError{reason: :continuation_guardrail_policy_changed}} =
             ExAgent.resume(%{definition | capabilities: [change]}, reference,
               continuation: c,
               permissions: @ask,
               stream_text: true
             )

    refute_received {:paid, _}

    assert {:error,
            %RunError{
              reason: {:guardrail_tripped, "windows", :stream, "private"},
              partial: partial
            }} =
             Server.resume(server, reference, stream_text: true)

    assert_received {:paid, _}
    refute_received {:paid, _}
    refute_received :past_veto
    refute inspect(partial) =~ "PRIVATE!!"
    assert partial.usage_status == :partial
    assert partial.cost_status == :unknown
    assert %{input_tokens: 13, output_tokens: 5} = Message.Usage.known_measurements(partial.usage)

    record = load(c)
    assert record["execution"]["state"] == "failed"
    assert [["stream", "windows", 9, 100]] = frame(record)["guardrail_policy"]["rules"]

    assert %{"stream" => %{"stage" => "stream", "decision" => "tripwire"}, "request_id" => id} =
             terminal(record)

    assert {_, %{"state" => "confirmed", "outcome" => %{"status" => "failed"}}} =
             Enum.find(record["execution"]["effects"], fn {_, effect} ->
               effect["intent"]["kind"] == "model" and effect["intent"]["call_id"] == id
             end)

    assert {:error, :invalid_record} =
             record
             |> put_in(
               ~w(execution progress guardrail_terminal stream policy_hash),
               String.duplicate("f", 64)
             )
             |> Record.validate(key(c))

    refute Jason.encode!(record) =~ "PRIVATE!!"
    stop_supervised!(:stream_chat)
    server = start_supervised!({Server, opts}, id: :stream_chat)

    assert {:ok, %{items: ["first", "published"]}} =
             Server.history_page(server, projection: :chat)

    assert {:ok, %{status: :failed}} = Server.continuation(server)
  end

  defp agent(script, tools, capabilities),
    do: ExAgent.new(model: %TestModel{script: script}, tools: tools, capabilities: capabilities)

  defp handoff(script, agent, tools \\ [], guards \\ []) do
    ExAgent.new(
      model: %TestModel{script: script},
      handoffs: [Handoff.new(id: "target", description: "Target", agent: agent)],
      tools: tools,
      capabilities: guards
    )
  end

  defp transfer,
    do: %Part.ToolCall{tool_name: "transfer_to_target", tool_call_id: "transfer", args: %{}}

  defp assert_destination_output_veto(c) do
    parent = self()

    guard =
      Guardrail.output("delivery", fn value ->
        send(parent, {:checked_output, value})
        {:tripwire, "private"}
      end)

    tool = %{pay(parent) | requires_approval: true}
    target = agent([call(4), "private candidate"], [tool], [guard])
    root = handoff(["published", {:tool_calls, [transfer()]}], target)
    opts = server_options(c, root)
    server = start_supervised!({Server, opts}, id: :chat)
    assert {:ok, %{output: "published"}} = Server.chat(server, "first")
    accepted = load(c)["snapshot"]["accepted_rows"]
    assert [_] = accepted
    assert {:ok, %{status: :paused, handoff_target: "target"}} = Server.chat(server, "second")
    reference = review(c, :approve, tool)

    assert {:ok, details} = Continuation.get(c.store, c.id)
    assert details.definition === c.definition
    assert details.policy === c.policy
    assert details.handoff_policies === %{"target" => c.policy}
    refute Map.has_key?(details, :record)

    stop_supervised!(:chat)
    server = start_supervised!({Server, opts}, id: :chat)
    assert {:error, %RunError{reason: @output_rejection}} = Server.resume(server, reference)
    assert_received {:paid, %{"amount" => 4}}
    assert_received {:checked_output, "private candidate"}
    refute_received {:paid, _}

    record = load(c)
    assert record["execution"]["state"] == "failed"
    assert record["snapshot"]["accepted_rows"] === accepted
    refute record["snapshot"]["message_history"] =~ "private candidate"
    assert %{"output" => %{"decision" => "tripwire", "value_hash" => hash}} = terminal(record)
    assert hash == ExAgent.Continuation.GuardrailEvidence.output_hash("private candidate")
    assert {_, %{"state" => "confirmed"}} = effect_for(record, "payment")

    assert {:ok, %{items: ["first", "published"]}} =
             Server.history_page(server, projection: :chat)

    stop_supervised!(:chat)
    server = start_supervised!({Server, opts}, id: :chat)

    assert {:ok, %{items: ["first", "published"]}} =
             Server.history_page(server, projection: :chat)
  end

  defp call(amount),
    do:
      {:tool_calls,
       [%Part.ToolCall{tool_name: "pay", tool_call_id: "payment", args: %{"amount" => amount}}]}

  defp pay(owner) do
    Tool.new(
      name: "pay",
      takes_ctx: false,
      parameters_json_schema: %{
        "type" => "object",
        "properties" => %{"amount" => %{"type" => "integer"}},
        "required" => ["amount"]
      },
      call: fn args ->
        send(owner, {:paid, args})
        "raw-private"
      end
    )
  end

  defp config(store) do
    %{
      store: store,
      id: "conversation",
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 60_000,
      definition: %{"id" => "agent", "version" => "1"},
      policy: %{"id" => "payments", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }
  end

  defp server_options(c, agent),
    do: [
      agent: agent,
      agent_id: c.id,
      namespace: c.store.namespace,
      store: c.store,
      continuation: Map.drop(c, [:store, :id])
    ]

  defp with_loss(c, fault, opts \\ []) do
    store = Store.scoped({Loss, {__MODULE__, fault}}, c.store.namespace)
    c |> Map.put(:store, store) |> Map.merge(Map.new(opts))
  end

  defp review(c, action, tool) do
    assert {:ok, [approval]} = Continuation.pending(c.store, c.id)

    assert {:ok, %{continuation: ref}} =
             Continuation.decide(c.store, approval, action, [tool: tool] ++ @review)

    ref
  end

  defp admin(record, operation_id) do
    [record_id: record["record_id"], revision: record["revision"], operation_id: operation_id] ++
      @review
  end

  defp recover(c, record) do
    Process.sleep(
      max(0, record["execution"]["lease_until"] - System.system_time(:millisecond) + 1)
    )

    assert {:ok, %{status: :ready, continuation: ref}} =
             Continuation.recover(c.store, c.id, admin(record, "recover"))

    ref
  end

  defp key(c), do: {c.store.namespace, :agent, c.id}

  defp load(c) do
    assert {:ok, record} = Store.load_record(c.store, :agent, c.id)
    record
  end

  defp frame(record), do: record["execution"]["progress"]["runtime"]
  defp terminal(record), do: record["execution"]["progress"]["guardrail_terminal"]

  defp tool_effect(record),
    do: Enum.find(record["execution"]["effects"], fn {_, e} -> e["intent"]["kind"] == "tool" end)

  defp effect_for(record, call_id) do
    Enum.find(record["execution"]["effects"], fn {_, e} ->
      e["intent"]["kind"] == "tool" and e["intent"]["call_id"] == call_id
    end)
  end

  defp returns(messages),
    do: for(%Request{parts: parts} <- messages, %Part.ToolReturn{} = p <- parts, do: p)
end
