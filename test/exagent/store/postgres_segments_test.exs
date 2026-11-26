defmodule ExAgent.Store.PostgresSegmentsTest do
  use ExUnit.Case, async: false

  alias ExAgent.{
    Continuation,
    Guardrail,
    Handoff,
    Jobs.Durable,
    Message,
    RuntimeIdentity,
    Server,
    Session,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Continuation.{ScopeLedger, Storage}
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.PublishedContinuationFixture, as: Published
  alias ExAgent.Server.Snapshot
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  @moduletag :postgres
  @published Path.expand("../../fixtures/published-2.3.0", __DIR__)
  @observer __MODULE__.Observer

  defmodule LostFinishRepo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres

    defoverridable transaction: 2

    def transaction(fun, opts) do
      case super(fun, opts) do
        {:ok, %{receipt: %{"operation" => "finish", "revision" => revision}, replayed: false}} ->
          send(
            Process.whereis(ExAgent.Store.PostgresSegmentsTest.Observer),
            {:lost_finish_ack, revision}
          )

          {:error, :unavailable}

        {:ok,
         %{
           receipt: %{"operation" => "begin_effect", "revision" => revision},
           record: %{
             "execution" => %{
               "definition" => %{"id" => "unconfirmed"},
               "effects" => effects
             }
           },
           replayed: false
         }} = result ->
          if Enum.any?(effects, fn {_, effect} ->
               match?(%{"state" => "running", "intent" => %{"kind" => "tool"}}, effect)
             end) do
            send(
              Process.whereis(ExAgent.Store.PostgresSegmentsTest.Observer),
              {:lost_intent_ack, revision}
            )

            {:error, :unavailable}
          else
            result
          end

        result ->
          result
      end
    end
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: prefix(), create_schema: false)
  end

  defmodule Worker do
    use ExAgent.Jobs.Durable, queue: :pg_segments, segments: true

    @impl ExAgent.Jobs.Durable
    def resolve(_, %{"id" => "handoff"} = ref) do
      observer = Process.whereis(ExAgent.Store.PostgresSegmentsTest.Observer)
      target_call = %Part.ToolCall{tool_name: "approved", tool_call_id: "job-target", args: %{}}

      tool =
        Tool.new(
          name: "approved",
          requires_approval: true,
          call: fn _, _ ->
            send(observer, :approved_job_effect)
            "confirmed"
          end
        )

      target =
        ExAgent.new(
          model: %TestModel{
            script: [
              fn _, _ ->
                send(observer, :job_target_request)
                {:tool_calls, [target_call]}
              end,
              "specialist completed the job"
            ]
          },
          tools: [tool]
        )

      route =
        Handoff.new(id: "job_target", description: "Complete the durable job", agent: target)

      transfer = %Part.ToolCall{
        tool_name: "transfer_to_job_target",
        tool_call_id: "job-transfer",
        args: %{"note" => "carry this"}
      }

      root =
        ExAgent.new(
          model: %TestModel{
            script: [
              fn _, _ ->
                send(observer, :job_source_request)
                {:tool_calls, [transfer]}
              end
            ]
          },
          handoffs: [route]
        )

      {:ok, root,
       %{
         definition: ref,
         policy: ref,
         model_ref: ref,
         model_codec: %{
           dump: fn model -> {:ok, %{"index" => model.index}} end,
           load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
         }
       }, []}
    end

    def resolve(_, ref) do
      tool =
        Tool.new(
          name: "confirm",
          takes_ctx: false,
          call: fn _ ->
            send(Process.whereis(ExAgent.Store.PostgresSegmentsTest.Observer), :job_effect_ran)
            "confirmed"
          end
        )

      Durable.tool(ref, tool, ref)
    end
  end

  setup do
    table = "pg_segments_#{System.unique_integer([:positive])}"
    :ok = Store.Postgres.migrate(TestRepo, table)

    on_exit(fn ->
      for version <- [2, 1],
          stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: sql(stmt)
    end)

    %{
      table: table,
      inline: {Store.Postgres, {TestRepo, table: table}},
      segmented: {Store.Postgres, {TestRepo, table: table, segments: true}}
    }
  end

  test "published records keep their exact ledger and receipts on the first segmented approval",
       c do
    namespace = Published.namespace()
    inline = Store.scoped(c.inline, namespace)
    segmented = Store.scoped(c.segmented, namespace)

    records =
      for id <- Published.ids() do
        bytes = File.read!(Path.join(@published, id <> ".json"))

        sql("INSERT INTO #{c.table} (key, data) VALUES ($1, $2)", [
          key(namespace, :agent, id),
          bytes
        ])

        assert {:ok, record} = Store.load_record(inline, :agent, id)
        {id, bytes, record}
      end

    migrate(c, :up)
    {Store.Postgres, config} = c.segmented
    assert {:error, :run_header_missing} = Continuation.list_runs(segmented)

    assert {:error, {:run_header_missing, %{namespace: ^namespace, id: id}}} =
             Store.Postgres.verify_run_headers(config)

    assert id in Published.ids()
    assert :ok = Store.Postgres.rebuild_run_headers(config)
    assert :ok = Store.Postgres.verify_run_headers(config)
    assert {:ok, %{items: items, cursor: nil}} = Continuation.list_runs(segmented)
    assert Enum.sort(Enum.map(items, & &1.id)) == Enum.sort(Published.ids())

    for {id, bytes, record} <- records do
      assert [[^bytes, nil]] =
               sql("SELECT data, segment_refs FROM #{c.table} WHERE key = $1", [
                 key(namespace, :agent, id)
               ]).rows

      assert {:ok, ^record} = Store.load_record(segmented, :agent, id)
      assert {:ok, detail} = Continuation.get(segmented, id)
      summary = Enum.find(items, &(&1.id == id))
      assert Map.take(detail, Map.keys(summary)) == summary
    end

    {"tree", _, original} = List.keyfind(records, "tree", 0)
    ledger = original["execution"]["progress"]["runtime"]["scope"]
    run_id = original["execution"]["run_id"]
    assert {:ok, usage} = ScopeLedger.usage(ledger, run_id)
    assert usage.input_tokens > 0
    assert Usage.to_map(usage)["accounting"]["cost"]["cents"] == nil

    assert {:ok, [request]} = Continuation.pending(segmented, "tree")

    opts = [
      actor: "host",
      authorize: fn actor, :approve, _ -> {:ok, actor} end,
      diagnostics: true
    ]

    assert {:ok, %{continuation: ref, record: approved, receipt: receipt}} =
             Continuation.decide(segmented, request, :approve, opts)

    assert {:ok, ^approved} = Store.load_record(segmented, :agent, "tree")
    assert approved["execution"]["progress"]["runtime"]["scope"] === ledger

    assert {:ok, ^usage} =
             ScopeLedger.usage(approved["execution"]["progress"]["runtime"]["scope"], run_id)

    assert Map.delete(approved["receipts"], request.operation_id) === original["receipts"]
    assert approved["receipts"][request.operation_id] === receipt

    assert {:ok, %{replayed: true, receipt: ^receipt}} =
             Continuation.decide(segmented, request, :approve, opts)

    assert length(fragments(c, key(namespace, :agent, "tree"))) > 1
    wrong_layout = {:error, {:store_option_required, :segments, true}}
    assert ^wrong_layout = Store.load_record(inline, :agent, "tree")
    assert ^wrong_layout = Continuation.get(inline, "tree")
    assert ^wrong_layout = Continuation.list_runs(inline)

    assert ^wrong_layout =
             Store.transition(
               inline,
               :agent,
               "tree",
               approved["revision"],
               Fixture.command("cancel")
             )

    {agent, config} = Published.tree(self(), segmented)

    # Simulate the approved v3 candidate with only its original journal.
    sql("UPDATE #{c.table} SET continuation_header = NULL WHERE key = $1", [
      key(namespace, :agent, "tree")
    ])

    assert {:error, :run_header_missing} = Continuation.list_runs(segmented)

    assert {:ok, %{status: :succeeded, output: "root done"}} =
             ExAgent.resume(agent, ref, continuation: %{config | durability: :durable})

    assert_received {:effect, "child-effect"}
    refute_received {:effect, "sibling"}
    assert {:ok, %{items: items}} = Continuation.list_runs(segmented, status: :completed)
    assert Enum.any?(items, &(&1.id == "tree"))
  end

  test "a v3 manifest regains a verifiable header without rewriting the journal", c do
    migrate(c, :up)
    {Store.Postgres, config} = c.segmented
    {namespace, kind, id} = Fixture.key()
    physical = key(namespace, kind, id)
    store = Store.scoped(c.segmented, namespace)

    create =
      put_in(Fixture.create(), ["payload", "snapshot", "metadata"], %{
        "body" => String.duplicate("contained ☃ ", 2_000)
      })

    assert {:ok, %{record: record}} = Store.transition(store, kind, id, :absent, create)
    body_fields = "data, segment_refs, segment_digest, updated_at"
    root = fn -> sql("SELECT #{body_fields} FROM #{c.table} WHERE key = $1", [physical]).rows end
    before = root.()
    fragments = fragments(c, physical)
    assert length(fragments) > 1

    for statement <- Store.Postgres.migration_sql(:down, version: 4, table: c.table),
        do: sql(statement)

    assert {:ok, ^record} = Store.load_record(store, kind, id)

    assert {:error, {:store_migration_required, 4}} = Continuation.list_runs(store)

    for statement <- Store.Postgres.migration_sql(:up, version: 4, table: c.table),
        do: sql(statement)

    assert {:error, :run_header_missing} = Continuation.list_runs(store)

    assert {:error, {:run_header_missing, %{namespace: ^namespace, id: ^id}}} =
             Store.Postgres.verify_run_headers(config)

    assert :ok = Store.Postgres.rebuild_run_headers(config)
    assert :ok = Store.Postgres.verify_run_headers(config)
    assert :ok = Store.Postgres.rebuild_run_headers(config)
    assert root.() == before
    assert fragments(c, physical) === fragments

    assert {:ok, %{items: [%{id: ^id, status: :ready, revision: 1}] = headers}} =
             Continuation.list_runs(store)

    # A direct fragment edit is outside Store CAS. The list still reads only
    # the header. Journal reads and verification check the fragment digest.
    [[fragment, _, body] | _] = fragments
    sql("UPDATE #{c.table} SET data = $2 WHERE key = $1", [fragment, body <> " "])
    assert {:ok, %{items: ^headers}} = Continuation.list_runs(store)
    assert {:error, :invalid_record} = Continuation.get(store, id)
    assert {:error, :invalid_record} = Store.Postgres.verify_run_headers(config)
    assert {:error, :invalid_record} = Store.Postgres.rebuild_run_headers(config)
    sql("UPDATE #{c.table} SET data = $2 WHERE key = $1", [fragment, body])
    assert :ok = Store.Postgres.verify_run_headers(config)
    assert {:ok, ^record} = Store.load_record(store, kind, id)
  end

  test "a missing SQL 4 index blocks lists and C7 mutations even with a valid header", c do
    migrate(c, :up)
    {Store.Postgres, config} = c.segmented
    {namespace, kind, id} = Fixture.key()
    store = Store.scoped(c.segmented, namespace)
    [drop_index, _] = Store.Postgres.migration_sql(:down, version: 4, table: c.table)
    [_, create_index] = Store.Postgres.migration_sql(:up, version: 4, table: c.table)

    assert {:ok, %{record: original}} =
             Store.transition(store, kind, id, :absent, Fixture.create())

    sql(drop_index)

    assert {:error, {:store_migration_required, 4}} =
             Store.transition(store, kind, id, 1, Fixture.command("cancel"))

    assert {:error, {:store_migration_required, 4}} = Continuation.list_runs(store)
    assert {:error, {:store_migration_required, 4}} = Store.Postgres.verify_run_headers(config)
    assert {:error, {:store_migration_required, 4}} = Store.Postgres.rebuild_run_headers(config)
    assert {:ok, %{record: ^original}} = Continuation.get(store, id, diagnostics: true)

    sql(create_index)
    assert :ok = Store.Postgres.verify_run_headers(config)
    assert {:ok, %{items: [%{id: ^id, revision: 1}]}} = Continuation.list_runs(store)

    assert {:ok, %{record: %{"revision" => 2}}} =
             Store.transition(store, kind, id, 1, Fixture.command("cancel"))
  end

  test "snapshot successors reuse image fragments and prune only their own scope", c do
    migrate(c, :up)
    image = :crypto.strong_rand_bytes(25_000) |> Base.encode64()
    image_part = %{"type" => "image", "media_type" => "image/png", "data" => image}
    prompt = Message.new_request([%Part.User{content: [image_part]}])
    follow_up = Message.new_request([%Part.User{content: String.duplicate("ñ😀", 1500)}])
    first = Snapshot.new(agent_id: "chat", history: [prompt], metadata: %{"null" => <<0>>})
    successor = Snapshot.new(agent_id: "chat", history: [prompt, follow_up], revision: 1)
    a = Store.scoped(c.segmented, "a")
    b = Store.scoped(c.segmented, "b")
    a_key = key("a", :agent, "chat")
    b_key = key("b", :agent, "chat")

    assert :ok = Store.save_agent_snapshot(a, first)
    assert :ok = Store.save_agent_snapshot(b, first)
    prefix = binary_part(image, 0, 8192)

    assert [image_fragment] =
             Enum.filter(fragments(c, a_key), fn [_, _, bytes] -> bytes == prefix end)

    other_fragments = fragments(c, b_key)
    refute image_fragment in other_fragments

    assert :ok = Store.save_agent_snapshot(a, successor)
    assert :ok = Store.save_agent_snapshot(a, successor)
    assert image_fragment in fragments(c, a_key)
    assert {:error, :superseded} = Store.save_agent_snapshot(a, first)
    assert {:ok, ^successor} = Store.load_agent_snapshot(a, "chat")
    assert {:ok, [^successor]} = Store.list_agent_snapshots(a)
    assert {:ok, %{items: [%{agent_id: "chat", revision: 1}]}} = Store.list_agent_headers(a)

    inline = Store.scoped(c.inline, "a")
    wrong_layout = {:error, {:store_option_required, :segments, true}}
    assert {:ok, %{items: [%{agent_id: "chat", revision: 1}]}} = Store.list_agent_headers(inline)
    assert ^wrong_layout = Store.load_agent_snapshot(inline, "chat")
    assert ^wrong_layout = Store.list_agent_snapshots(inline)
    assert ^wrong_layout = Store.save_agent_snapshot(inline, successor)
    assert ^wrong_layout = Store.delete_agent_snapshot(inline, "chat")

    for stmt <- Store.Postgres.migration_sql(:down, version: 3, table: c.table) do
      assert {:error, %Postgrex.Error{}} = TestRepo.query(stmt, [], log: false)
    end

    cleared = Snapshot.new(agent_id: "chat", history: [], revision: 2)
    assert :ok = Store.save_agent_snapshot(a, cleared)
    assert [] = fragments(c, a_key)
    assert {:ok, ^first} = Store.load_agent_snapshot(b, "chat")
    assert fragments(c, b_key) === other_fragments

    assert :ok = Store.delete_agent_snapshot(b, "chat")
    assert [] = fragments(c, b_key)
    migrate(c, :down)
    assert {:ok, ^cleared} = Store.load_agent_snapshot(Store.scoped(c.inline, "a"), "chat")
  end

  test "snapshot CAS accepts escaped NUL data in inline and fragmented snapshots", c do
    migrate(c, :up)

    first =
      Snapshot.new(
        agent_id: "chat",
        metadata: %{"escaped" => <<0>>, "body" => String.duplicate("ñ", 2_000)}
      )

    successor = Snapshot.new(agent_id: "chat", revision: 1, metadata: %{"escaped" => <<0>>})

    for {layout, namespace} <- [{c.segmented, "segmented"}, {c.inline, "inline"}] do
      store = Store.scoped(layout, namespace)
      assert :ok = Store.save_agent_snapshot(store, first)
      assert {:ok, ^first} = Store.load_agent_snapshot(store, "chat")

      parts = fragments(c, key(namespace, :agent, "chat"))
      assert parts != [] == (layout == c.segmented)

      assert :ok = Store.save_agent_snapshot(store, successor)
      assert :ok = Store.save_agent_snapshot(store, successor)
      assert {:error, :superseded} = Store.save_agent_snapshot(store, first)
      assert {:ok, ^successor} = Store.load_agent_snapshot(store, "chat")
    end
  end

  test "segmented snapshots and C7 restore accepted rows with their conversation revision", c do
    migrate(c, :up)
    accepted = String.duplicate("published only ñ ", 240)
    owner = self()
    ref = %{"id" => "segmented-chat", "version" => "1"}

    agent =
      ExAgent.new(
        model: %TestModel{label: "private candidate"},
        output_validators: [
          fn _, _ ->
            send(owner, :validated)
            {:ok, accepted}
          end
        ]
      )

    continuation = %{
      durability: :durable,
      lease_ms: 60_000,
      expires_at: nil,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }

    for {namespace, config} <- [{"snapshot", nil}, {"continuation", continuation}] do
      key = key(namespace, :agent, "chat")

      opts = [
        agent: agent,
        agent_id: "chat",
        store: c.segmented,
        namespace: namespace,
        continuation: config,
        pubsub: :none
      ]

      {:ok, server} = Server.start_link(opts)
      assert {:ok, %{output: ^accepted}} = Server.chat(server, "question")
      assert_received :validated
      assert Enum.any?(fragments(c, key), fn [_, _, data] -> data =~ "published only" end)
      assert :ok = GenServer.stop(server)

      {:ok, reopened} = Server.start_link(opts)

      assert {:ok, %{items: ["question", ^accepted], output_guarded?: true}} =
               Server.history_page(reopened, projection: :chat)

      assert {:ok, [_, %Message.Response{parts: [%Part.Text{content: "private candidate"}]}]} =
               Server.history(reopened)

      refute_received :validated

      assert :ok = Server.reset(reopened)
      refute Enum.any?(fragments(c, key), fn [_, _, data] -> data =~ "published only" end)
      assert :ok = GenServer.stop(reopened)
    end
  end

  test "a guarded finish keeps the first fragment of the unchanged snapshot history", c do
    migrate(c, :up)
    store = Store.scoped(c.segmented, "load18-c7")
    id = "load-c7-1"
    physical = key(store.namespace, :agent, id)
    {Store.Postgres, descriptor} = c.segmented
    owner = self()
    reference = %{"id" => "load18", "version" => "1"}

    history =
      for i <- 1..16 do
        text = String.duplicate("history-#{i}-ñ", 400)

        if rem(i, 2) == 1,
          do: Message.new_request([%Part.User{content: text}]),
          else: Message.new_response([%Part.Text{content: text}], finish_reason: :stop)
      end

    tool = Tool.new(name: "local", takes_ctx: false, call: fn _ -> "ok" end)
    call = %Part.ToolCall{tool_name: "local", tool_call_id: "effect", args: %{}}

    output_guard =
      Guardrail.output("allow-output", fn _ ->
        send(owner, {:guarded_finish, self()})

        receive do
          :finish -> :ok
        after
          5_000 -> raise "guarded finish was not released"
        end
      end)

    agent =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call]}, "confirmed"]},
        tools: [tool],
        capabilities: [
          Guardrail.tool_input("allow-arguments", fn _ -> :ok end),
          Guardrail.tool_output("allow-return", fn _ -> :ok end),
          output_guard
        ]
      )

    continuation = %{
      store: store,
      id: id,
      durability: :durable,
      lease_ms: 60_000,
      expires_at: nil,
      definition: reference,
      policy: reference,
      model_ref: reference,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }

    run =
      Task.async(fn ->
        ExAgent.run(agent, "load", message_history: history, continuation: continuation)
      end)

    assert_receive {:guarded_finish, worker}, 5_000
    fragment = snapshot_history_fragment(c, physical, "history-1-ñ")
    assert [[_key, _ctid]] = fragment
    send(worker, :finish)
    assert {:ok, %{status: :succeeded, output: "confirmed"}} = Task.await(run)

    assert snapshot_history_fragment(c, physical, "history-1-ñ") == fragment
    assert {:ok, record} = Store.load_record(store, :agent, id)
    assert [[_, "confirmed"]] = record["snapshot"]["accepted_rows"]
    assert record["execution"]["progress"]["guardrail_terminal"]["output"]["decision"] == "allow"
    assert :ok = Store.Postgres.verify_run_headers(descriptor)
  end

  test "an inline snapshot CAS sees the winner after waiting for the row lock", c do
    old = Snapshot.new(agent_id: "chat", metadata: %{"escaped" => <<0>>})
    newest = %{old | revision: 1, metadata: %{"value" => "winner"}}
    stale = %{newest | metadata: %{"value" => "loser"}}
    caller = self()

    assert :ok = Store.save_agent_snapshot(c.inline, old)

    winner =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          assert :ok = Store.save_agent_snapshot(c.inline, newest)
          send(caller, :snapshot_written)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :snapshot_written, 2_000

    loser =
      Task.async(fn ->
        TestRepo.checkout(fn ->
          [[backend]] = sql("SELECT pg_backend_pid()").rows
          send(caller, {:backend, backend})
          Store.save_agent_snapshot(c.inline, stale)
        end)
      end)

    assert_receive {:backend, backend}
    await_lock(backend, System.monotonic_time(:millisecond) + 2_000)
    assert {:ok, ^old} = Store.load_agent_snapshot(c.inline, "chat")
    send(winner.pid, :commit)
    assert {:ok, :ok} = Task.await(winner)
    assert {:error, :superseded} = Task.await(loser)
    assert {:ok, ^newest} = Store.load_agent_snapshot(c.inline, "chat")
  end

  test "a session snapshot uses the same CAS and rejects a missing fragment", c do
    migrate(c, :up)

    session =
      start_supervised!(
        {Session,
         session_id: "table",
         policy: :round_robin,
         participants: [Session.Participant.new(id: "player")],
         shared_state: %{"scene" => String.duplicate("é", 9_000)}}
      )

    {:ok, snapshot} =
      session
      |> :sys.get_state()
      |> Session.Snapshot.new()
      |> Session.Snapshot.serialize()
      |> Session.Snapshot.deserialize()

    assert :ok = Store.save_session_snapshot(c.segmented, snapshot)
    assert {:ok, ^snapshot} = Store.load_session_snapshot(c.segmented, "table")

    assert {:error, {:store_option_required, :segments, true}} =
             Store.load_session_snapshot(c.inline, "table")

    assert :ok =
             Store.save_session_snapshot(c.segmented, %{
               snapshot
               | revision: snapshot.revision + 1
             })

    assert {:error, :superseded} = Store.save_session_snapshot(c.segmented, snapshot)

    [[missing, _, data] | _] = fragments(c, "session:table")
    sql("DELETE FROM #{c.table} WHERE key = $1", [missing])
    assert {:error, :invalid_record} = Store.load_session_snapshot(c.segmented, "table")
    assert {:error, :invalid_record} = Store.delete_session_snapshot(c.segmented, "table")

    sql("INSERT INTO #{c.table} (key, data, segment_parent) VALUES ($1, $2, $3)", [
      missing,
      data,
      "session:table"
    ])

    assert :ok = Store.delete_session_snapshot(c.segmented, "table")
    assert [] = fragments(c, "session:table")
  end

  test "a blocked CAS reads the winning fragments, replays its receipt and prunes by revision",
       c do
    migrate(c, :up)
    {namespace, kind, id} = Fixture.key()
    store = Store.scoped(c.segmented, namespace)
    physical = key(namespace, kind, id)

    create =
      put_in(Fixture.create(), ["payload", "snapshot", "metadata"], %{
        "body" => String.duplicate("α", 20_000)
      })

    assert {:ok, %{record: initial}} = Store.transition(store, kind, id, :absent, create)
    previous = fragments(c, physical)
    command = Fixture.claim(System.system_time(:millisecond) + 60_000)
    caller = self()

    winner =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          reply = Store.transition(store, kind, id, 1, command)
          send(caller, {self(), reply})
          receive do: (:commit -> reply)
        end)
      end)

    winner_pid = winner.pid

    assert_receive {^winner_pid, {:ok, %{record: claimed, receipt: receipt, replayed: false}}},
                   2000

    assert {:ok, ^initial} = Store.load_record(store, kind, id)
    assert fragments(c, physical) === previous

    retry =
      Task.async(fn ->
        TestRepo.transaction(fn ->
          [[backend]] = sql("SELECT pg_backend_pid()").rows
          send(caller, {self(), backend})
          Store.transition(store, kind, id, 1, command)
        end)
      end)

    retry_pid = retry.pid
    assert_receive {^retry_pid, backend}
    await_lock(backend, System.monotonic_time(:millisecond) + 2_000)
    send(winner_pid, :commit)
    assert {:ok, {:ok, _}} = Task.await(winner)

    assert {:ok, {:ok, %{record: ^claimed, receipt: ^receipt, replayed: true}}} =
             Task.await(retry)

    cancel = Fixture.command("cancel")
    before = fragments(c, physical)

    assert {:error, :forced_rollback} =
             TestRepo.transaction(fn ->
               assert {:ok, _} = Store.transition(store, kind, id, 2, cancel)
               TestRepo.rollback(:forced_rollback)
             end)

    assert {:ok, ^claimed} = Store.load_record(store, kind, id)
    assert fragments(c, physical) === before

    assert {:ok, %{items: [%{id: ^id, status: :claimed, revision: 2}]}} =
             Continuation.list_runs(store)

    assert {:ok, %{items: [%{id: ^id, outcome: {:error, :active_or_retained}}]}} =
             Continuation.prune_page(store, claimed["updated_at"] + 1, "host")

    assert {:ok, %{record: cancelled}} = Store.transition(store, kind, id, 2, cancel)

    assert {:ok, %{items: [%{id: ^id, status: :cancelled}], cursor: nil}} =
             Continuation.list_runs(store, limit: 1)

    assert {:ok, %{items: [%{id: ^id, outcome: :deleted}]}} =
             Continuation.prune_page(store, cancelled["updated_at"] + 1, "host")

    assert [] = fragments(c, physical)
    assert {:error, :not_found} = Store.load_record(store, kind, id)
    assert {:ok, %{items: [], cursor: nil}} = Continuation.list_runs(store)
  end

  test "a job whose final CAS committed before losing the acknowledgment runs its tool once", c do
    {jobs, oban} = segmented_jobs(c)
    id = Durable.new_id()
    definition = %{"id" => "tool", "version" => "1"}
    prompt = Jason.encode!(%{"payload" => String.duplicate("receipt 😃", 800)})
    assert {:ok, ^id} = Durable.start(jobs, id, definition, prompt)

    delivery = %Oban.Job{
      conf: Oban.config(oban),
      args: %{"namespace" => "tenant", "job_id" => id}
    }

    assert :ok = Worker.perform(delivery)
    assert_received :job_effect_ran
    assert_received {:lost_finish_ack, revision}
    store = Durable.store(jobs)

    assert {:ok, %{"revision" => ^revision, "execution" => %{"state" => "completed"}} = record} =
             Store.load_record(store, :agent, id)

    assert Enum.any?(record["receipts"], fn {_, item} ->
             item["operation"] == "finish" and item["revision"] == revision
           end)

    assert [[refs]] =
             LostFinishRepo.query!("SELECT segment_refs FROM exagent_snapshots WHERE key = $1", [
               key(store.namespace, :agent, id)
             ]).rows

    assert is_list(refs) and length(refs) > 1

    inline = %{jobs | segments: false}
    wrong_layout = {:error, {:store_option_required, :segments, true}}
    assert ^wrong_layout = Durable.status(inline, id)
    assert ^wrong_layout = Durable.wait(inline, id, 5_000)
    assert ^wrong_layout = Durable.retire_start(inline, id)
    assert ^wrong_layout = Durable.prune(inline, id)

    [status, wait] = Durable.tools(inline)

    assert %{
             "job_id" => ^id,
             "status" => "unknown",
             "code" => "store_option_required",
             "option" => "segments",
             "required" => true
           } = diagnostic = status.call.(%{"job_id" => id})

    assert ^diagnostic = wait.call.(%{"job_id" => id, "seconds" => 2})

    assert :ok = Worker.perform(delivery)
    assert {:ok, %{status: :succeeded}} = Durable.status(jobs, id)
    refute_received :job_effect_ran
    refute_received {:lost_finish_ack, _}

    # Losing an intent ACK is a separate boundary. Even though the intent
    # exists in PostgreSQL, the job must not use it as a permit.
    unconfirmed = Durable.new_id()

    assert {:ok, ^unconfirmed} =
             Durable.start(jobs, unconfirmed, %{definition | "id" => "unconfirmed"}, prompt)

    delivery = %{delivery | args: Map.put(delivery.args, "job_id", unconfirmed)}
    _ = Worker.perform(delivery)
    assert_received {:lost_intent_ack, intent_revision}

    assert {:ok, %{"execution" => execution, "revision" => current_revision}} =
             Store.load_record(store, :agent, unconfirmed)

    assert current_revision >= intent_revision

    assert Enum.any?(execution["effects"], fn {_, effect} ->
             effect["state"] in ["running", "uncertain"]
           end)

    _ = Worker.perform(delivery)
    refute_received :job_effect_ran
  end

  test "a segmented Job resumes the specialist approval with the same handoff and result", c do
    {jobs, oban} = segmented_jobs(c)
    store = Durable.store(jobs)
    id = Durable.new_id()
    definition = %{"id" => "handoff", "version" => "1"}

    assert {:ok, ^id} =
             Durable.start(jobs, id, definition, String.duplicate("route the job ", 400))

    delivery = %Oban.Job{
      conf: Oban.config(oban),
      args: %{"namespace" => "tenant", "job_id" => id}
    }

    assert {:snooze, _} = Worker.perform(delivery)
    assert_received :job_source_request
    assert_received :job_target_request
    refute_received :approved_job_effect
    assert {:ok, %{status: :pending}} = Durable.status(jobs, id)
    assert {:ok, record} = Store.load_record(store, :agent, id)

    assert %{"transfers" => [%{"to" => "job_target", "args" => %{"note" => "carry this"}}]} =
             journal =
             get_in(record, ~w(execution progress runtime handoff))

    assert [[[_ | _]]] =
             LostFinishRepo.query!(
               "SELECT segment_refs FROM exagent_snapshots WHERE key = $1",
               [key(store.namespace, :agent, id)]
             ).rows

    assert {:ok, [%{tool_name: "approved"} = approval]} = Continuation.pending(store, id)

    assert {:ok, _} =
             Continuation.decide(store, approval, :approve,
               actor: "reviewer",
               authorize: fn actor, :approve, _ -> {:ok, actor} end
             )

    assert :ok = Worker.perform(delivery)
    assert :ok = Worker.perform(delivery)
    assert_received :approved_job_effect
    assert_received {:lost_finish_ack, _}
    refute_received :approved_job_effect
    refute_received :job_source_request
    refute_received :job_target_request

    assert {:ok, %{status: :succeeded, result: "specialist completed the job"}} =
             Durable.status(jobs, id)

    assert {:ok, completed} = Store.load_record(store, :agent, id)
    assert completed["execution"]["run_id"] === record["execution"]["run_id"]
    assert get_in(completed, ~w(execution progress runtime handoff)) === journal
    assert 1 == Enum.count(completed["receipts"], fn {_, r} -> r["operation"] == "handoff" end)
  end

  defp segmented_jobs(c) do
    Process.register(self(), @observer)
    schema = "exagent_" <> c.table <> "_jobs"
    sql("CREATE SCHEMA #{schema}")
    on_exit(fn -> sql("DROP SCHEMA #{schema} CASCADE") end)

    opts = Keyword.take(TestRepo.config(), [:hostname, :port, :database, :username, :password])
    start_supervised!({LostFinishRepo, opts ++ [log: false, parameters: [search_path: schema]]})

    assert :ok = Store.Postgres.migrate(LostFinishRepo)
    for stmt <- Store.Postgres.migration_sql(:up, version: 3), do: LostFinishRepo.query!(stmt)
    LostFinishRepo.query!(Durable.migration_sql())
    assert :ok = Ecto.Migrator.up(LostFinishRepo, 1, Migration, prefix: schema, log: false)
    oban = __MODULE__.Oban
    start_supervised!({Oban, name: oban, repo: LostFinishRepo, prefix: schema, testing: :manual})
    {Durable.new(Worker, "tenant", oban: oban), oban}
  end

  defp await_lock(pid, deadline) do
    if sql("SELECT cardinality(pg_blocking_pids($1)) > 0", [pid]).rows != [[true]] do
      assert System.monotonic_time(:millisecond) < deadline
      Process.sleep(5)
      await_lock(pid, deadline)
    end
  end

  defp migrate(c, direction) do
    for stmt <- Store.Postgres.migration_sql(direction, version: 3, table: c.table), do: sql(stmt)
  end

  defp fragments(c, physical),
    do:
      sql("SELECT key, ctid::text, data FROM #{c.table} WHERE segment_parent = $1 ORDER BY key", [
        physical
      ]).rows

  defp snapshot_history_fragment(c, physical, text) do
    # The final copy of the first historical message belongs to the snapshot
    # after the execution frame. Its ctid also detects a delete and reinsertion.
    query = """
    SELECT part.key, part.ctid::text
    FROM #{c.table} AS root
    CROSS JOIN LATERAL unnest(root.segment_refs) WITH ORDINALITY AS ref(id, position)
    JOIN #{c.table} AS part ON part.key = 'segment:' || root.key || ':' || ref.id::text
                           AND part.segment_parent = root.key
    WHERE root.key = $1 AND strpos(part.data, $2) > 0
    ORDER BY ref.position DESC LIMIT 1
    """

    sql(query, [physical, text]).rows
  end

  defp key(namespace, kind, id) do
    {:ok, encoded} = RuntimeIdentity.key(namespace, kind, id)
    Storage.physical({kind, encoded})
  end

  defp sql(query, params \\ []), do: TestRepo.query!(query, params, log: false)
end
