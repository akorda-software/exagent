defmodule ExAgent.FollowUpsTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Catalog, Conversations, Jobs, Message, Retention, Server, Store, TestRepo, Tool}
  alias ExAgent.Continuation.Recovery
  alias ExAgent.Jobs.Durable.FollowUps
  alias ExAgent.Message.Part.{JobNotice, ToolCall, ToolReturn}
  alias ExAgent.Message.Usage
  alias ExAgent.Models.Test
  alias ExAgent.Tool.FollowUp
  alias ExAgent.UsageLimits.Budget
  alias ExAgent.UsageLimits.Budget.ETS, as: Ledger

  @store __MODULE__.Store
  @conversations __MODULE__.Conversations
  @namespace "follow-up-tenant"
  @key {@namespace, "conversation"}
  @now 100_000
  @due 105_000
  @usage Usage.with_estimated_cost(%Usage{input_tokens: 1, output_tokens: 1}, 1)

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule ClockRepo do
    def query(sql, params, opts \\ []) do
      now = Agent.get(__MODULE__, & &1)

      sql =
        sql
        |> String.replace("clock_timestamp()", "to_timestamp(#{now}/1000.0)")
        |> String.replace("statement_timestamp()", "to_timestamp(#{now}/1000.0)")

      Repo.query(sql, params, opts)
    end

    defdelegate transaction(fun, opts), to: Repo
    defdelegate rollback(reason), to: Repo
    defdelegate in_transaction?(), to: Repo
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up(version: 1)
    def down, do: ExAgent.Migration.down(version: 0)
  end

  setup context do
    clock = start_supervised!({Agent, fn -> @now end}, id: :clock)

    store =
      if context[:postgres] do
        true = Process.register(clock, ClockRepo)
        schema = "follow_up_#{System.unique_integer([:positive])}"
        TestRepo.query!("CREATE SCHEMA #{schema}")
        on_exit(fn -> TestRepo.query!("DROP SCHEMA #{schema} CASCADE") end)

        options =
          Keyword.take(TestRepo.config(), [
            :hostname,
            :socket_dir,
            :port,
            :database,
            :username,
            :password
          ])

        start_supervised!({Repo, options ++ [log: false, parameters: [search_path: schema]]})
        :ok = Store.Postgres.migrate(Repo)
        assert :ok = Ecto.Migrator.up(Repo, 1, Migration, log: false)
        Store.scoped({Store.Postgres, {ClockRepo, segments: true}}, @namespace)
      else
        start_supervised!({Store.ETS, name: @store})

        :sys.replace_state(@store, fn {table, headers, _} ->
          {table, headers, fn -> Agent.get(clock, & &1) end}
        end)

        Store.scoped({Store.ETS, @store}, @namespace)
      end

    %{store: store, clock: clock}
  end

  test "catalogue construction accepts an unscoped Store while execution requires the scope",
       %{store: store} do
    config = [
      id: "chat",
      policy: %{"id" => "chat-policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{dump: fn _ -> {:ok, %{}} end, load: fn model, _ -> {:ok, model} end}
    ]

    scoped = ExAgent.new(model: %Test{}, tools: FollowUp.tools(store))
    auxiliary = ExAgent.new(model: %Test{}, tools: FollowUp.tools(store.store))
    assert {:ok, ref} = Catalog.fingerprint([agent: scoped] ++ config)
    assert {:ok, ^ref} = Catalog.fingerprint([agent: auxiliary] ++ config)

    server =
      conversation(store, [schedule(@due, "review"), "no scope"], tool_store: store.store)

    assert {:ok, result} = Server.chat(server, "schedule")
    assert %ToolReturn{status: :tool_error, content: error} = last_tool(result.messages)
    assert error =~ "configured durable conversation"
    assert {:ok, []} = FollowUps.list(store, "conversation")
  end

  for backend <- [:ets, :postgres] do
    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} restores an owner on the due date, deduplicates two deliveries and charges its tenant",
         %{store: store, clock: clock} do
      test = self()
      name = __MODULE__.TenantBudget
      start_supervised!({Ledger, name: name, limit_cents: 30, window_ms: :timer.hours(24)})
      budget = Budget.new(adapter: {Ledger, name}, reservation_cents: 2)

      script = [
        schedule(@due, "Review the result"),
        "scheduled",
        "still talking",
        fn messages, _ ->
          assert [%JobNotice{} = notice] = notices(messages)
          send(test, {:notice, notice, self()})
          receive do: (:release -> schedule(@due + 5_000, "self schedule"))
        end,
        fn messages, _ ->
          assert %ToolReturn{status: :tool_error, content: content} = last_tool(messages)
          assert content =~ "cannot schedule"
          "follow-up done"
        end,
        "queued user turn done"
      ]

      server = conversation(store, script, budget: budget)
      assert {:ok, result} = Server.chat(server, "Schedule a follow-up")

      assert %{"status" => "scheduled", "follow_up_id" => ref} =
               last_tool(result.messages).content

      assert {:ok, [%Jobs.Job{id: ^ref, backend: :durable, status: :pending, retry_at: due}]} =
               FollowUps.list(store, "conversation")

      assert DateTime.to_unix(due, :millisecond) == @due
      assert {:ok, %{items: items}} = Retention.inventory(store, id: "conversation")
      assert {:job, ref} in items

      authorize = fn :system, :deliver_follow_up, target ->
        send(test, {:delivery, self(), target})
        receive do: (:proceed -> {:ok, "scheduler"})
      end

      one = recovery(store, :one, authorize)
      two = recovery(store, :two, authorize)

      assert {:ok, %{follow_ups: %{submitted: 0}}} = Recovery.sweep(one)
      assert {:ok, %{output: "still talking"}} = Server.chat(server, "Keep chatting")
      assert {:ok, %{charged_cents: 3, held_cents: 0}} = Budget.balance(budget, [])
      assert :ok = Conversations.stop(@conversations, @key)
      assert Conversations.whereis(@conversations, @key) == nil

      time(clock, @due)
      left = Task.async(fn -> Recovery.sweep(one) end)
      right = Task.async(fn -> Recovery.sweep(two) end)

      target = %{namespace: @namespace, id: "conversation", follow_up_id: ref, retry_at: @due}
      assert_receive {:delivery, ^one, ^target}, 5_000
      assert_receive {:delivery, ^two, ^target}, 5_000
      send(one, :proceed)
      send(two, :proceed)

      assert_receive {:notice, %JobNotice{job_id: ^ref, follow_up: "Review the result"} = notice,
                      worker},
                     5_000

      delivered = Task.await_many([left, right])

      assert [
               {:ok, %{follow_ups: %{submitted: 0, deferred: 1}}},
               {:ok, %{follow_ups: %{submitted: 1, deferred: 0}}}
             ] =
               Enum.sort_by(delivered, fn {:ok, result} -> result.follow_ups.submitted end)

      replacement = Conversations.whereis(@conversations, @key)
      assert is_pid(replacement) and replacement != server
      assert {:ok, []} = FollowUps.list(store, "conversation")

      assert {:ok, %{status: :admitted, run_id: queued}} =
               Server.send_message(replacement, "Send during the follow-up")

      assert {:ok, turns} = Server.turns(replacement)
      assert Enum.any?(turns, &(&1.run_id == queued and &1.status == :queued))
      send(worker, :release)
      eventually(fn -> assert {:ok, %{status: :idle}} = Server.health(replacement) end)

      assert {:ok, messages} = Server.history(replacement)
      assert [^notice] = notices(messages)
      assert {:ok, decoded} = messages |> Message.to_json() |> Message.from_json()
      assert [^notice] = notices(decoded)
      assert {:ok, %{charged_cents: 6, held_cents: 0}} = Budget.balance(budget, [])
      assert {:ok, %{follow_ups: %{submitted: 0}}} = Recovery.sweep(one)
      assert {:ok, []} = FollowUps.list(store, "conversation")
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} closes an exhausted follow-up before dispatch and accepts a later user turn",
         %{store: store, clock: clock} do
      name = __MODULE__.ExhaustedBudget
      start_supervised!({Ledger, name: name, limit_cents: 5, window_ms: :timer.hours(24)})
      budget = Budget.new(adapter: {Ledger, name}, reservation_cents: 2)
      test = self()

      script = [
        schedule(@due, "review"),
        "scheduled",
        fn messages, _ ->
          send(test, {:model_called, notices(messages)})
          "continued"
        end
      ]

      server = conversation(store, script, budget: budget)
      assert {:ok, result} = Server.chat(server, "schedule")
      assert %{"follow_up_id" => ref} = last_tool(result.messages).content
      assert {:ok, hold} = Budget.reserve(budget, "other tenant work", nil, 3)
      time(clock, @due)

      recovery =
        recovery(store, :exhausted, fn :system, :deliver_follow_up, _ -> {:ok, "host"} end)

      assert {:ok, %{follow_ups: %{submitted: 1}}} = Recovery.sweep(recovery)
      run = "run_" <> ref

      eventually(fn ->
        assert {:ok, %{failure: %{run_id: ^run}}} = Server.history_page(server, projection: :chat)
      end)

      assert {:ok, %{status: :idle}} = Server.health(server)

      assert {:ok, %{"execution" => %{"state" => "failed", "effects" => effects}}} =
               Store.load_record(store, :agent, "conversation")

      assert effects == %{}
      assert {:ok, []} = FollowUps.list(store, "conversation")
      refute_received {:model_called, _}

      assert :ok = Budget.release(hold)
      assert {:ok, %{output: "continued"}} = Server.chat(server, "new question")
      assert_receive {:model_called, []}
      assert {:ok, %{follow_ups: %{submitted: 0}}} = Recovery.sweep(recovery)
    end

    if backend == :postgres, do: @tag(:postgres)

    test "#{backend} rejects out-of-window requests, caps pending jobs and clears jobs on cancellation or erase",
         %{store: store, clock: clock} do
      script = [
        schedule(@now, "too soon"),
        "ask again",
        schedule(@now + 12_000, "too late"),
        "ask again",
        schedule(@due, "first"),
        "one scheduled",
        schedule(@due + 100, "over capacity"),
        "full",
        call("list_follow_ups", %{}),
        fn messages, _ ->
          assert %{"follow_ups" => [%{"follow_up_id" => ref, "topic" => "first"}]} =
                   last_tool(messages).content

          call("cancel_follow_up", %{"follow_up_id" => ref})
        end,
        "tool cancelled",
        schedule(@due, "conversation cancellation"),
        "scheduled",
        schedule(@due, "subject erase"),
        "scheduled"
      ]

      server =
        conversation(store, script,
          tools: [max_pending: 1, min_delay_ms: 2_000, max_delay_ms: 10_000]
        )

      assert {:ok, result} = Server.chat(server, "too soon")
      assert %ToolReturn{status: :validation_error} = last_tool(result.messages)
      assert {:ok, result} = Server.chat(server, "too late")
      assert %ToolReturn{status: :validation_error} = last_tool(result.messages)
      assert {:ok, _} = Server.chat(server, "schedule one")
      assert {:ok, result} = Server.chat(server, "try another")
      assert %ToolReturn{status: :tool_error, content: error} = last_tool(result.messages)
      assert error =~ "limit"

      assert {:ok, result} = Server.chat(server, "list and cancel")
      assert %ToolReturn{content: %{"status" => "cancelled"}} = last_tool(result.messages)
      assert {:ok, []} = FollowUps.list(store, "conversation")

      assert {:ok, _} = Server.chat(server, "schedule again")
      assert :ok = Server.abort(server, cancel_follow_ups: true)
      assert {:ok, []} = FollowUps.list(store, "conversation")

      assert {:ok, result} = Server.chat(server, "schedule before erase")
      assert %{"follow_up_id" => ref} = last_tool(result.messages).content
      assert {:ok, %{items: items}} = Retention.inventory(store, id: "conversation")
      assert {:job, ref} in items

      if unquote(backend) == :postgres do
        assert_raise ArgumentError, ~r/holds data/, fn ->
          Ecto.Migrator.down(Repo, 1, Migration, log: false)
        end

        assert ExAgent.Migration.migrated_version(repo: Repo) == 1
      end

      assert :ok = Conversations.stop(@conversations, @key)

      assert {:ok, receipt} = Retention.erase(store, "conversation", [])

      assert %{snapshot: :deleted, journal: :deleted, jobs: [], follow_ups: [^ref]} =
               Map.new(receipt)

      assert {:ok, retry} = Retention.erase(store, "conversation", [])
      assert retry[:follow_ups] == []

      assert {:ok, %{items: []}} = Retention.inventory(store, id: "conversation")
      assert {:error, :subject_erased} = FollowUps.list(store, "conversation")

      time(clock, @due)
      recovery = recovery(store, :erased, fn _, _, _ -> flunk("an erased job was selected") end)

      assert {:ok, %{follow_ups: %{submitted: 0, deferred: 0, rejected: 0}}} =
               Recovery.sweep(recovery)

      assert Conversations.whereis(@conversations, @key) == nil

      if unquote(backend) == :postgres do
        assert :ok = Ecto.Migrator.down(Repo, 1, Migration, log: false)
        assert ExAgent.Migration.migrated_version(repo: Repo) == 0
      end
    end
  end

  test "a cancellation between scan and dispatch keeps the stale notice out of history",
       %{store: store, clock: clock} do
    server = conversation(store, [schedule(@due, "remove this"), "scheduled", "after"])
    assert {:ok, result} = Server.chat(server, "schedule")
    assert %{"follow_up_id" => ref} = last_tool(result.messages).content
    time(clock, @due)

    test = self()

    recovery =
      recovery(store, :race, fn :system, :deliver_follow_up, target ->
        send(test, {:delivery, self(), target})
        receive do: (:proceed -> {:ok, "scheduler"})
      end)

    sweep = Task.async(fn -> Recovery.sweep(recovery) end)
    assert_receive {:delivery, ^recovery, %{follow_up_id: ^ref}}, 5_000
    assert {:ok, 1} = FollowUps.cancel_all(store, "conversation")
    send(recovery, :proceed)
    assert {:ok, _} = Task.await(sweep)
    eventually(fn -> assert {:ok, %{status: :idle}} = Server.health(server) end)
    assert {:ok, %{output: "after"} = result} = Server.chat(server, "continue")
    assert notices(result.messages) == []
  end

  test "a scoped delivery denied by the system policy can be authorized on a later sweep",
       %{store: store, clock: clock} do
    server =
      conversation(
        store,
        [schedule(@due, "first"), "scheduled", schedule(@due + 2_000, "second"), "chained"],
        tools: [allow_chaining: true]
      )

    assert {:ok, _} = Server.chat(server, "schedule")
    time(clock, @due)

    denied = recovery(store, :denied, fn :system, :deliver_follow_up, _ -> :deny end)
    assert {:ok, %{follow_ups: %{rejected: 1}}} = Recovery.sweep(denied)
    assert {:ok, [_]} = FollowUps.list(store, "conversation")

    allowed =
      recovery(store, :allowed, fn :system, :deliver_follow_up, _ -> {:ok, "approved"} end)

    assert {:ok, %{follow_ups: %{submitted: 1}}} = Recovery.sweep(allowed)
    eventually(fn -> assert {:ok, %{status: :idle}} = Server.health(server) end)

    assert {:ok, [%Jobs.Job{retry_at: next}]} = FollowUps.list(store, "conversation")
    assert DateTime.to_unix(next, :millisecond) == @due + 2_000
  end

  test "a background Job notice from a follow-up cannot schedule again after resume",
       %{store: store, clock: clock} do
    test = self()
    jobs = start_supervised!({Jobs, name: __MODULE__.BackgroundJobs})

    background =
      Tool.new(name: "prepare_report", call: fn _, _ -> "ready" end)
      |> Jobs.background(
        jobs: jobs,
        notify: fn job, _ctx ->
          server = Conversations.whereis(@conversations, @key)
          send(test, {:job_notified, Jobs.notify_server(server, job)})
        end
      )

    review =
      Tool.new(
        name: "review_report",
        effect: :read,
        requires_approval: true,
        call: fn _, _ -> "reviewed" end
      )

    script = [
      schedule(@due, "review"),
      "scheduled",
      call("prepare_report", %{}),
      "report requested",
      call("review_report", %{}),
      schedule(@due + 5_000, "another from the Job notice"),
      "notice handled",
      schedule(@due + 5_000, "another from a user send"),
      "scheduled again"
    ]

    server = conversation(store, script, extra_tools: [background, review])
    assert {:ok, _} = Server.chat(server, "schedule")
    time(clock, @due)
    recovery = recovery(store, :chain, fn :system, :deliver_follow_up, _ -> {:ok, "host"} end)
    assert {:ok, %{follow_ups: %{submitted: 1}}} = Recovery.sweep(recovery)

    assert_receive {:job_notified, :ok}, 5_000

    eventually(fn -> assert {:ok, %{status: :paused}} = Server.health(server) end)
    assert :ok = Conversations.stop(@conversations, @key)
    assert {:ok, replacement} = Conversations.ensure(@conversations, @key, create: false)
    assert {:ok, [%{tool_name: "review_report"} = request]} = Server.pending(replacement)

    assert {:ok, %{continuation: ready}} =
             Server.decide(replacement, request, :approve,
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "reviewer"} end
             )

    assert {:ok, %{output: "notice handled", messages: messages}} =
             Server.resume(replacement, ready)

    assert %ToolReturn{tool_name: "schedule_follow_up", status: :tool_error} = last_tool(messages)

    assert {:ok, []} = FollowUps.list(store, "conversation")
    assert {:ok, _} = Server.send_message(replacement, "schedule again")
    eventually(fn -> assert {:ok, %{status: :idle}} = Server.health(replacement) end)
    assert {:ok, [%Jobs.Job{status: :pending}]} = FollowUps.list(store, "conversation")
  end

  test "the host can abandon a failed follow-up with an unconfirmed model request by run ID",
       %{store: store, clock: clock} do
    test = self()

    script = [
      schedule(@due, "review"),
      "scheduled",
      fn messages, _ ->
        case List.last(messages).parts do
          [%JobNotice{}] ->
            send(test, :follow_up_model_dispatched)
            raise "test model unavailable"

          [%Message.Part.User{}] ->
            "continued"
        end
      end
    ]

    server = conversation(store, script)
    assert {:ok, result} = Server.chat(server, "schedule")
    assert %{"follow_up_id" => ref} = last_tool(result.messages).content
    time(clock, @due)

    recovery =
      recovery(store, :model_failure, fn :system, :deliver_follow_up, _ -> {:ok, "host"} end)

    assert {:ok, %{follow_ups: %{submitted: 1}}} = Recovery.sweep(recovery)
    assert_receive :follow_up_model_dispatched, 5_000
    run = "run_" <> ref

    eventually(fn ->
      assert {:ok, %{status: :blocked, failure: %{run_id: ^run}}} =
               Server.history_page(server, projection: :chat)
    end)

    assert :ok = Server.abort_run(server, run)

    assert {:ok, %{"execution" => %{"state" => "cancelled", "effects" => effects}}} =
             Store.load_record(store, :agent, "conversation")

    assert [%{"state" => "running", "intent" => %{"kind" => "model"}}] = Map.values(effects)
    assert {:ok, %{output: "continued"}} = Server.chat(server, "new question")
    assert {:ok, %{follow_ups: %{submitted: 0}}} = Recovery.sweep(recovery)
    refute_received :follow_up_model_dispatched
  end

  defp recovery(store, id, authorize) do
    start_supervised!(
      {Recovery,
       store: store,
       actor: :system,
       authorize: authorize,
       follow_ups: [conversations: @conversations],
       interval_ms: 60_000},
      id: id
    )
  end

  defp conversation(store, script, opts \\ []) do
    model = %Test{script: script, usage: @usage}
    tool_store = Keyword.get(opts, :tool_store, store)
    tools = FollowUp.tools(tool_store, opts[:tools] || []) ++ Keyword.get(opts, :extra_tools, [])
    agent = ExAgent.new(model: model, tools: tools, spend_budget: opts[:budget])

    factory = fn {@namespace, _id} ->
      [
        agent: agent,
        store: store,
        continuation: %{
          durability: Store.capabilities(store).durability,
          definition: %{"id" => "fixture", "version" => "1"},
          policy: %{"id" => "fixture", "version" => "1"},
          model_ref: %{"id" => "test", "version" => "1"},
          model_codec: %{
            dump: fn m -> {:ok, %{"index" => m.index}} end,
            load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
          },
          expires_at: nil,
          lease_ms: 60_000
        }
      ]
    end

    start_supervised!({Conversations, name: @conversations, server: factory, partitions: 1})
    assert {:ok, server} = Conversations.ensure(@conversations, @key)
    server
  end

  defp call(name, args) do
    {:tool_calls,
     [
       %ToolCall{
         tool_name: name,
         tool_call_id: "call-#{System.unique_integer([:positive])}",
         args: args
       }
     ]}
  end

  defp schedule(at, topic) do
    due = at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
    call("schedule_follow_up", %{"topic" => topic, "due_at" => due})
  end

  defp notices(messages), do: for(%JobNotice{} = part <- Message.parts(messages), do: part)

  defp last_tool(messages),
    do: List.last(for(%ToolReturn{} = part <- Message.parts(messages), do: part))

  defp time(clock, now), do: Agent.update(clock, fn _ -> now end)

  defp eventually(check, attempts \\ 200)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    check.()
  rescue
    ExUnit.AssertionError ->
      Process.sleep(10)
      eventually(check, attempts - 1)
  end
end
