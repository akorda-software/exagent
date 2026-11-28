defmodule ExAgent.ConversationForkTest do
  use ExUnit.Case, async: false

  alias ExAgent.{
    Continuation,
    Conversations,
    Message,
    Retention,
    RuntimeIdentity,
    Server,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Chat.AISDK
  alias ExAgent.Message.{Part, Request, Response, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Retention.Subject
  alias ExAgent.Server.Snapshot

  @namespace "fork-tenant"
  @manager __MODULE__.Conversations
  @table __MODULE__.Store

  setup context do
    adapter =
      case context[:backend] do
        backend when backend in [:inline, :segmented] ->
          table = "fork_#{System.unique_integer([:positive])}"
          assert :ok = Store.Postgres.migrate(TestRepo, table)

          if backend == :segmented do
            for sql <- Store.Postgres.migration_sql(:up, version: 3, table: table),
                do: TestRepo.query!(sql)
          end

          on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)
          {Store.Postgres, {TestRepo, table: table, segments: backend == :segmented}}

        _ ->
          start_supervised!({Store.ETS, name: @table})
          {Store.ETS, @table}
      end

    %{
      store: Store.scoped(adapter, @namespace),
      durability: Store.capabilities(adapter).durability
    }
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} forks a closed C7 turn, creates a fresh journal, and erases the family", c do
      test = self()

      tool =
        tool(fn ->
          send(test, :tool_ran)
          {:ok, "kept result"}
        end)

      script = [call(), signed_response(), "Original later answer"]
      source = owner(c, "source", ExAgent.new(model: %Test{script: script}, tools: [tool]))

      # Above the SQL segment threshold while remaining valid inline.
      assert {:ok, first} = Server.chat(source, String.duplicate("Earlier. ", 280))
      assert_receive :tool_ran
      assert first.usage.input_tokens > 0
      assert {:ok, second} = Server.chat(source, "Later question")

      assert {:ok, %{turn_ref: ref, prompt: "Later question"}} =
               Server.regeneration_target(source)

      assert ref == second.run_id
      assert {:ok, record} = Store.load_record(c.store, :agent, "source")

      assert {:ok, %{id: "fork", namespace: @namespace, forked_from: lineage}} =
               Conversations.fork(source, "fork", at: first.run_id)

      assert lineage == %{"id" => "source", "turn_ref" => first.run_id}
      assert {:ok, seed} = Store.load_agent_snapshot(c.store, "fork")
      assert seed.metadata == %{"forked_from" => lineage}
      assert Snapshot.usage_struct(seed) == Usage.sum([])
      assert {:ok, history} = Snapshot.messages(seed)
      assert Enum.any?(history, &match?(%Request{parts: [%Part.ToolReturn{}]}, &1))
      assert %{continuation: %{"reasoning" => [], "message_metadata" => %{}}} = List.last(history)
      encoded = Message.to_json(history)
      refute encoded =~ "synthetic-signature"
      refute encoded =~ "synthetic-thought"
      refute encoded =~ "Later question"
      assert {:error, :destination_exists} = Conversations.fork(source, "fork", at: first.run_id)

      continue = fn messages, _ ->
        send(test, {:branch_history, messages})
        "Branch answer"
      end

      branch = owner(c, "fork", ExAgent.new(model: %Test{script: [continue]}, tools: [tool]))
      assert {:ok, ^history} = Server.history(branch)
      assert {:ok, usage} = Server.usage(branch)
      assert usage == Usage.sum([])
      assert {:ok, reply} = Server.chat(branch, "Branch question")
      assert reply.output == "Branch answer"
      assert_receive {:branch_history, wire_history}
      assert List.starts_with?(wire_history, history)
      refute_received :tool_ran

      assert {:ok, branch_record} = Store.load_record(c.store, :agent, "fork")
      assert branch_record["record_id"] != record["record_id"]
      assert branch_record["snapshot"]["metadata"]["forked_from"] == lineage
      assert branch_record["execution"]["run_id"] == reply.run_id

      assert Enum.all?(branch_record["receipts"], fn {_, receipt} ->
               receipt["run_id"] == reply.run_id
             end)

      assert {:ok, ^record} = Store.load_record(c.store, :agent, "source")
      assert record["execution"]["run_id"] == second.run_id
      assert {:ok, _} = Conversations.fork({c.store, "fork"}, "nested", at: reply.run_id)

      assert {:ok, %{items: source_inventory}} = Retention.inventory(c.store, id: "source")
      assert {:ok, %{items: ^source_inventory}} = Retention.inventory(c.store, id: "nested")
      for id <- ["source", "fork", "nested"], do: assert({:conversation, id} in source_inventory)
      assert {:run, reply.run_id} in source_inventory

      assert {:ok, erased} = Retention.erase(c.store, "fork", [])
      assert erased[:snapshot] == :deleted
      assert erased[:tombstone] == :sealed
      refute Process.alive?(source)
      refute Process.alive?(branch)

      for id <- ["source", "fork", "nested"] do
        assert {:ok, %{phase: :sealed}} = Subject.access(c.store, id, :status)
        assert {:ok, %{items: []}} = Retention.inventory(c.store, id: id)
        assert {:error, :not_found} = Store.load_agent_snapshot(c.store, id)
        assert {:error, :not_found} = Store.load_record(c.store, :agent, id)
      end
    end

    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} serializes destination creation and erasure, with independent reuse after TTL",
         c do
      source = save_turn(c.store, "source")

      attempts =
        for _ <- 1..2 do
          Task.async(fn -> Conversations.fork({c.store, source}, "same", at: "run") end)
        end

      assert [{:error, :destination_exists}, {:ok, _}] = Enum.sort(Task.await_many(attempts))
      assert {:ok, %{items: items}} = Retention.inventory(c.store, id: source)
      assert {:conversation, "same"} in items

      race = Task.async(fn -> Conversations.fork({c.store, source}, "race", at: "run") end)
      assert {:ok, receipt} = Retention.erase(c.store, source, tombstone_ttl: 200)
      assert receipt[:snapshot] == :deleted
      assert elem(Task.await(race), 0) in [:ok, :error]
      assert {:error, :not_found} = Store.load_agent_snapshot(c.store, "race")
      assert {:ok, %{phase: :sealed}} = Subject.access(c.store, "same", :status)

      Process.sleep(250)
      assert "same" == save_turn(c.store, "same")
      assert source == save_turn(c.store, source)
      assert {:ok, receipt} = Retention.erase(c.store, source, [])
      assert receipt[:snapshot] == :deleted
      assert {:ok, _} = Store.load_agent_snapshot(c.store, "same")
    end
  end

  @tag :postgres
  @tag backend: :inline
  test "PostgreSQL reclaims only expired finite fences and detached links", c do
    {Store.Postgres, {TestRepo, opts} = config} = c.store.store
    table = Keyword.fetch!(opts, :table)

    for sql <- Store.Postgres.Retention.migration_sql(:up, ~s("#{table}")),
        do: TestRepo.query!(sql)

    for id <- ~w(expired protected permanent pending closing active-family expired-family) do
      assert ^id = save_turn(c.store, id)
    end

    for {root, fork} <- [{"active-family", "active-fork"}, {"expired-family", "erased-fork"}] do
      assert {:ok, _} = Conversations.fork({c.store, root}, fork, at: "run")
    end

    for id <- ~w(expired protected expired-family) do
      assert {:ok, receipt} = Retention.erase(c.store, id, tombstone_ttl: 60_000)
      assert receipt[:tombstone] == :sealed
    end

    assert {:ok, _} = Retention.erase(c.store, "permanent", [])
    unavailable = [{{String, nil}, "unsupported"}]
    assert {:ok, _} = Retention.erase(c.store, "pending", tombstone_ttl: 1, memory: unavailable)
    assert {:ok, %{phase: :closing}} = Subject.access(c.store, "closing", :fence)
    assert {:ok, {0, ""}} = Store.Postgres.purge_expired_retention(config, 100, "")

    for id <- ~w(expired expired-family) do
      key = retention_key(id)
      assert [[marker]] = TestRepo.query!("SELECT data FROM #{table} WHERE key = $1", [key]).rows

      aged =
        Regex.replace(~r/sealed_until:([A-Za-z0-9_-]{22}):[0-9]+/, marker, "sealed_until:\\1:1")

      TestRepo.query!("UPDATE #{table} SET data = $2 WHERE key = $1", [key, aged])
    end

    # A shared writer lock on an expired fence must not stall the sweep.
    locked = retention_key("expired")

    assert {:ok, :checked} =
             TestRepo.transact(fn ->
               TestRepo.query!("SELECT 1 FROM #{table} WHERE key = $1 FOR SHARE", [locked])

               assert {:ok, {2, _cursor}} =
                        Task.async(fn ->
                          Store.Postgres.purge_expired_retention(config, 2, "")
                        end)
                        |> Task.await()

               {:ok, :checked}
             end)

    assert {:ok, {1, _cursor}} = Store.Postgres.purge_expired_retention(config, 1, "")
    assert {:ok, {0, ""}} = Store.Postgres.purge_expired_retention(config, 100, "")

    keys = Enum.map(~w(expired expired-family erased-fork), &retention_key/1)
    assert %{rows: []} = TestRepo.query!("SELECT key FROM #{table} WHERE key = ANY($1)", [keys])

    for id <- ~w(protected permanent pending) do
      assert {:ok, %{phase: :sealed}} = Subject.access(c.store, id, :status)

      assert {:error, :subject_erased} =
               Store.save_agent_snapshot(c.store, Snapshot.new(agent_id: id, history: []))
    end

    assert {:ok, %{phase: :closing}} = Subject.access(c.store, "closing", :status)
    assert {:ok, %{fork?: true, phase: :open}} = Subject.access(c.store, "active-fork", :status)
    assert "erased-fork" == save_turn(c.store, "erased-fork")
    assert "expired" == save_turn(c.store, "expired")
  end

  defp retention_key(id) do
    {:ok, physical} = RuntimeIdentity.key(@namespace, :agent, id)
    "retention_subject:" <> Subject.key(physical)
  end

  test "forking an earlier turn can leave a later open tool batch with its owner", c do
    pending_tool =
      Tool.new(name: "memo", requires_approval: true, call: fn _, _ -> flunk("executed") end)

    agent = ExAgent.new(model: %Test{script: ["Settled", call()]}, tools: [pending_tool])
    source = owner(c, "source", agent)
    assert {:ok, first} = Server.chat(source, "Closed question")
    assert {:ok, %{status: :paused} = pending} = Server.chat(source, "Open question")

    start_manager(c)
    assert_regeneration_error(c, source, :open_effects)

    assert {:ok, %{branch: %{forked_from: %{"turn_ref" => turn_ref}}}} =
             Server.regenerate(source, destination: {@manager, "earlier"}, at: first.run_id)

    assert turn_ref == first.run_id
    assert {:error, :open_effects} = Conversations.fork(source, "blocked", at: pending.run_id)
    assert {:error, :not_found} = Store.load_agent_snapshot(c.store, "blocked")
    assert {:ok, _} = Conversations.fork(source, "closed", at: first.run_id)
    assert {:ok, [approval]} = Server.pending(source)
    assert approval.run_id == pending.run_id
  end

  for backend <- [:ets, :inline, :segmented] do
    @tag backend: backend
    if backend != :ets, do: @tag(:postgres)

    test "#{backend} discards an unused branch slot and keeps the rest of the family", c do
      source = save_turn(c.store, "source")
      assert {:ok, _} = Conversations.fork({c.store, source}, "unused", at: "run")

      for number <- 2..64 do
        assert {:ok, _} = Conversations.fork({c.store, "unused"}, "fork-#{number}", at: "run")
      end

      assert {:error, :fork_limit} = Conversations.fork({c.store, source}, "next", at: "run")
      assert :ok = Conversations.discard_fork(c.store, "unused")
      assert {:error, :not_found} = Store.load_agent_snapshot(c.store, "unused")

      assert {:error, :subject_erased} =
               Conversations.fork({c.store, source}, "unused", at: "run")

      assert {:ok, _} = Conversations.fork({c.store, "fork-64"}, "next", at: "run")

      assert {:ok, %{items: items}} = Retention.inventory(c.store, id: "next", limit: 100)
      refute {:conversation, "unused"} in items
      assert {:conversation, source} in items
      assert {:conversation, "next"} in items
    end
  end

  test "an unavailable manager leaves no regeneration branch", c do
    source = owner(c, "source", ExAgent.new(model: %Test{script: ["Old answer"]}))
    assert {:ok, _} = Server.chat(source, "Question")

    assert {:error, :unavailable} =
             Server.regenerate(source, destination: {__MODULE__.Absent, "missing"})

    assert {:error, :not_found} = Store.load_agent_snapshot(c.store, "missing")
  end

  test "an unavailable source returns the same error for both regeneration calls", c do
    source = owner(c, "source", ExAgent.new(model: %Test{}))
    start_manager(c)
    stop_supervised!({Server, "source"})

    assert_regeneration_error(c, source, :unavailable)
  end

  test "regeneration reports a missing user turn", c do
    source = owner(c, "source", ExAgent.new(model: %Test{script: ["Answer"]}))
    start_manager(c)
    assert_regeneration_error(c, source, :turn_not_found)

    assert {:ok, %{run_id: id}} = Server.chat(source, "Stored question")
    assert {:ok, %{turn_ref: ^id}} = Server.regeneration_target(source)

    assert {:error, :turn_not_found} =
             Server.regenerate(source, destination: {@manager, "branch"}, at: "missing-run")
  end

  test "regeneration requires a scoped Store that supports branches", c do
    start_manager(c)

    unsupervised = :ets.new(:unsupervised_store, [:ordered_set, :public])

    for store <- [nil, {Store.ETS, unsupervised}] do
      source =
        start_supervised!(
          {Server,
           agent: ExAgent.new(model: %Test{script: ["Answer"]}),
           namespace: @namespace,
           store: store}
        )

      assert {:ok, _} = Server.chat(source, "Question")
      assert_regeneration_error(c, source, :unsupported_store_capability)
    end
  end

  test "regeneration reports a stored turn with no terminal response as unclosed", c do
    history = [%Request{run_id: "incomplete", parts: [%Part.User{content: "Question"}]}]

    assert :ok =
             Store.save_agent_snapshot(
               c.store,
               Snapshot.new(agent_id: "source", history: history)
             )

    source =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: %Test{}),
         agent_id: "source",
         namespace: @namespace,
         store: c.store}
      )

    start_manager(c)
    assert_regeneration_error(c, source, :turn_not_closed)
  end

  test "regeneration reports a running turn as busy", c do
    test = self()

    wait = fn _, _ ->
      send(test, {:model_running, self()})

      receive do
        :finish -> "Answer"
      end
    end

    source = owner(c, "source", ExAgent.new(model: %Test{script: [wait]}))
    start_manager(c)
    assert {:ok, %{run_id: id}} = Server.send_message(source, "New question")
    assert_receive {:model_running, worker}, 1_000

    assert_regeneration_error(c, source, :busy)

    assert {:error, :busy} =
             Server.regenerate(source, destination: {@manager, "explicit"}, at: id)

    send(worker, :finish)
  end

  test "regeneration reports an unconfirmed checkpoint before looking for a turn", c do
    source = owner(c, "source", ExAgent.new(model: %Test{}))
    start_manager(c)

    for field <- [:checkpoint_error, :continuation_checkpoint] do
      # Inject each pending marker at the owner boundary without a timing race.
      :sys.replace_state(source, &Map.put(&1, field, :unconfirmed))

      try do
        assert_regeneration_error(c, source, :checkpoint_pending)
      after
        :sys.replace_state(source, &Map.put(&1, field, nil))
      end
    end
  end

  test "discard protects live or used branches and the family's only inventory references", c do
    source = save_turn(c.store, "source")
    assert {:ok, _} = Conversations.fork({c.store, source}, "used", at: "run")
    branch = owner(c, "used", ExAgent.new(model: %Test{script: ["New answer"]}))
    assert {:error, :fork_in_use} = Conversations.discard_fork(c.store, "used")
    assert {:ok, %{output: "New answer"}} = Server.chat(branch, "New question")
    stop_supervised!({Server, "used"})
    assert {:error, :fork_in_use} = Conversations.discard_fork(c.store, "used")

    source = save_turn(c.store, "another")
    assert {:ok, _} = Conversations.fork({c.store, source}, "sole-copy", at: "run")
    assert :ok = Store.save_agent_snapshot(c.store, Snapshot.new(agent_id: source, revision: 1))
    assert {:error, :fork_retained_references} = Conversations.discard_fork(c.store, "sole-copy")
    assert {:ok, %Snapshot{}} = Store.load_agent_snapshot(c.store, "sole-copy")
  end

  test "rejected regenerations leave no branches and consume no slots", c do
    source = owner(c, "source", ExAgent.new(model: %Test{script: ["Old answer"]}))
    assert {:ok, %{run_id: id}} = Server.chat(source, "Question")
    start_manager(c)

    for number <- 1..65 do
      id = "refused-#{number}"

      assert {:error, :policy} =
               Server.regenerate(source,
                 destination: {@manager, id},
                 admit: fn _, _ -> {:error, :policy} end
               )

      assert {:error, :not_found} = Store.load_agent_snapshot(c.store, id)
    end

    assert {:ok, %{branch: %{id: "success"}}} =
             Server.regenerate(source, destination: {@manager, "success"})

    for number <- 1..63 do
      assert {:ok, _} = Conversations.fork(source, "fork-#{number}", at: id)
    end

    assert {:error, :fork_limit} =
             Server.regenerate(source, destination: {@manager, "over-limit"})
  end

  test "a regeneration error reports the branch when it has a live owner", c do
    source = owner(c, "source", ExAgent.new(model: %Test{script: ["Original answer"]}))
    assert {:ok, _} = Server.chat(source, "Question")
    start_manager(c)

    admit = fn key, _ ->
      assert {:ok, _} = Conversations.ensure(@manager, key, create: false)
      {:error, :policy}
    end

    assert {:error, {:branch_created, %{id: "retained"}, :policy}} =
             Server.regenerate(source, destination: {@manager, "retained"}, admit: admit)

    assert {:ok, %Snapshot{}} = Store.load_agent_snapshot(c.store, "retained")
  end

  test "regeneration validates its options and replacement prompt before forking", c do
    source = owner(c, "source", ExAgent.new(model: %Test{script: ["Original answer"]}))
    assert {:ok, _} = Server.chat(source, "Question")
    start_manager(c)
    opts = [destination: {@manager, "branch"}]

    assert_raise ArgumentError, fn -> Server.regenerate(source, queue: false) end

    for option <- [:queue, :message_history] do
      assert_raise ArgumentError, fn ->
        Server.regenerate(source, opts ++ [run_options: [{option, nil}]])
      end
    end

    assert {:error, :invalid_prompt} = Server.regenerate(source, opts ++ [prompt: false])
    assert {:error, :not_found} = Store.load_agent_snapshot(c.store, "branch")
  end

  test "open external deferral in a branch retains the whole primary family", c do
    source = save_turn(c.store, "source")
    assert {:ok, _} = Conversations.fork({c.store, source}, "branch", at: "run")

    tool =
      Tool.new(
        name: "memo",
        requires_deferral: true,
        call: fn _, _ -> {:defer, %{"job_id" => "synthetic-external-job"}} end
      )

    branch = owner(c, "branch", ExAgent.new(model: %Test{script: [call()]}, tools: [tool]))
    assert {:ok, %{status: :paused, run_id: run}} = Server.chat(branch, "Start external job")

    assert {:ok, [%Continuation.DeferredCall{kind: :external} = deferred]} =
             Server.pending(branch)

    assert {:error, :open_effects} = Conversations.fork(branch, "unsafe", at: run)

    assert {:ok, receipt} = Retention.erase(c.store, source, [])
    assert receipt[:snapshot] == {:retained, :open_external_deferral}
    assert {:ok, _} = Store.load_agent_snapshot(c.store, source)
    assert {:ok, _} = Store.load_record(c.store, :agent, "branch")
    assert {:error, :subject_erased} = Conversations.fork({c.store, source}, "later", at: "run")

    assert {:ok, _} =
             Continuation.supply_result(c.store, deferred, {:not_executed, "confirmed"},
               actor: :host,
               authorize: fn :host, :supply_result, _ -> {:ok, "operator"} end,
               tool: tool
             )

    assert {:ok, erased} = Retention.erase(c.store, "branch", [])
    assert erased[:snapshot] == :deleted
    assert {:error, :not_found} = Store.load_agent_snapshot(c.store, source)
  end

  test "snapshot histories with unresolved tool returns cannot become branches", c do
    {_, calls} = call()

    result = %Part.ToolReturn{
      tool_call_id: "memo-1",
      tool_name: "memo",
      content: nil,
      status: :unknown
    }

    history = [
      %Request{run_id: "run", parts: [%Part.User{content: "question"}]},
      %Response{parts: calls, finish_reason: :tool_calls},
      %Request{parts: [result]},
      %Response{parts: [%Part.Text{content: "answer"}], finish_reason: :stop}
    ]

    snapshot = Snapshot.new(agent_id: "uncertain", history: history)
    assert :ok = Store.save_agent_snapshot(c.store, snapshot)

    assert {:error, :open_effects} =
             Conversations.fork({c.store, "uncertain"}, "invalid", at: "run")

    assert {:error, :not_found} = Store.load_agent_snapshot(c.store, "invalid")
  end

  test "forks a later settled snapshot turn after a tool exception without C7", c do
    test = self()

    exploding =
      tool(fn ->
        send(test, :tool_called)
        raise "fixture exception"
      end)

    agent =
      ExAgent.new(model: %Test{script: [call(), "Settled", "Continued"]}, tools: [exploding])

    source =
      start_supervised!(
        {Server, agent: agent, agent_id: "volatile", namespace: @namespace, store: c.store}
      )

    assert {:error, %ExAgent.RunError{}} = Server.chat(source, "Failed turn")
    assert_receive :tool_called
    assert {:ok, second} = Server.chat(source, "Settled turn")
    assert {:ok, _} = Conversations.fork(source, "copied", at: second.run_id)
    assert {:ok, _} = Conversations.fork({c.store, "volatile"}, "cold", at: second.run_id)

    branch =
      owner(c, "copied", ExAgent.new(model: %Test{script: ["Continued"]}, tools: [exploding]))

    assert {:ok, history} = Server.history(branch)
    assert Enum.any?(Message.parts(history), &match?(%Part.ToolReturn{status: :unknown}, &1))
    assert {:ok, %{output: "Continued"}} = Server.chat(branch, "New turn")
    refute_received :tool_called

    start_supervised!(
      {Conversations,
       name: @manager,
       partitions: 1,
       server: fn _ ->
         [
           agent: ExAgent.new(model: %Test{script: ["Regenerated"]}, tools: [exploding]),
           store: c.store,
           continuation: continuation(c)
         ]
       end}
    )

    assert {:ok, %{branch: %{id: "regenerated"}}} =
             Server.regenerate(source, destination: {@manager, "regenerated"}, at: second.run_id)

    assert {:ok, regenerated} =
             Conversations.ensure(@manager, {@namespace, "regenerated"}, create: false)

    assert {:ok, prefix} = Server.history(regenerated)
    assert Enum.any?(Message.parts(prefix), &match?(%Part.ToolReturn{status: :unknown}, &1))
    refute_received :tool_called
  end

  test "a guarded prefix keeps accepted rows through its first C7 claim", c do
    source =
      owner(
        c,
        "source",
        ExAgent.new(
          model: %Test{label: "Draft"},
          output_validators: [fn _, _ -> {:ok, "Accepted source"} end]
        )
      )

    assert {:ok, first} = Server.chat(source, "Earlier")
    assert {:ok, _} = Conversations.fork(source, "fork", at: first.run_id)

    branch =
      owner(
        c,
        "fork",
        ExAgent.new(
          model: %Test{label: "Draft"},
          output_validators: [fn _, _ -> {:ok, "Accepted branch"} end]
        )
      )

    assert {:ok, %{items: ["Earlier", "Accepted source"]}} =
             Server.history_page(branch, projection: :chat)

    assert {:ok, _} = Server.chat(branch, "Next")

    assert {:ok, %{items: ["Earlier", "Accepted source", "Next", "Accepted branch"]}} =
             Server.history_page(branch, projection: :chat)
  end

  test "AI SDK regenerates from the stored prompt and Server can submit an edit", c do
    source = owner(c, "source", ExAgent.new(model: %Test{script: ["First answer", "Old answer"]}))
    assert {:ok, _} = Server.chat(source, "First question")
    assert {:ok, old} = Server.chat(source, "Original second question")

    assert {:ok, %{turn_ref: ref, prompt: "Original second question"}} =
             Server.regeneration_target(source)

    assert ref == old.run_id

    assert {:ok, %{turn_ref: ^ref, prompt: "Original second question"}} =
             Server.regeneration_target(source, timeout: 5_000)

    test = self()

    start_supervised!(
      {Conversations,
       name: @manager,
       partitions: 1,
       server: fn {_, id} ->
         model = %Test{
           script: [
             fn messages, _ ->
               send(test, {id, messages})
               "Alternate answer"
             end
           ]
         }

         [agent: ExAgent.new(model: model), store: c.store, continuation: continuation(c)]
       end}
    )

    assert {:error, :invalid_regeneration_request} =
             AISDK.regenerate(source, %{"trigger" => "submit-message"},
               destination: {@manager, "invalid"}
             )

    body = %{"trigger" => "regenerate-message", "messageId" => ref, "messages" => ["untrusted"]}
    admission = Server.new_admission_key()
    opts = [destination: {@manager, "regen"}, run_options: [idempotency_key: admission]]
    assert {:ok, %{branch: %{id: "regen"}, run_id: run_id}} = AISDK.regenerate(source, body, opts)

    assert_receive {"regen", messages}
    assert prompt_of(messages) == "Original second question"
    history = Message.to_json(messages)
    assert history =~ "First answer"
    refute history =~ "Old answer"
    refute history =~ "untrusted"
    assert {:error, :destination_exists} = AISDK.regenerate(source, body, opts)
    assert {:ok, restored} = Conversations.ensure(@manager, {@namespace, "regen"}, create: false)
    assert {:ok, %{run_id: ^run_id}} = Server.receipt(restored, admission)

    assert {:ok, %{branch: %{id: "edit"}}} =
             Server.regenerate(source, destination: {@manager, "edit"}, prompt: "Edited")

    assert_receive {"edit", edited}
    assert prompt_of(edited) == "Edited"
    refute Message.to_json(edited) =~ "Original second question"
    assert {:ok, original} = Server.history(source)
    assert Message.to_json(original) =~ "Old answer"
  end

  test "a fork can be reset and restored before its first C7 run", c do
    source = save_turn(c.store, "source")
    assert {:ok, _} = Conversations.fork({c.store, source}, "fork", at: "run")
    agent = ExAgent.new(model: %Test{script: ["Answer"]})
    first = owner(c, "fork", agent)
    assert :ok = Server.reset(first)
    stop_supervised!({Server, "fork"})
    next = owner(c, "fork", agent)
    assert {:ok, []} = Server.history(next)
    assert {:ok, %{output: "Answer"}} = Server.chat(next, "Restarted")
    assert {:ok, record} = Store.load_record(c.store, :agent, "fork")
    assert record["snapshot"]["metadata"]["forked_from"]["id"] == "source"
  end

  defp prompt_of(messages) do
    %Request{parts: [%Part.User{content: text}]} = List.last(messages)
    text
  end

  defp save_turn(store, id) do
    snapshot =
      Snapshot.new(
        agent_id: id,
        history: [
          %Request{run_id: "run", parts: [%Part.User{content: "question"}]},
          %Response{parts: [%Part.Text{content: "answer"}], finish_reason: :stop}
        ]
      )

    assert :ok = Store.save_agent_snapshot(store, snapshot)
    id
  end

  defp signed_response do
    %Response{
      parts: [
        %Part.Thinking{content: "synthetic-thought", signature: "synthetic-signature"},
        %Part.Text{content: "First answer"}
      ],
      finish_reason: :stop,
      usage: %Usage{input_tokens: 15, output_tokens: 6},
      continuation: %{
        "version" => 5,
        "profile" => "anthropic_messages_v1",
        "provider" => "anthropic",
        "model" => "claude-haiku-5-5",
        "endpoint" => nil,
        "reasoning_mode" => "enabled",
        "reasoning_effort" => "high",
        "routing" => nil,
        "arguments_codec" => "exagent.arguments/1",
        "message_metadata" => %{"exagent_reasoning_prefix" => %{"version" => 1}},
        "reasoning_details" => [],
        "reasoning" => [
          %{
            "kind" => "anthropic_thinking",
            "text" => "synthetic-thought",
            "signature" => "synthetic-signature"
          }
        ]
      }
    }
  end

  defp call,
    do: {:tool_calls, [%Part.ToolCall{tool_name: "memo", args: %{}, tool_call_id: "memo-1"}]}

  defp tool(fun), do: Tool.new(name: "memo", call: fn _, _ -> fun.() end)

  defp assert_regeneration_error(c, source, reason) do
    assert {:error, ^reason} = Server.regeneration_target(source)
    assert {:error, ^reason} = Server.regeneration_target(source, timeout: 5_000)
    assert {:error, ^reason} = Server.regenerate(source, destination: {@manager, "branch"})
    assert {:error, :not_found} = Store.load_agent_snapshot(c.store, "branch")
  end

  defp start_manager(c) do
    start_supervised!(
      {Conversations,
       name: @manager,
       partitions: 1,
       server: fn _ ->
         [agent: ExAgent.new(model: %Test{}), store: c.store, continuation: continuation(c)]
       end}
    )
  end

  defp owner(c, id, agent) do
    start_supervised!(
      Supervisor.child_spec(
        {Server,
         [
           agent: agent,
           agent_id: id,
           namespace: @namespace,
           store: c.store,
           continuation: continuation(c)
         ]},
        id: {Server, id}
      )
    )
  end

  defp continuation(c) do
    ref = %{"id" => "fork-test", "version" => "1"}

    %{
      durability: c.durability,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      },
      expires_at: nil,
      lease_ms: 60_000
    }
  end
end
