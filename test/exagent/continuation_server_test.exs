defmodule ExAgent.ContinuationServerTest do
  use ExUnit.Case, async: false
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]
  alias ExAgent.{Continuation, Eval, Event, Permissions, PubSub, Run, Server, Store, Tool}
  alias ExAgent.Continuation.{Checkpoint, Frame, Record}
  alias ExAgent.Eval.Online
  alias ExAgent.Message.{Part, Response, Usage}

  # A Test model whose continuation preflight the test can close: a confirmed
  # runtime error before the continuation writer registers.
  defmodule GatedModel do
    @behaviour ExAgent.Model
    defstruct [:gate, label: nil, script: [], index: 0]

    def model_name(_), do: "test"
    def system(_), do: "test"
    def profile(_), do: %ExAgent.ModelProfile{supports_tools: true}

    def request(model, messages, settings, params) do
      inner = struct(ExAgent.Models.Test, Map.take(model, [:label, :script, :index]))

      with {:ok, response, inner} <-
             ExAgent.Models.Test.request(inner, messages, settings, params),
           do: {:ok, response, %{model | index: inner.index}}
    end

    def validate_resume(model, _messages, _settings, _params),
      do: if(:atomics.get(model.gate, 1) == 0, do: :ok, else: {:error, :model_unavailable})
  end

  defmodule HoldApprovedTool do
    use ExAgent.Capability
    defstruct [:owner, :armed]

    @impl true
    def before_tool_call(cap, call, _ctx) do
      if :atomics.get(cap.armed, 1) == 1 do
        send(cap.owner, {:before_approved_tool, self()})
        receive do: (:release_tool -> :ok)
      end

      {:ok, call}
    end
  end

  defmodule DeferredCommitStore do
    def capabilities({backing, _}), do: Store.capabilities(adapter(backing))

    def load_record({backing, _}, key) do
      {module, store} = adapter(backing)
      module.load_record(store, key)
    end

    def scan_records({backing, _}, namespace, query) do
      {module, store} = adapter(backing)
      module.scan_records(store, namespace, query)
    end

    def transition({backing, control}, key, revision, command) do
      {module, store} = adapter(backing)

      defer =
        Agent.get_and_update(control, fn data ->
          if data.block == command["operation"],
            do: {{true, data.owner, Map.get(data, :capture)}, %{data | block: nil}},
            else: {false, data}
        end)

      case defer do
        {true, owner, capture} ->
          caller = self()
          ref = make_ref()

          external =
            spawn(fn ->
              receive do
                :commit ->
                  result = module.transition(store, key, revision, command)
                  send(caller, {ref, result})
                  send(owner, {:deferred_result, command["operation"], result})

                :commit_without_ack ->
                  result = module.transition(store, key, revision, command)
                  send(owner, {:committed_without_ack, command["operation"], result})

                  receive do
                    :release_ack -> :ok
                  end

                  send(caller, {ref, result})
                  send(owner, {:deferred_ack, command["operation"]})

                :lose_ack ->
                  result = module.transition(store, key, revision, command)
                  send(owner, {:committed_without_ack, command["operation"], result})
                  send(caller, {ref, {:error, :ack_lost}})

                :reject_save ->
                  send(caller, {ref, {:error, :save_failed}})
              end
            end)

          send(owner, {:deferred_commit, command["operation"], external, caller})
          if capture, do: send(owner, {:deferred_command, revision, command})

          receive do
            {^ref, result} -> result
          end

        false ->
          module.transition(store, key, revision, command)
      end
    end

    defp adapter({_, _} = store), do: store
    defp adapter(table), do: {Store.ETS, table}
  end

  defmodule BlockingCreateStore do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record({table, _}, key), do: Store.ETS.load_record(table, key)

    def scan_records({table, _}, namespace, query),
      do: Store.ETS.scan_records(table, namespace, query)

    def transition({table, owner}, key, revision, command) do
      if command["operation"] == "create" do
        send(owner, {:creating_record, self()})

        receive do
          :release_create -> :ok
        end
      end

      Store.ETS.transition(table, key, revision, command)
    end
  end

  defmodule BarrierFaultStore do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}

    def load_record({table, control, _}, key),
      do: DeferredCommitStore.load_record({table, control}, key)

    def scan_records({table, control, _}, namespace, query),
      do: DeferredCommitStore.scan_records({table, control}, namespace, query)

    def transition({table, control, fault}, key, revision, command) do
      mode =
        if command["operation"] in ["create_cancelled", "fence_admission"],
          do: Agent.get_and_update(fault, &{&1, :ok}),
          else: :ok

      case mode do
        :before ->
          {:error, :save_failed}

        :after ->
          {:ok, _} = DeferredCommitStore.transition({table, control}, key, revision, command)
          {:error, :ack_lost}

        :ok ->
          DeferredCommitStore.transition({table, control}, key, revision, command)
      end
    end
  end

  defmodule ResetFaultStore do
    def capabilities(_), do: %{continuation: :atomic, durability: :ephemeral}
    def load_record({table, _}, key), do: Store.ETS.load_record(table, key)

    def scan_records({table, _}, namespace, query),
      do: Store.ETS.scan_records(table, namespace, query)

    def transition({table, fault}, key, revision, command) do
      mode =
        if command["operation"] == "reset_snapshot",
          do: Agent.get_and_update(fault, &{&1, :ok}),
          else: :ok

      mode =
        case mode do
          {:measure, action, owner} ->
            {namespace, :agent, id} = key

            token = %{
              "token_version" => 1,
              "namespace" => namespace,
              "id" => id,
              "expected_revision" => revision,
              "command" => command
            }

            send(owner, {:reset_token_bytes, :erlang.external_size(token)})
            action

          action ->
            action
        end

      case mode do
        :before ->
          {:error, :save_failed}

        :after ->
          {:ok, _} = Store.ETS.transition(table, key, revision, command)
          {:error, :ack_lost}

        :ok ->
          Store.ETS.transition(table, key, revision, command)
      end
    end
  end

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: {Store.ETS, __MODULE__}}
  end

  test "a direct C7 run publishes its validated output when opened in Server", %{store: store} do
    namespace = "server-c7"
    id = "direct-validated"
    scoped = Store.scoped(store, namespace)
    continuation = config()

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: ["internal draft"]},
        output_validators: [fn _, _ -> {:ok, "accepted answer"} end]
      )

    history = [
      ExAgent.Message.new_request([%Part.User{content: "earlier question"}]),
      ExAgent.Message.new_response([%Part.Text{content: "unverified answer"}])
    ]

    assert {:ok, %{output: "accepted answer"}} =
             ExAgent.run(agent, "question",
               message_history: history,
               continuation: Map.merge(continuation, %{id: id, store: scoped})
             )

    assert {:ok,
            %{
              "execution" => %{"state" => "completed"},
              "snapshot" => %{
                "output_guarded" => true,
                "accepted_rows" => [[3, "accepted answer"]]
              }
            }} = Store.load_record(scoped, :agent, id)

    assert {:ok, server} =
             Server.start_link(
               agent: agent,
               agent_id: id,
               namespace: namespace,
               store: store,
               missing: :error,
               continuation: continuation
             )

    assert {:ok, [_, _, _, response]} = Server.history(server)
    assert Response.text(response) == "internal draft"

    assert {:ok, %{items: ["earlier question", nil, "question", "accepted answer"]}} =
             Server.history_page(server, projection: :chat)
  end

  test "a continuation snapshot preserves the presentation policy under a plain definition", %{
    store: store
  } do
    id = "protected-presentation"
    namespace = "server-c7"
    model = %ExAgent.Models.Test{label: "unpublished candidate"}

    protected =
      ExAgent.new(model: model, output_validators: [fn _, _ -> {:ok, "accepted"} end])

    opts = [agent_id: id, store: store, namespace: namespace, continuation: config()]
    {:ok, server} = Server.start_link([agent: protected] ++ opts)
    assert {:ok, %{output: "accepted"}} = Server.chat(server, "first")

    assert {:ok,
            %{"snapshot" => %{"output_guarded" => true, "accepted_rows" => [[1, "accepted"]]}}} =
             Store.load_record(Store.scoped(store, namespace), :agent, id)

    assert {:ok, %{items: ["first", "accepted"]}} = Server.history_page(server, projection: :chat)
    assert :ok = GenServer.stop(server)

    {:ok, restored} = Server.start_link([agent: ExAgent.new(model: model)] ++ opts)

    assert {:ok, %{items: ["first", "accepted"], output_guarded?: true}} =
             Server.history_page(restored, projection: :chat)

    seed = ExAgent.Message.new_request([%Part.User{content: "replacement prefix"}])

    assert {:ok, %{output: "unpublished candidate"}} =
             Server.chat(restored, "different turn", message_history: [seed])

    assert {:ok, %{items: ["replacement prefix", "different turn", "unpublished candidate"]}} =
             Server.history_page(restored, projection: :chat)

    assert :ok = Server.reset(restored)
    assert :ok = GenServer.stop(restored)
    {:ok, cleared} = Server.start_link([agent: ExAgent.new(model: model)] ++ opts)

    assert {:ok, %{items: [], output_guarded?: false}} =
             Server.history_page(cleared, projection: :chat)
  end

  test "a finish CAS adds acceptance once and retry adopts it after a lost acknowledgement", %{
    store: {_, table}
  } do
    owner = self()
    control = start_supervised!({Agent, fn -> %{owner: owner, block: nil} end})

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{script: ["first candidate", "second candidate"]},
        output_validators: [
          fn value, _ ->
            send(owner, {:validated, value})
            {:ok, String.replace(value, "candidate", "accepted")}
          end
        ]
      )

    opts = [
      agent: agent,
      agent_id: "guarded-finish-ack",
      namespace: "server-c7",
      store: {DeferredCommitStore, {table, control}},
      continuation: config()
    ]

    store = Store.scoped(opts[:store], opts[:namespace])
    {:ok, server} = Server.start_link(opts)
    assert {:ok, _} = Server.chat(server, "one")
    assert_received {:validated, "first candidate"}

    Agent.update(control, &%{&1 | block: "finish"})
    caller = Task.async(fn -> Server.chat(server, "two") end)
    assert_receive {:deferred_commit, "finish", external, _}, 1_000
    on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
    assert_received {:validated, "second candidate"}

    assert {:ok, %{"snapshot" => %{"accepted_rows" => [[1, "first accepted"]]} = unfinished}} =
             Store.load_record(store, :agent, opts[:agent_id])

    assert {:ok, %{items: ["one", "first accepted"]}} =
             Server.history_page(server, projection: :chat)

    send(external, :lose_ack)

    assert_receive {:committed_without_ack, "finish", {:ok, %{record: committed}}}
    assert committed["snapshot"]["revision"] == unfinished["revision"]

    assert committed["snapshot"]["accepted_rows"] == [
             [1, "first accepted"],
             [3, "second accepted"]
           ]

    assert {:error, %ExAgent.RunError{reason: {:continuation_checkpoint_failed, :ack_lost}}} =
             Task.await(caller)

    assert {:ok, %{items: ["one", "first accepted", "two", nil], head: old_head}} =
             Server.history_page(server, projection: :chat)

    {:ok, reopened} = Server.start_link(opts)

    for owner <- [reopened, server] do
      if owner == server, do: assert(:ok = Server.checkpoint(owner))

      assert {:error, :cursor_expired} =
               Server.history_page(owner, since: old_head, projection: :chat)

      assert {:ok, %{items: ["one", "first accepted", "two", "second accepted"]}} =
               Server.history_page(owner, projection: :chat)
    end

    assert {:ok, ^committed} = Store.load_record(store, :agent, opts[:agent_id])
    refute_received {:validated, _}
  end

  test "a display value that does not fit the C7 checkpoint leaves the completed turn usable", %{
    store: store
  } do
    owner = self()
    large = String.duplicate("accepted", 32_000)
    namespace = "server-c7"
    id = "guarded-display-capacity"

    agent =
      ExAgent.new(
        model: %ExAgent.Models.Test{
          script: [
            fn ->
              send(owner, :requested)
              "large"
            end,
            "small"
          ]
        },
        output_validators: [
          fn
            "large", _ -> {:ok, large}
            "small", _ -> {:ok, "small final"}
          end
        ]
      )

    server =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: id,
         namespace: namespace,
         store: store,
         continuation: Map.put(config(), :max_checkpoint_bytes, 131_072)}
      )

    assert {:ok, %{status: :succeeded, output: ^large}} = Server.chat(server, "one")
    assert_received :requested
    assert {:ok, %{items: ["one", nil]}} = Server.history_page(server, projection: :chat)

    assert {:ok, %{"snapshot" => snapshot, "execution" => %{"state" => "completed"}}} =
             Store.load_record(Store.scoped(store, namespace), :agent, id)

    refute Map.has_key?(snapshot, "accepted_rows")

    assert {:ok, %{output: "small final"}} = Server.chat(server, "two")

    assert {:ok, %{items: ["one", nil, "two", "small final"]}} =
             Server.history_page(server, projection: :chat)

    refute_received :requested
  end

  for admission <- [:after_commit, :racing_create] do
    @admission admission
    test "a superseded Server stops before dispatch (#{admission})", %{store: store} do
      id = "fenced"

      opts = [
        agent: agent(self()),
        agent_id: id,
        namespace: "server-c7",
        continuation: config(),
        pubsub: :local
      ]

      winner = start_supervised!({Server, opts ++ [store: store]})

      other_store =
        if @admission == :racing_create,
          do: {BlockingCreateStore, {__MODULE__, self()}},
          else: store

      other =
        start_supervised!(
          Supervisor.child_spec({Server, opts ++ [store: other_store]}, id: :other)
        )

      mon = Process.monitor(other)

      :ok =
        ExAgent.PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(id, "server-c7"))

      waiter =
        if @admission == :racing_create do
          task = Task.async(fn -> Server.chat(other, "loser") end)
          assert_receive {:creating_record, writer}, 2000

          for request <- ["one", "two"],
              do:
                assert(
                  {:ok, %{request_id: ^request}} =
                    Server.send_message(other, "queued", request_id: request)
                )

          {task, writer}
        end

      assert {:ok, _} = Server.chat(winner, "winner")
      assert_received {:model, 0}
      assert_received :effect
      assert_received {:model, 1}
      assert {:ok, record} = Server.continuation(winner, diagnostics: true)

      if waiter do
        {task, writer} = waiter
        send(writer, :release_create)
        assert {:error, :superseded} = Task.await(task)

        for request <- ["one", "two"] do
          assert_receive {:exagent_event,
                          %Event{
                            type: :server_request_cancelled,
                            request_id: ^request,
                            payload: %{reason: "superseded"}
                          }}
        end
      else
        assert {:error, :superseded} = Server.chat(other, "loser")
      end

      assert_receive {:exagent_event,
                      %Event{type: :server_stopped, payload: %{reason: :superseded}}}

      assert_receive {:DOWN, ^mon, :process, ^other, {:shutdown, :superseded}}
      assert {:ok, ^record} = Server.continuation(winner, diagnostics: true)
      refute_received {:model, _}
      refute_received :effect
    end
  end

  test "Conversations retries a fenced turn and restores a paused approval", %{store: store} do
    alias ExAgent.Conversations
    key = {"server-c7", "managed"}
    opts = [agent: agent(self()), continuation: config(), store: store]

    start_supervised!(
      {Conversations,
       name: __MODULE__.Chats, server: fn _ -> opts end, partitions: 1, idle_timeout: 500}
    )

    {:ok, stale} = Conversations.ensure(__MODULE__.Chats, key)

    winner =
      start_supervised!({Server, opts ++ [agent_id: elem(key, 1), namespace: elem(key, 0)]})

    assert {:ok, _} = Server.chat(winner, "first")
    assert_received :effect
    assert {:ok, _} = Conversations.call(__MODULE__.Chats, key, &Server.chat(&1, "next"))
    refute Process.alive?(stale)
    refute_received :effect

    paused_key = {"server-c7", "managed-paused"}
    {:ok, paused} = Conversations.ensure(__MODULE__.Chats, paused_key)
    mon = Process.monitor(paused)

    assert {:ok, %{status: :paused}} =
             Server.chat(paused, "review", permissions: Permissions.new!(default: :ask))

    assert_receive {:DOWN, ^mon, :process, ^paused, {:shutdown, :idle}}, 3000
    {:ok, restored} = Conversations.ensure(__MODULE__.Chats, paused_key, create: false)
    assert {:ok, %{status: :paused}} = Server.health(restored)
    refute_received :effect
  end

  for {backend, initial, operation, failure} <- [
        {:ets, "create", "claim", :reject_save},
        {:ets, "start", "claim", :reject_save},
        {:postgres, "create", "claim", :reject_save},
        {:ets, "create", "create", :lose_ack},
        {:ets, "start", "start", :lose_ack},
        {:ets, "create", "claim", :lose_ack}
      ] do
    if backend == :postgres, do: @tag(:postgres)
    reason = if failure == :reject_save, do: :save_failed, else: :ack_lost
    committed_claim? = operation == "claim" and failure == :lose_ack

    test "recovery resumes a committed initial frame (#{backend}, #{initial}, #{operation} #{failure})",
         %{store: ets} do
      alias ExAgent.{Conversations, TestRepo}
      alias ExAgent.Continuation.Recovery

      store =
        if unquote(backend) == :postgres do
          table = "initial_ready_#{System.unique_integer([:positive])}"
          :ok = Store.Postgres.migrate(TestRepo, table)
          on_exit(fn -> TestRepo.query!("DROP TABLE #{table}") end)
          {Store.Postgres, {TestRepo, table: table}}
        else
          ets
        end

      test = self()
      initial = unquote(initial)
      operation = unquote(operation)
      failure = unquote(failure)
      reason = unquote(reason)
      namespace = "server-c7"
      id = "interrupted-claim"
      key = {namespace, id}
      scoped = Store.scoped(store, namespace)
      control = start_supervised!({Agent, fn -> %{owner: test, block: nil} end})
      child = agent(test)
      [tool] = child.tools
      child = %{child | tools: [%{tool | effect: :write, requires_approval: true}]}

      delegate =
        ExAgent.Coordination.delegation_tool(child,
          name: "delegate",
          continuation: Map.take(config(), [:definition, :policy, :model_ref, :model_codec])
        )

      call = %Part.ToolCall{
        tool_name: "delegate",
        tool_call_id: "delegate",
        args: %{"prompt" => "child task"}
      }

      script = [{:tool_calls, [call]}, "parent done"]
      script = if initial == "start", do: ["first turn" | script], else: script
      root = ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: [delegate])
      manager = __MODULE__.Chats

      opts = [
        agent: root,
        store: {DeferredCommitStore, {store, control}},
        continuation: %{
          config()
          | durability: Store.capabilities(store).durability,
            active_time_limit_ms: nil
        }
      ]

      start_supervised!({Conversations, name: manager, server: fn _ -> opts end, partitions: 1})
      assert {:ok, owner} = Conversations.ensure(manager, key)

      if initial == "start" do
        assert {:ok, %{output: "first turn"}} = Server.chat(owner, "setup")
      end

      Agent.update(control, &%{&1 | block: operation})
      caller = Task.async(fn -> Server.chat(owner, "interrupted turn") end)
      assert_receive {:deferred_commit, ^operation, connection, _}, 1_000
      send(connection, failure)

      assert {:error, %ExAgent.RunError{reason: {:continuation_checkpoint_failed, ^reason}}} =
               Task.await(caller)

      latest =
        if unquote(committed_claim?) do
          assert {:ok, %{status: :claimed, effects: [], lease_until: until_ms} = claim} =
                   Continuation.get(scoped, id)

          :sys.replace_state(elem(store, 1), fn {table, headers, _clock} ->
            {table, headers, fn -> until_ms + 1 end}
          end)

          assert {:ok, %{status: :ready}} =
                   Continuation.recover(scoped, id,
                     revision: claim.revision,
                     record_id: claim.record_id,
                     operation_id: "expired-unacknowledged-claim",
                     actor: :system,
                     authorize: fn :system, :recover, _ -> {:ok, "system"} end
                   )

          "recover"
        else
          initial
        end

      assert {:ok, %{status: :ready, effects: [], lease_until: nil, continuation: ref, record: r}} =
               Continuation.get(scoped, id, diagnostics: true)

      assert [%{"operation" => ^latest}] =
               Enum.filter(Map.values(r["receipts"]), &(&1["revision"] == ref.revision))

      assert {:ok, []} = Continuation.pending(scoped, id)
      refute_received {:model, _}
      refute_received :effect

      recovery =
        start_supervised!(
          {Recovery,
           store: scoped,
           actor: :system,
           authorize: fn :system, :resume, %{id: ^id, revision: revision}
                         when revision == ref.revision ->
             {:ok, "system"}
           end,
           on_ready: fn %{kind: :agent, continuation: reference} ->
             send(test, {:resume_requested, reference})
             :ok
           end,
           interval_ms: 60_000}
        )

      assert {:ok, %{woken: 1}} = Recovery.sweep(recovery)
      assert_received {:resume_requested, ^ref}

      resume = fn reference ->
        Conversations.call(manager, key, &Server.resume(&1, reference), create: false)
      end

      assert {:error, :continuation_conflict} = resume.(%{ref | revision: ref.revision + 1})
      assert {:ok, %{status: :paused}} = resume.(ref)
      assert_received {:model, 0}
      refute_received :effect
      assert {:error, :continuation_conflict} = resume.(ref)
      assert {:ok, %{woken: 0}} = Recovery.sweep(recovery)
      refute_received {:resume_requested, _}

      assert {:ok, [%{delegation_path: [%{tool_name: "delegate"}]} = request]} =
               Continuation.pending(scoped, id)

      assert {:ok, %{continuation: approved}} =
               Continuation.decide(scoped, request, :approve,
                 actor: :reviewer,
                 authorize: fn :reviewer, :approve, _ -> {:ok, "reviewer"} end
               )

      assert {:ok, %{output: "parent done"}} = resume.(approved)
      assert_received {:model, 1}
      assert_received :effect
      refute_received :effect
      assert {:ok, %{status: :completed, effects: effects}} = Continuation.get(scoped, id)
      assert [%{state: :confirmed}] = Enum.filter(effects, &(&1.effect == :write))
    end
  end

  test "direct resume supersedes the paused Server", %{store: store} do
    id = "direct"
    agent = agent(self())

    server =
      start_supervised!(
        {Server,
         agent: agent, agent_id: id, namespace: "server-c7", store: store, continuation: config()}
      )

    mon = Process.monitor(server)
    opts = [permissions: Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused}} = Server.chat(server, "first", opts)
    {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)

    {:ok, %{continuation: reference}} =
      ExAgent.Test.Review.server_decide(server, :approve, decision(record))

    config = Map.merge(config(), %{store: Store.scoped(store, "server-c7"), id: id})

    assert {:ok, %{output: "done"}} =
             ExAgent.resume(agent, reference, [continuation: config] ++ opts)

    assert {:error, :superseded} = Server.chat(server, "stale")
    assert_receive {:DOWN, ^mon, :process, ^server, {:shutdown, :superseded}}
  end

  for idle <- [100, :infinity] do
    @idle idle
    test "a turn queued behind a superseded pause never waits forever (idle #{idle})",
         %{store: store} do
      id = "direct-queue"
      agent = agent(self())

      server =
        start_supervised!(
          {Server,
           agent: agent,
           agent_id: id,
           namespace: "server-c7",
           store: store,
           pubsub: :local,
           idle_timeout: @idle,
           continuation: config()}
        )

      mon = Process.monitor(server)
      :ok = Server.attach(server, self())

      :ok =
        ExAgent.PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(id, "server-c7"))

      opts = [permissions: Permissions.new!(default: :ask)]
      assert {:ok, %{status: :paused}} = Server.chat(server, "first", opts)
      {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)

      {:ok, %{continuation: reference}} =
        ExAgent.Test.Review.server_decide(server, :approve, decision(record))

      config = Map.merge(config(), %{store: Store.scoped(store, "server-c7"), id: id})
      assert {:ok, _} = ExAgent.resume(agent, reference, [continuation: config] ++ opts)

      if @idle == :infinity do
        assert {:error, :superseded} = Server.send_message(server, "late", request_id: "late")
      else
        # Admission stays Store-free; the idle recheck runs despite the attachment.
        assert {:ok, %{request_id: "late"}} =
                 Server.send_message(server, "late", request_id: "late")

        assert_receive {:exagent_event,
                        %Event{
                          type: :server_request_cancelled,
                          request_id: "late",
                          payload: %{reason: "superseded"}
                        }},
                       1000
      end

      assert_receive {:DOWN, ^mon, :process, ^server, {:shutdown, :superseded}}, 1000
      refute_received {:model, 2}
    end
  end

  test "the Server adopts its own crashed attempt instead of reporting a supersede", %{
    store: store
  } do
    id = "own-crash"
    owner = self()

    kill = fn _, _ ->
      send(owner, :model_begun)
      server = :persistent_term.get({__MODULE__, :own_crash})
      Process.exit(:sys.get_state(server).current.pid, :kill)
      Process.sleep(:infinity)
    end

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: %ExAgent.Models.Test{script: [kill]}),
         agent_id: id,
         namespace: "server-c7",
         store: store,
         continuation: config()}
      )

    :persistent_term.put({__MODULE__, :own_crash}, server)
    on_exit(fn -> :persistent_term.erase({__MODULE__, :own_crash}) end)
    assert {:error, _} = Server.chat(server, "first")
    assert_received :model_begun
    {:ok, record} = Store.load_record(Store.scoped(store, "server-c7"), :agent, id)
    assert record["execution"]["state"] == "claimed"

    assert {:error, :continuation_pending} = Server.chat(server, "again")
    assert Process.alive?(server)
    assert {:ok, %{status: :blocked}} = Server.health(server)

    {:ok, snapshot} =
      ExAgent.Continuation.Record.snapshot(record["snapshot"], {"server-c7", :agent, id})

    {:ok, messages} = ExAgent.Server.Snapshot.messages(snapshot)
    assert Server.history(server) == {:ok, messages}
  end

  test "an invalid prompt or request ID leaves a durable conversation ready for its first turn",
       %{store: store} do
    id = "prompt-admission"
    scoped = Store.scoped(store, "server-c7")
    agent = ExAgent.new(model: %ExAgent.Models.Test{script: ["done"]})
    owner = self()

    metadata =
      Jason.Fragment.new(fn _ ->
        send(owner, :encoded_snapshot_metadata)
        ~s({"group":"fixture"})
      end)

    server =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: id,
         namespace: "server-c7",
         store: store,
         continuation: config(),
         metadata: metadata}
      )

    assert_received :encoded_snapshot_metadata
    assert {:error, :invalid_prompt} = Server.chat(server, nil)
    assert {:error, :invalid_request_id} = Server.chat(server, "valid", request_id: make_ref())
    assert read_ok!(Server.health(server)).status == :idle
    assert {:error, :not_found} = ExAgent.Continuation.get(scoped, id)
    assert {:ok, %{output: "done", request_count: 1}} = Server.chat(server, "valid")

    assert {:ok, %{record: %{"snapshot" => %{"metadata" => %{"group" => "fixture"}}}}} =
             Server.continuation(server, diagnostics: true)

    refute_received :encoded_snapshot_metadata
  end

  test "agent continuation configuration accepts only documented keys and values", %{
    store: store
  } do
    base = [agent: agent(self()), agent_id: "strict", namespace: "server-c7", store: store]

    for config <- [
          Map.put(config(), :lease, 60_000),
          Map.put(config(), :on_writer, fn _ -> :ok end),
          Map.put(config(), :id, "other"),
          Map.put(config(), :rehydrate_tools, :not_a_function),
          Map.update!(config(), :model_codec, &Map.put(&1, :extra, nil))
        ] do
      assert_raise ArgumentError, ~r/^invalid Server option :continuation:/, fn ->
        Server.start_link(Keyword.put(base, :continuation, config))
      end
    end

    for key <- [:dump, :load] do
      config = update_in(config().model_codec, &Map.delete(&1, key))

      assert_raise ArgumentError,
                   "invalid Server option :continuation: :model_codec is missing #{inspect(key)}",
                   fn ->
                     Server.start_link(Keyword.put(base, :continuation, config))
                   end
    end

    assert {:ok, server} = Server.start_link(Keyword.put(base, :continuation, config()))
    GenServer.stop(server)
  end

  test "a confirmed error before writer registration leaves a new conversation idle", %{
    store: store
  } do
    id = "closed-preflight"
    gate = closed_gate()
    :ok = ExAgent.PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(id, "server-c7"))

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: %GatedModel{gate: gate, script: ["accepted"]}),
         agent_id: id,
         namespace: "server-c7",
         store: store,
         pubsub: :local,
         continuation: config()}
      )

    assert {:error,
            %ExAgent.RunError{
              reason: {:model_request_failed, %ExAgent.RequestError{reason: :model_unavailable}},
              partial: %{request_count: 0, tool_calls: 0}
            }} = Server.chat(server, "rejected")

    assert read_ok!(Server.health(server)).status == :idle
    assert_receive {:exagent_event, %Event{type: :run_failed, payload: failed}}
    assert failed.persistence == read_ok!(Server.health(server)).persistence
    assert Server.history(server) == {:ok, []}
    assert {:error, :not_found} = Server.continuation(server)
    :atomics.put(gate, 1, 0)
    assert {:ok, %{output: "accepted", request_count: 1}} = Server.chat(server, "valid")
    assert_receive {:exagent_event, %Event{type: :run_finished, payload: finished}}
    assert finished.persistence == read_ok!(Server.health(server)).persistence
  end

  for backend <- [:ets, :postgres] do
    @tag backend: backend
    if backend == :postgres, do: @tag(:postgres)

    test "a resumed turn with a confirmed fatal tool return releases its C7 claim on #{backend}",
         %{store: ets, backend: backend} do
      store = if backend == :postgres, do: {Store.Postgres, ExAgent.TestRepo}, else: ets
      owner = self()

      tool =
        Tool.new(
          name: "write",
          requires_approval: true,
          call: fn _, _ ->
            send(owner, :invoked)
            {:error, :ash_context_missing}
          end
        )

      call = %Part.ToolCall{tool_name: "write", tool_call_id: "write-1", args: %{}}
      script = [{:tool_calls, [call]}, "next"]
      agent = ExAgent.new(model: %ExAgent.Models.Test{script: script}, tools: [tool])

      id = Run.new_id("settled-error")

      opts = [
        agent: agent,
        agent_id: id,
        namespace: "server-c7",
        store: store,
        continuation: %{config() | durability: Store.capabilities(store).durability}
      ]

      server = start_supervised!({Server, opts})
      assert {:ok, %{status: :paused}} = Server.chat(server, "first")
      assert {:ok, %{record: pending}} = Server.continuation(server, diagnostics: true)

      assert {:ok, %{continuation: ready}} =
               ExAgent.Test.Review.server_decide(server, :approve, decision(pending))

      assert {:error, %{reason: {:tool_execution_failed, "write", :ash_context_missing}}} =
               Server.resume(server, ready)

      assert_received :invoked

      assert {:ok, %{status: :failed, lease_until: nil, effects: effects}} =
               Server.continuation(server)

      assert Enum.any?(effects, &match?(%{kind: :tool, status: :failed, state: :confirmed}, &1))
      assert {:ok, %{status: :idle}} = Server.health(server)
      assert {:ok, []} = Server.history(server)

      :ok = stop_supervised({:exagent_server, id})
      server = start_supervised!({Server, opts})
      assert {:ok, %{output: "next"}} = Server.chat(server, "new turn")
      refute_received :invoked
    end
  end

  test "a continuation Server rejects an approve callback in the caller", %{store: store} do
    reference = %{
      version: 1,
      id: "no-callback",
      record_id: "record",
      revision: 1,
      run_id: "run"
    }

    server =
      start_supervised!(
        {Server,
         agent: agent(self()),
         agent_id: "no-callback",
         namespace: "server-c7",
         store: store,
         continuation: config()}
      )

    for request <- [
          fn -> Server.chat(server, "go", approve: fn _ -> :approve end) end,
          fn -> Server.send_message(server, "go", approve: fn _ -> :approve end) end,
          fn -> Server.resume(server, reference, approve: fn _ -> :approve end) end
        ] do
      assert_raise ArgumentError, ~r/^invalid run option :approve: expected no callback/, request
    end

    assert {:ok, %{status: :idle, pending: 0}} = Server.health(server)
    refute_received {:model, _}
  end

  test "a rejected new turn preserves the completed conversation and its record", %{store: store} do
    gate = :atomics.new(1, [])
    agent = ExAgent.new(model: %GatedModel{gate: gate, script: ["first", "second"]})

    server =
      start_supervised!(
        {Server,
         agent: agent,
         agent_id: "two-turns",
         namespace: "server-c7",
         store: store,
         continuation: config()}
      )

    assert {:ok, first} = Server.chat(server, "begin")
    {:ok, usage} = Server.usage(server)
    reference = read_ok!(Server.health(server)).continuation
    assert {:ok, %{status: :completed} = summary} = Server.continuation(server)
    refute Map.has_key?(summary, :record)

    assert {:ok, %{status: :completed, record: _} = record} =
             Server.continuation(server, diagnostics: true)

    :atomics.put(gate, 1, 1)

    assert {:error,
            %ExAgent.RunError{
              reason: {:model_request_failed, %ExAgent.RequestError{reason: :model_unavailable}}
            }} =
             Server.chat(server, "rejected")

    assert {:ok, %{status: :idle, continuation: ^reference}} = Server.health(server)
    assert Server.history(server) == {:ok, first.messages}
    assert Server.usage(server) == {:ok, usage}
    assert {:ok, ^record} = Server.continuation(server, diagnostics: true)
    :atomics.put(gate, 1, 0)
    assert {:ok, %{output: "second"} = next} = Server.chat(server, "continue")
    assert next.messages == first.messages ++ next.new_messages
  end

  test "Server pauses after atomic ACK, blocks mutations and retains queued work until resume", %{
    store: store
  } do
    owner = self()

    :ok =
      ExAgent.PubSub.subscribe(
        {ExAgent.PubSub.Local, []},
        Event.agent_topic("conversation", "server-c7")
      )

    gate = :atomics.new(1, [])

    server =
      start_supervised!(
        {Server,
         agent: agent(owner, gate),
         agent_id: "conversation",
         namespace: "server-c7",
         store: store,
         continuation: config(),
         pubsub: ExAgent.PubSub.Local}
      )

    opts = [permissions: Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused} = paused} = Server.chat(server, "first", opts)
    assert read_ok!(Server.health(server)).status == :paused
    assert read_ok!(Server.health(server)).persistence.mode == :atomic
    assert_receive {:exagent_event, %Event{type: :run_paused, payload: payload}}
    assert payload.persistence == read_ok!(Server.health(server)).persistence
    assert payload.continuation.record_id == paused.continuation.record_id
    refute_receive {:exagent_event, %Event{type: :run_finished}}
    assert {:error, :continuation_pending} = Server.chat(server, "blocked")
    assert {:error, :continuation_pending} = Server.reset(server)
    assert {:error, :continuation_pending} = Server.set_model(server, %ExAgent.Models.Test{})
    assert {:ok, _} = Server.send_message(server, "queued")
    assert read_ok!(Server.health(server)).pending == 1
    assert_receive {:model, 0}
    refute_receive {:model, 1}
    refute_receive :effect
    assert {:ok, %{status: :pending, record: r}} = Server.continuation(server, diagnostics: true)
    assert {:ok, _} = ExAgent.Test.Review.server_decide(server, :approve, decision(r))

    assert {:ok, %{status: :approved, record: ready}} =
             Server.continuation(server, diagnostics: true)

    assert {:ok, %{status: :paused, continuation: reference}} = Server.health(server)
    assert reference.revision == ready["revision"]
    {:ok, history} = Server.history(server)
    {:ok, usage} = Server.usage(server)

    :atomics.put(gate, 1, 1)

    assert {:error,
            %ExAgent.RunError{
              reason: {:model_request_failed, %ExAgent.RequestError{reason: :model_unavailable}}
            }} = Server.resume(server, reference, opts)

    assert Server.history(server) == {:ok, history}
    assert Server.usage(server) == {:ok, usage}

    assert {:ok, %{status: :blocked, pending: 1, continuation: ^reference}} =
             Server.health(server)

    assert {:ok, %{status: :approved, record: ^ready}} =
             Server.continuation(server, diagnostics: true)

    assert {:error, :continuation_pending} = Server.chat(server, "still waiting")
    :atomics.put(gate, 1, 0)

    assert {:ok, %{status: :succeeded, request_count: 2, tool_calls: 1}} =
             Server.resume(server, reference, opts)

    assert_receive :effect
    assert_receive {:model, 1}
    assert_receive {:model, 2}, 2_000

    assert_receive {:exagent_event, %Event{type: :run_finished, payload: %{output: "queued"}}},
                   2_000

    assert read_ok!(Server.health(server)).status == :idle
    assert read_ok!(Server.usage(server)).input_tokens == 9
    scoped = Store.scoped(store, "server-c7")
    {:ok, record} = Store.load_record(scoped, :agent, "conversation")
    assert record["snapshot"]["usage"]["input_tokens"] == 9
    assert record["execution"]["state"] == "completed"
    refute_receive :effect
  end

  test "Server process restart restores pending data and model without executing IO", %{
    store: store
  } do
    opts = [
      agent: agent(self()),
      agent_id: "conversation",
      namespace: "server-c7",
      store: store,
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)

    {:ok, %{status: :paused}} =
      Server.chat(server, "first", permissions: Permissions.new!(default: :ask))

    assert {:ok, [%{call_ref: reference}]} = ExAgent.Runtime.pending(server)
    assert_receive {:model, 0}
    GenServer.stop(server)
    broken = put_in(config(), [:model_codec, :load], fn _, _ -> exit(:codec_unavailable) end)

    Process.flag(:trap_exit, true)

    assert {:error, {:restore_failed, :model_state_not_restorable}} =
             Server.start_link(Keyword.put(opts, :continuation, broken))

    {:ok, restored} = Server.start_link(opts)
    assert read_ok!(Server.health(restored)).status == :paused
    assert {:ok, %{record: r}} = Server.continuation(restored, diagnostics: true)
    assert {:ok, [%{call_ref: ^reference}]} = ExAgent.Runtime.pending(restored)
    assert {:ok, [%{call_id: "call"}]} = Server.pending(restored)
    refute_receive {:model, _}
    refute_receive :effect

    assert {:ok, %{continuation: approved}} =
             ExAgent.Test.Review.server_decide(restored, :approve, decision(r))

    assert {:ok, %{status: :succeeded}} =
             Server.resume(restored, approved, permissions: Permissions.new!(default: :ask))

    assert_receive :effect
    assert_receive {:model, 1}
    refute_receive {:model, 0}
    assert read_ok!(Server.usage(restored)).input_tokens == 6
    GenServer.stop(restored)
  end

  test "a host notice survives C7 restart and resumes its approval once", %{store: store} do
    opts = [
      agent: agent(self()),
      agent_id: "notice-conversation",
      namespace: "server-c7",
      store: store,
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)
    notice = %Part.JobNotice{job_id: "job_1", status: :succeeded, tool_name: "lookup"}
    run_opts = [permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{status: :paused}} =
             Server.chat(server, notice, [request_id: notice.job_id] ++ run_opts)

    assert_receive {:model, 0}
    GenServer.stop(server)
    {:ok, restored} = Server.start_link(opts)
    {:ok, %{record: r}} = Server.continuation(restored, diagnostics: true)
    assert r["execution"]["request_id"] == notice.job_id

    assert {:ok, %{continuation: approved}} =
             ExAgent.Test.Review.server_decide(restored, :approve, decision(r))

    assert {:ok, %{status: :succeeded, messages: history}} =
             Server.resume(restored, approved, run_opts)

    assert [^notice | _] = ExAgent.Message.parts(history)
    assert_receive :effect
    assert_receive {:model, 1}
    refute_received {:model, 0}
    refute_received :effect
    GenServer.stop(restored)
  end

  test "terminal atomic reset keeps execution evidence and restores empty conversation", %{
    store: store
  } do
    opts = [
      agent: agent(self()),
      agent_id: "reset",
      namespace: "server-c7",
      store: store,
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)
    assert {:ok, %{status: :succeeded}} = Server.chat(server, "first")
    assert_receive :effect
    {:ok, %{record: before}} = Server.continuation(server, diagnostics: true)
    assert :ok = Server.reset(server)
    assert Server.history(server) == {:ok, []}
    assert read_ok!(Server.usage(server)).input_tokens == 0
    {:ok, %{record: after_reset}} = Server.continuation(server, diagnostics: true)
    assert after_reset["record_id"] == before["record_id"]
    assert after_reset["execution"] == before["execution"]
    assert after_reset["revision"] > before["revision"]
    GenServer.stop(server)
    {:ok, restored} = Server.start_link(opts)
    assert Server.history(restored) == {:ok, []}
    assert read_ok!(Server.usage(restored)).input_tokens == 0
    assert {:ok, %{output: "queued"}} = Server.chat(restored, "new conversation")
    refute_receive :effect
    GenServer.stop(restored)
  end

  test "failed reset freezes mutation and retries the identical data command only", %{
    store: {_, table}
  } do
    for mode <- [:before, :after] do
      {:ok, fault} = Agent.start_link(fn -> mode end)
      id = "reset-#{mode}"

      opts = [
        agent: agent(self()),
        agent_id: id,
        namespace: "server-c7",
        store: {ResetFaultStore, {table, fault}},
        continuation: config()
      ]

      {:ok, server} = Server.start_link(opts)
      assert {:ok, _} = Server.chat(server, "first")
      assert_receive :effect
      assert_receive {:model, 0}
      assert_receive {:model, 1}
      {:ok, %{record: original}} = Server.continuation(server, diagnostics: true)
      pending = original["revision"] + 1

      assert {:error, %ExAgent.CheckpointError{result: :ok, revision: ^pending}} =
               Server.reset(server)

      assert %{
               mode: :atomic,
               status: :unconfirmed,
               revision: ^pending,
               error: %{type: :checkpoint, operation: :agent, revision: ^pending}
             } = read_ok!(Server.health(server)).persistence

      assert {:error, :checkpoint_pending} = Server.reset(server)
      assert {:error, :checkpoint_pending} = Server.chat(server, "blocked")
      assert {:error, :checkpoint_pending} = Server.send_message(server, "blocked queue")
      assert {:error, :checkpoint_pending} = Server.set_model(server, %ExAgent.Models.Test{})

      assert {:error, :checkpoint_pending} =
               Server.resume(server, Record.runtime_reference(original, id))

      cancel = [
        record_id: original["record_id"],
        revision: original["revision"],
        operation_id: "blocked-cancel",
        actor: :host,
        authorize: fn _, _, _ -> {:ok, "human"} end
      ]

      assert {:error, :checkpoint_pending} = Server.decide(server, :run, :cancel, cancel)
      {:ok, %{record: inspected}} = Server.continuation(server, diagnostics: true)
      assert inspected["revision"] == original["revision"] + if(mode == :after, do: 1, else: 0)
      assert :ok = Server.checkpoint(server)
      {:ok, %{record: saved}} = Server.continuation(server, diagnostics: true)
      # The pending command applies once, whether or not its first attempt committed.
      assert saved["revision"] == pending
      assert map_size(saved["receipts"]) == map_size(original["receipts"]) + 1
      assert saved["execution"] == original["execution"]
      assert Server.history(server) == {:ok, []}
      assert read_ok!(Server.health(server)).status == :idle

      assert %{status: :confirmed, revision: ^pending, error: nil} =
               read_ok!(Server.health(server)).persistence

      assert :ok = Server.checkpoint(server)
      {:ok, %{record: ^saved}} = Server.continuation(server, diagnostics: true)
      refute_receive :effect
      refute_receive {:model, _}
      GenServer.stop(server)
      Agent.stop(fault)
    end
  end

  test "reset_snapshot rejects active and uncertain records without mutating evidence", %{
    store: store
  } do
    {:ok, server} =
      Server.start_link(
        agent: agent(self()),
        agent_id: "reset-deny",
        namespace: "server-c7",
        store: store,
        continuation: config()
      )

    assert {:ok, %{status: :paused}} =
             Server.chat(server, "first", permissions: Permissions.new!(default: :ask))

    scoped = Store.scoped(store, "server-c7")
    {:ok, %{record: pending}} = Server.continuation(server, diagnostics: true)

    reject = fn record ->
      snapshot =
        ExAgent.Server.Snapshot.new(
          agent_id: "reset-deny",
          history: [],
          usage: Usage.sum([]),
          revision: record["snapshot"]["revision"] + 1
        )

      command = %{
        "record_id" => record["record_id"],
        "operation" => "reset_snapshot",
        "operation_id" => "reject-#{record["revision"]}",
        "actor_id" => "host",
        "payload" => %{"snapshot" => ExAgent.Continuation.Record.snapshot_data(snapshot)}
      }

      assert {:error, :invalid_transition} =
               Store.transition(scoped, :agent, "reset-deny", record["revision"], command)

      assert {:ok, ^record} = Store.load_record(scoped, :agent, "reset-deny")
    end

    reject.(pending)

    assert {:ok, %{record: ready}} =
             ExAgent.Test.Review.server_decide(server, :approve, decision(pending))

    reject.(ready)

    command = fn record, operation, payload ->
      Store.transition(scoped, :agent, "reset-deny", record["revision"], %{
        "record_id" => record["record_id"],
        "operation" => operation,
        "operation_id" => "#{operation}-#{record["revision"]}",
        "actor_id" => "host",
        "payload" => payload
      })
    end

    worker = %{
      "owner_id" => "owner",
      "attempt_id" => "attempt",
      "fence" => ready["execution"]["fence"] + 1
    }

    assert {:ok, %{record: claimed}} =
             command.(ready, "claim", %{
               "owner_id" => "owner",
               "attempt_id" => "attempt",
               "lease_until" => System.system_time(:millisecond) + 60_000
             })

    reject.(claimed)

    assert {:ok, %{record: running}} =
             command.(
               claimed,
               "begin_effect",
               Map.merge(worker, %{
                 "effect_id" => "uncertain-effect",
                 "intent" => %{"kind" => "tool", "call_id" => "external", "payload" => %{}}
               })
             )

    assert {:ok, %{record: uncertain}} = command.(running, "cancel", %{})
    assert uncertain["execution"]["state"] == "uncertain"
    reject.(uncertain)
    assert {:error, :continuation_pending} = Server.reset(server)
    GenServer.stop(server)
  end

  test "pending summaries read the expiration of their persisted execution", %{store: store} do
    for expiry <- [nil, System.system_time(:millisecond) + 60_000] do
      {:ok, server} =
        Server.start_link(
          agent: agent(self()),
          agent_id: "pending-#{inspect(expiry)}",
          namespace: "server-c7",
          store: store,
          continuation: %{config() | expires_at: expiry}
        )

      assert {:ok, %{status: :paused}} =
               Server.chat(server, "hold", permissions: Permissions.new!(default: :ask))

      assert {:ok, %{record: %{"execution" => %{"expires_at" => ^expiry}}}} =
               Server.continuation(server, diagnostics: true)

      assert {:ok, [%{expires_at: ^expiry, args: :redacted}]} = ExAgent.Runtime.pending(server)
      GenServer.stop(server)
    end
  end

  def mask_args(:args, args) when is_map(args), do: :masked

  test "a denial resumes without the effect and then drains the queue", %{store: store} do
    id = "server-deny"
    :ok = ExAgent.PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(id, "server-c7"))

    {:ok, server} =
      Server.start_link(
        agent: agent(self()),
        agent_id: id,
        namespace: "server-c7",
        store: store,
        continuation: config(),
        pubsub: ExAgent.PubSub.Local
      )

    opts = [permissions: Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused}} = Server.chat(server, "first", opts)
    assert_receive {:model, 0}
    assert {:ok, _} = Server.send_message(server, "queued")
    assert {:ok, [request]} = Server.pending(server)

    assert {:ok, [%{args: :redacted, decisions: decisions} = item]} =
             ExAgent.Runtime.pending(server)

    assert decisions == request.decisions

    # The observation reference correlates with the event and survives reads.
    assert item.id == request.id
    assert item.call_ref == request.call_ref
    assert item.call_ref != request.call_id
    reference = item.call_ref
    assert is_binary(item.operation_id) and item.operation_id != request.operation_id
    assert {:ok, [%{call_ref: ^reference}]} = ExAgent.Runtime.pending(server)

    assert_receive {:exagent_event,
                    %Event{
                      type: :approval_requested,
                      payload: %{pending: [%{call_ref: ^reference}]}
                    }}

    assert {:ok, [%{args: :redaction_failed}]} =
             ExAgent.Runtime.pending(server, content: {:redact, {Map, :fetch!, []}})

    assert {:ok, [%{args: :masked}]} =
             ExAgent.Runtime.pending(server, content: {:redact, {__MODULE__, :mask_args, []}})

    message = "Not on this account."
    never = fn _, _, _ -> flunk("a stale request reached authorization") end

    for stale <- [%{request | id: "other"}, %{request | namespace: "elsewhere"}] do
      assert {:error, :stale_request} =
               Server.decide(server, stale, :approve, actor: :host, authorize: never)
    end

    assert {:ok, %{status: :approved, pending: 0, continuation: reference} = reply} =
             Server.decide(
               server,
               %{request | call_ref: "caller-supplied"},
               {:deny, message: message},
               actor: :host,
               authorize: fn :host, :deny, _ -> {:ok, "human"} end
             )

    refute Map.has_key?(reply, :record)
    assert {:ok, %{status: :paused, continuation: ^reference}} = Server.health(server)

    assert_receive {:exagent_event, %Event{type: :approval_decided, payload: payload}}
    assert payload.action == :deny and payload.approval_id == request.approval_id
    assert payload.call_ref == item.call_ref and payload.tool == "effect"
    refute inspect(payload) =~ message

    assert {:ok, %{status: :succeeded, output: "done"}} = Server.resume(server, reference, opts)
    refute_receive :effect
    assert_receive {:model, 1}
    assert_receive {:model, 2}, 2_000

    assert [%Part.ToolReturn{status: :denied, content: ^message}] =
             for(
               %Part.ToolReturn{} = p <- ExAgent.Message.parts(read_ok!(Server.history(server))),
               do: p
             )

    assert_receive {:exagent_event, %Event{type: :run_finished, payload: %{output: "queued"}}},
                   2_000

    assert read_ok!(Server.health(server)).status == :idle
    GenServer.stop(server)
  end

  test "cancellation keeps queued work blocked until explicit terminal reset", %{
    store: store
  } do
    for action <- [:cancel] do
      id = "terminal-#{action}"

      :ok =
        ExAgent.PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(id, "server-c7"))

      opts = [
        agent: agent(self()),
        agent_id: id,
        namespace: "server-c7",
        store: store,
        continuation: config(),
        pubsub: ExAgent.PubSub.Local
      ]

      {:ok, server} = Server.start_link(opts)

      assert {:ok, %{status: :paused}} =
               Server.chat(server, "first", permissions: Permissions.new!(default: :ask))

      assert_receive {:model, 0}
      assert {:ok, _} = Server.send_message(server, "queued")
      {:ok, %{record: pending}} = Server.continuation(server, diagnostics: true)

      options =
        decision(pending)
        |> Keyword.put(:operation_id, Atom.to_string(action))
        |> Keyword.put(:authorize, fn :host, ^action, _ -> {:ok, "human"} end)

      assert {:ok, %{record: terminal}} =
               ExAgent.Test.Review.server_decide(server, action, options)

      assert terminal["execution"]["state"] == "cancelled"

      assert read_ok!(Server.health(server)).status == :reset_required
      assert read_ok!(Server.health(server)).pending == 1
      assert {:error, :continuation_pending} = Server.chat(server, "bypass")
      refute_receive {:model, 1}
      refute_receive :effect
      assert :ok = Server.reset(server)
      assert_receive {:model, 1}, 1_000

      assert_receive {:exagent_event,
                      %Event{type: :run_finished, agent_id: ^id, payload: %{output: "done"}}},
                     1_000

      assert read_ok!(Server.health(server)).pending == 0
      assert read_ok!(Server.health(server)).status == :idle
      refute_receive :effect
      GenServer.stop(server)
    end
  end

  test "restart derives reset-required from cancelled persisted history", %{store: store} do
    opts = [
      agent: agent(self()),
      agent_id: "terminal-restart",
      namespace: "server-c7",
      store: store,
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)

    assert {:ok, %{status: :paused}} =
             Server.chat(server, "first", permissions: Permissions.new!(default: :ask))

    assert_receive {:model, 0}
    {:ok, %{record: pending}} = Server.continuation(server, diagnostics: true)

    options =
      decision(pending)
      |> Keyword.put(:operation_id, "cancel")
      |> Keyword.put(:authorize, fn :host, :cancel, _ -> {:ok, "human"} end)

    assert {:ok, _} = ExAgent.Test.Review.server_decide(server, :cancel, options)
    GenServer.stop(server)
    {:ok, restored} = Server.start_link(opts)
    assert read_ok!(Server.health(restored)).status == :reset_required
    assert {:error, :continuation_pending} = Server.chat(restored, "bypass")
    refute_receive {:model, _}
    assert :ok = Server.reset(restored)
    assert {:ok, %{output: "done"}} = Server.chat(restored, "explicit next run")
    refute_receive :effect
    GenServer.stop(restored)
  end

  test "reset checks the complete retry token at J exact and J minus one before Store", %{
    store: {_, table}
  } do
    owner = self()
    {:ok, fault} = Agent.start_link(fn -> {:measure, :before, owner} end)

    opts = [
      agent: agent(owner),
      agent_id: "reset-cap",
      namespace: "server-c7",
      store: {ResetFaultStore, {table, fault}},
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)
    {:ok, _} = Server.chat(server, "go")
    assert {:error, %ExAgent.CheckpointError{}} = Server.reset(server)
    assert_receive {:reset_token_bytes, bytes}
    GenServer.stop(server)
    Agent.update(fault, fn _ -> {:measure, :ok, owner} end)

    {:ok, small} =
      Server.start_link(
        Keyword.put(opts, :continuation, Map.put(config(), :max_checkpoint_bytes, bytes - 1))
      )

    assert {:error,
            {:retention_limit_exceeded, %{boundary: :checkpoint, bytes: ^bytes, limit: limit}}} =
             Server.reset(small)

    assert limit == bytes - 1
    refute_receive {:reset_token_bytes, _}
    GenServer.stop(small)

    {:ok, exact} =
      Server.start_link(
        Keyword.put(opts, :continuation, Map.put(config(), :max_checkpoint_bytes, bytes))
      )

    assert :ok = Server.reset(exact)
    assert_receive {:reset_token_bytes, ^bytes}
    GenServer.stop(exact)
    Agent.stop(fault)
  end

  test "terminal reset respects encoded record and receipt caps without discarding evidence", %{
    store: store
  } do
    alias ExAgent.Continuation.{Record, Transition}

    {:ok, server} =
      Server.start_link(
        agent: agent(self()),
        agent_id: "reset-record-cap",
        namespace: "server-c7",
        store: store,
        continuation: config()
      )

    {:ok, _} = Server.chat(server, "go")
    :ok = Server.reset(server)
    {:ok, %{record: base}} = Server.continuation(server, diagnostics: true)
    GenServer.stop(server)
    key = {"server-c7", :agent, "reset-record-cap"}
    now = System.system_time(:millisecond)

    command = %{
      "record_id" => base["record_id"],
      "operation" => "reset_snapshot",
      "operation_id" => "reset-cap",
      "actor_id" => "host",
      "payload" => %{"snapshot" => Map.update!(base["snapshot"], "revision", &(&1 + 1))}
    }

    base = put_in(base, ["execution", "progress", "capacity_padding"], "")
    {:ok, %{record: projected}} = Transition.apply(base, key, base["revision"], command, now)
    gap = Record.max_bytes() - byte_size(Jason.encode!(projected))

    exact =
      put_in(base, ["execution", "progress", "capacity_padding"], String.duplicate("x", gap))

    assert :ok = Record.validate(exact, key)
    assert {:ok, %{record: full}} = Transition.apply(exact, key, exact["revision"], command, now)
    assert byte_size(Jason.encode!(full)) == Record.max_bytes()
    assert full["execution"] == exact["execution"]

    too_large =
      put_in(exact, ["execution", "progress", "capacity_padding"], String.duplicate("x", gap + 1))

    assert :ok = Record.validate(too_large, key)

    assert {:error, :record_limit} =
             Transition.apply(too_large, key, too_large["revision"], command, now)

    receipt = base["receipts"] |> Map.values() |> hd()
    filled = %{base | "revision" => 1023, "receipts" => Map.new(1..1023, &{"r#{&1}", receipt})}
    assert :ok = Record.validate(filled, key)
    assert {:ok, %{record: last}} = Transition.apply(filled, key, 1023, command, now)
    assert map_size(last["receipts"]) == 1024
    assert last["execution"] == filled["execution"]
    assert {:ok, %{replayed: true}} = Transition.apply(last, key, 1023, command, now)

    assert {:error, :receipt_limit} =
             Transition.apply(last, key, 1024, Map.put(command, "operation_id", "another"), now)
  end

  test "abort of a paused turn keeps accepted history and admits the next turn", %{store: store} do
    namespace = "server-c7"
    id = "abort-pending"
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    {:ok, server} =
      Server.start_link(
        agent: guarded_agent(self()),
        agent_id: id,
        namespace: namespace,
        store: store,
        pubsub: :local,
        continuation: config()
      )

    assert {:ok, %{output: "accepted", messages: history}} = Server.chat(server, "previous")

    {:ok, %{status: :paused}} =
      Server.chat(server, "cancel this", permissions: Permissions.new!(default: :ask))

    assert {:ok, %{record: paused}} = Server.continuation(server, diagnostics: true)
    run = paused["execution"]["run_id"]
    assert {:error, :run_not_active} = Server.abort_run(server, "different-run")
    assert {:ok, %{record: ^paused}} = Server.continuation(server, diagnostics: true)

    assert :ok = Server.abort_run(server, run)

    assert {:ok, %{status: :cancelled, record: cancelled}} =
             Server.continuation(server, diagnostics: true)

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run,
                      payload: %{status: :cancelled}
                    }}

    assert cancelled["snapshot"]["revision"] == paused["snapshot"]["revision"] + 1
    assert cancelled["execution"]["effects"] == paused["execution"]["effects"]
    assert {:ok, ^history} = Server.history(server)

    assert {:ok, %{status: :idle, items: ["previous", "accepted"]}} =
             Server.history_page(server, projection: :chat)

    assert {:error, :run_not_active} = Server.abort_run(server, run)
    assert :ok = Server.abort(server)
    assert {:ok, %{record: ^cancelled}} = Server.continuation(server, diagnostics: true)

    assert {:ok, %{run_id: next}} = Server.send_message(server, "next")
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^next}}, 2_000

    assert {:ok, %{status: :idle, items: ["previous", "accepted", "next", "done"]}} =
             Server.history_page(server, projection: :chat)

    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    refute_received :effect
    GenServer.stop(server)
  end

  test "the paused cancellation precedes the start of already queued work", %{store: store} do
    namespace = "server-c7"
    id = "cancel-paused-with-queue"
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    server =
      start_supervised!(
        {Server,
         agent: agent(self()),
         agent_id: id,
         namespace: namespace,
         store: store,
         pubsub: :local,
         continuation: config()}
      )

    assert {:ok, %{status: :paused, run_id: run}} =
             Server.chat(server, "first", permissions: Permissions.new!(default: :ask))

    assert {:ok, %{run_id: next}} = Server.send_message(server, "already queued")
    assert :ok = Server.abort(server)
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^next}}, 2_000

    assert {:ok, %{items: events}} = Server.events_since(server, nil)

    assert %Event{seq: cancelled} =
             Enum.find(events, &(&1.type == :server_request_cancelled and &1.run_id == run))

    assert %Event{seq: started} =
             Enum.find(events, &(&1.type == :run_started and &1.run_id == next))

    assert cancelled < started
    refute_received :effect
  end

  for backend <- [:ets, :inline, :segmented] do
    if backend != :ets, do: @tag(:postgres)
    @backend backend
    test "a delayed approval cannot resume a newer turn (#{backend})", ctx do
      namespace = Run.new_id("server-resume-ref")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      owner = self()

      control =
        start_supervised!(%{
          id: :claim_control,
          start: {Agent, :start_link, [fn -> %{owner: owner, block: nil, capture: true} end]}
        })

      agent = agent(owner)
      pair = Enum.take(agent.model.script, 2)
      agent = %{agent | model: %{agent.model | script: pair ++ pair}}

      opts = [
        agent: agent,
        agent_id: "reviews",
        namespace: namespace,
        store: {DeferredCommitStore, {store, control}},
        continuation: %{config() | durability: durability}
      ]

      server = start_supervised!({Server, opts})
      scope = Store.scoped(opts[:store], namespace)

      direct_options = [
        continuation: Map.merge(opts[:continuation], %{store: scope, id: "reviews"})
      ]

      approve = fn prompt ->
        assert {:ok, %{status: :paused, run_id: run, continuation: paused}} =
                 Server.chat(server, prompt, permissions: Permissions.new!(default: :ask))

        assert {:error, {:continuation_not_ready, :pending}} = Server.resume(server, paused)

        assert {:error, %{reason: {:continuation_not_ready, :pending}}} =
                 ExAgent.resume(agent, paused, direct_options)

        assert_receive {:model, 0}
        assert {:ok, [request]} = Server.pending(server)

        assert {:ok, %{status: :approved, continuation: %{run_id: ^run} = reference}} =
                 Server.decide(server, request, :approve,
                   actor: :host,
                   authorize: fn :host, :approve, _ -> {:ok, "human"} end
                 )

        assert {:error, :continuation_conflict} = Server.resume(server, paused)

        assert {:error, %{reason: :continuation_conflict}} =
                 ExAgent.resume(agent, paused, direct_options)

        reference
      end

      a = approve.("review A")

      assert {:ok, %{run_id: run, output: "done"}} =
               Server.resume(server, Map.delete(a, :attempt_id))

      assert run == a.run_id
      assert_received :effect
      assert_received {:model, 1}

      b = approve.("review B")
      assert a.record_id == b.record_id
      assert a.run_id != b.run_id
      assert b.revision > a.revision

      assert {:ok, %{status: :approved, continuation: ^b} = current} = Server.continuation(server)
      assert {:ok, events} = Server.events_since(server, nil)

      for stale <- [
            a,
            %{b | run_id: a.run_id},
            %{b | revision: a.revision},
            %{b | record_id: "different-lifetime"},
            %{b | id: "different-conversation"},
            %{b | version: 2},
            Map.delete(b, :run_id),
            Map.take(b, [:id, :record_id, :revision]),
            Map.put(b, :extra, true)
          ] do
        assert {:error, :continuation_conflict} = Server.resume(server, stale)

        assert {:error, %{reason: :continuation_conflict}} =
                 ExAgent.resume(agent, stale, direct_options)
      end

      assert [error: %{reason: :continuation_conflict}] =
               agent
               |> ExAgent.resume_stream(Map.take(b, [:id, :record_id, :revision]), direct_options)
               |> Enum.to_list()

      assert {:ok, ^current} = Server.continuation(server)
      assert {:ok, ^events} = Server.events_since(server, nil)

      # The Store checks the original run even with the right lifetime and revision.
      wrong_run =
        Checkpoint.runtime_command(b.record_id, "claim", %{
          "owner_id" => "wrong-run-owner",
          "attempt_id" => "wrong-run-attempt",
          "lease_until" => System.system_time(:millisecond) + 60_000,
          "run_id" => a.run_id
        })

      assert {:error, :continuation_conflict} =
               Store.transition(
                 Store.scoped(store, namespace),
                 :agent,
                 b.id,
                 b.revision,
                 wrong_run
               )

      assert {:ok, ^current} = Server.continuation(server)
      refute_received :effect
      refute_received {:model, 1}

      Agent.update(control, &%{&1 | block: "claim"})
      caller = Task.async(fn -> Server.resume(server, b) end)
      assert_receive {:deferred_commit, "claim", external, _}, 2_000
      on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
      %{record_id: lifetime, revision: revision, run_id: run_b} = b

      assert_receive {:deferred_command, ^revision,
                      %{"record_id" => ^lifetime, "payload" => %{"run_id" => ^run_b}}},
                     2_000

      assert {:error, :busy} = Server.resume(server, b)
      assert {:error, :continuation_conflict} = Server.resume(server, a)

      send(external, :commit)
      assert {:ok, %{run_id: ^run_b, output: "done"}} = Task.await(caller)
      assert_received :effect
      assert_received {:model, 1}
      refute_received :effect
    end

    if backend != :ets, do: @tag(:postgres)
    @backend backend
    test "Fallback rejects an incomplete nested leaf codec before the first write (#{backend})",
         ctx do
      namespace = Run.new_id("fallback-leaf-codec")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      store = Store.scoped(store, namespace)
      cfg = Map.merge(config(), %{store: store, id: "fallback", durability: durability})
      agent = agent(self())
      leaf = %ExAgent.Models.Test{label: "secondary"}
      fallback = ExAgent.Models.Fallback.new(models: [leaf])
      group = ExAgent.Models.Fallback.new(models: [agent.model, fallback])
      agent = %{agent | model: group}
      codec = cfg.model_codec
      options = [permissions: Permissions.new!(default: :ask)]

      for invalid <- [Map.delete(codec, :load), %{codec | load: fn _ -> :error end}] do
        bad_codec =
          ExAgent.Models.Fallback.codec(fn
            %{label: "secondary"} -> invalid
            _ -> codec
          end)

        assert {:error, %{reason: {:model_state_not_persistable, ExAgent.Models.Test}}} =
                 ExAgent.run(
                   agent,
                   "review",
                   [continuation: %{cfg | model_codec: bad_codec}] ++ options
                 )

        assert {:error, :not_found} = Continuation.get(store, cfg.id)
        refute_received {:model, _}
        refute_received :effect
      end

      cfg = %{cfg | model_codec: ExAgent.Models.Fallback.codec(codec)}

      assert {:ok, %{status: :paused}} =
               ExAgent.run(agent, "review", [continuation: cfg] ++ options)

      assert {:ok, [pending]} = Continuation.pending(store, cfg.id)

      assert {:ok, %{continuation: ref}} =
               Continuation.decide(store, pending, :approve,
                 actor: :host,
                 authorize: fn _, _, _ -> {:ok, "human"} end
               )

      assert {:ok, %{output: "done"}} = ExAgent.resume(agent, ref, continuation: cfg)
      assert_received :effect
      refute_received :effect
    end

    if backend != :ets, do: @tag(:postgres)
    @backend backend
    test "a targeted paused cancellation never adopts a newer C7 revision (#{backend})", ctx do
      namespace = Run.new_id("server-abort-cas")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      scope = Store.scoped(store, namespace)
      request = "paused-request"
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic("first", namespace))

      opts = [
        agent: guarded_agent(self()),
        agent_id: "first",
        namespace: namespace,
        store: store,
        pubsub: :local,
        continuation: %{config() | durability: durability}
      ]

      stale = start_supervised!({Server, opts}, id: :stale)
      assert {:ok, %{output: "accepted", messages: history}} = Server.chat(stale, "previous")

      assert {:ok, %{run_id: run, status: :paused}} =
               Server.chat(stale, "first",
                 request_id: request,
                 permissions: Permissions.new!(default: :ask)
               )

      assert {:ok, %{record: paused}} = Server.continuation(stale, diagnostics: true)
      current = start_supervised!({Server, opts}, id: :current)
      assert {:ok, %{status: :paused}} = Server.health(current)

      assert {:ok, %{record: ready, status: :approved, continuation: reference}} =
               ExAgent.Test.Review.server_decide(current, :approve, decision(paused))

      assert {:error, :continuation_abort_conflict} = Server.abort_run(stale, run)
      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}

      assert {:ok, %{record: ^ready} = server_details} =
               Server.continuation(current, diagnostics: true)

      assert {:ok, store_details} = Continuation.get(scope, "first")

      # Even at the exact revision, a different run cannot match the reducer.
      wrong_target = %{
        "record_id" => ready["record_id"],
        "operation" => "cancel",
        "operation_id" => "wrong-target",
        "actor_id" => "test",
        "payload" => %{"run_id" => "different-run"}
      }

      assert {:error, :invalid_transition} =
               Store.transition(
                 scope,
                 :agent,
                 "first",
                 ready["revision"],
                 wrong_target
               )

      key = Server.new_admission_key()
      submit = fn pid -> Server.send_message(pid, "queued", idempotency_key: key) end
      assert {:ok, %{run_id: queued}} = submit.(current)
      assert :ok = Server.abort_run(current, queued)
      assert {:ok, %{status: :paused, pending: 0, pending_bytes: 0}} = Server.health(current)

      assert {:ok, %{run_id: ^queued, status: :cancelled_before_start}} =
               receipt =
               Server.receipt(current, key)

      assert :ok = Server.attach(current, self(), delivery: :demand)
      assert_received {:exagent_events_ready, ^current, notice}
      assert {:ok, %{event_cursor: before_cancel}} = Server.history_page(current)
      assert :ok = Server.ack_events(current, notice, before_cancel)

      assert :ok = Server.abort_run(current, run)

      revision = ready["revision"] + 1

      assert_received {:exagent_event,
                       %Event{
                         source: :server,
                         type: :server_request_cancelled,
                         run_id: ^run,
                         root_run_id: ^run,
                         parent_run_id: nil,
                         request_id: ^request,
                         namespace: ^namespace,
                         payload: %{
                           status: :cancelled,
                           persistence: %{mode: :atomic, status: :confirmed, revision: ^revision}
                         }
                       } = cancelled}

      assert_received {:exagent_events_ready, ^current, cancel_notice}

      assert {:ok, %{items: [^cancelled], cursor: cursor}} =
               Server.events_since(current, before_cancel, notice: cancel_notice)

      assert :ok = Server.ack_events(current, cancel_notice, cursor)

      assert {:ok, %{run_id: ^run, revision: ^revision, status: :cancelled}} =
               Server.continuation(current)

      restored = start_supervised!({Server, opts}, id: :restored)
      assert {:ok, %{status: :idle}} = Server.health(restored)
      assert {:ok, ^history} = Server.history(restored)

      assert {:ok, %{items: ["previous", "accepted"]}} =
               Server.history_page(restored, projection: :chat)

      assert Server.receipt(restored, key) == receipt
      assert submit.(restored) == receipt
      assert {:error, :run_not_active} = Server.abort_run(restored, run)
      refute_received {:model, 1}
      refute_received :effect

      assert %{continuation: ^reference} = server_details
      assert store_details == Map.delete(server_details, :record)
      assert {:ok, %{output: "done"}} = Server.chat(restored, "next without reset")
    end

    if backend != :ets, do: @tag(:postgres)

    test "abort of a resumed turn before tool admission retires it and drains the queue (#{backend})",
         ctx do
      namespace = Run.new_id("server-abort-resumed")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      armed = :atomics.new(1, [])

      agent = %{
        guarded_agent(self())
        | capabilities: [%HoldApprovedTool{owner: self(), armed: armed}]
      }

      request = "resumed-request"
      id = "resumed"
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

      opts = [
        agent: agent,
        agent_id: id,
        namespace: namespace,
        store: store,
        pubsub: :local,
        continuation: %{config() | durability: durability}
      ]

      server = start_supervised!({Server, opts}, id: :owner)
      assert {:ok, %{output: "accepted"}} = Server.chat(server, "previous")
      %{run_id: run} = reference = approve_turn(server, request)

      :atomics.put(armed, 1, 1)
      caller = Task.async(fn -> Server.resume(server, reference) end)
      assert_receive {:before_approved_tool, _}, 2_000

      assert {:ok, %{revision: claimed, status: :claimed, effects: [%{kind: :model}]}} =
               Server.continuation(server)

      assert {:ok, %{run_id: next}} = Server.send_message(server, "queued")
      assert :ok = Server.abort_run(server, run)
      assert {:error, %ExAgent.RunError{reason: :cancelled}} = Task.await(caller)

      assert_receive {:exagent_event,
                      %Event{type: :server_request_cancelled, run_id: ^run} = event}

      assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^next} = started}, 2_000
      assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^next}}, 2_000

      assert event.request_id == request
      assert event.root_run_id == run
      assert event.payload.status == :cancelled

      assert %{run_id: ^run, usage_status: :complete, request_count: 1, cost_status: :unknown} =
               event.payload.partial

      refute Map.has_key?(event.payload.partial, :status)
      assert %{mode: :atomic, status: :confirmed, revision: revision} = event.payload.persistence
      assert revision == claimed + 1
      assert event.seq < started.seq

      assert {:ok, %{items: events}} = Server.events_since(server, nil)

      assert [^event] =
               Enum.filter(events, &(&1.type == :server_request_cancelled and &1.run_id == run))

      assert {:error, :run_not_active} = Server.abort_run(server, run)
      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
      refute_received :effect

      restored = start_supervised!({Server, opts}, id: :restored)

      for pid <- [server, restored] do
        assert {:ok, %{status: :idle, items: ["previous", "accepted", "queued", "done"]}} =
                 Server.history_page(pid, projection: :chat)
      end
    end

    if backend != :ets, do: @tag(:postgres)

    test "abort after the resumed tool starts leaves its intent for reconciliation (#{backend})",
         ctx do
      namespace = Run.new_id("server-abort-resumed-effect")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      owner = self()
      base = guarded_agent(owner)
      [tool] = base.tools
      id = "resumed"
      request = "resumed-effect-request"
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

      tool = %{
        tool
        | call: fn _, _ ->
            send(owner, {:effect_started, self()})
            receive do: (:finish_effect -> "saved")
          end
      }

      opts = [
        agent: %{base | tools: [tool]},
        agent_id: id,
        namespace: namespace,
        store: store,
        pubsub: :local,
        continuation: %{config() | durability: durability}
      ]

      server = start_supervised!({Server, opts}, id: :owner)
      assert {:ok, %{output: "accepted", messages: history}} = Server.chat(server, "previous")
      %{run_id: run} = reference = approve_turn(server, request)
      caller = Task.async(fn -> Server.resume(server, reference) end)
      assert_receive {:effect_started, effect}, 2_000
      monitor = Process.monitor(effect)

      assert :ok = Server.abort_run(server, run)
      assert {:error, %ExAgent.RunError{reason: :cancelled}} = Task.await(caller)
      assert_receive {:DOWN, ^monitor, :process, ^effect, _}, 2_000

      assert_receive {:exagent_event,
                      %Event{type: :server_request_cancelled, run_id: ^run} = event}

      assert event.payload.status == :uncertain
      assert {:ok, %{status: :blocked}} = Server.health(server)
      assert {:error, :continuation_conflict} = Server.resume(server, reference)

      assert {:ok,
              %{record_id: record_id, revision: revision, status: :uncertain, effects: effects}} =
               Server.continuation(server)

      assert event.payload.persistence.revision == revision
      assert %{effect_id: effect_id, state: :uncertain} = Enum.find(effects, &(&1.kind == :tool))

      assert {:ok, %{status: :cancelled}} =
               Continuation.reconcile(
                 Store.scoped(store, namespace),
                 id,
                 effect_id,
                 %{"status" => "succeeded", "data" => "verified external outcome"},
                 record_id: record_id,
                 revision: revision,
                 operation_id: "reconcile-resumed-tool",
                 actor: :host,
                 authorize: fn :host, :reconcile, _ -> {:ok, "operator"} end
               )

      restored = start_supervised!({Server, opts}, id: :restored)
      assert {:ok, %{status: :idle}} = Server.health(restored)
      assert {:ok, ^history} = Server.history(restored)
      assert {:error, :continuation_conflict} = Server.resume(restored, reference)
      assert {:ok, %{output: "done"}} = Server.chat(restored, "new turn")
      refute_received {:effect_started, _}
    end

    if backend != :ets, do: @tag(:postgres)

    test "cancelling a paused external deferral reports uncertainty (#{backend})", ctx do
      namespace = Run.new_id("server-abort-deferral")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      agent = deferring_agent(self())
      [tool] = agent.tools
      id = "external"
      request = "external-request"
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

      server =
        start_supervised!(
          {Server,
           agent: agent,
           agent_id: id,
           namespace: namespace,
           store: store,
           pubsub: :local,
           continuation: %{config() | durability: durability}}
        )

      assert {:ok,
              %{
                status: :paused,
                run_id: run,
                continuation: %{revision: paused_revision} = reference
              }} =
               Server.chat(server, "first", request_id: request)

      assert_received :effect
      assert :ok = Server.abort_run(server, run)
      revision = paused_revision + 1

      assert_received {:exagent_event,
                       %Event{
                         type: :server_request_cancelled,
                         run_id: ^run,
                         request_id: ^request,
                         payload: %{
                           status: :uncertain,
                           persistence: %{mode: :atomic, status: :confirmed, revision: ^revision}
                         }
                       } = event}

      assert %{payload: %{status: :uncertain}} = Event.strip_content(event)
      assert {:ok, %{status: :blocked}} = Server.health(server)

      assert {:ok, %{status: :uncertain, pending: 1, continuation: nil}} =
               Server.continuation(server)

      assert {:error, :continuation_conflict} = Server.resume(server, reference)
      assert {:ok, [%Continuation.DeferredCall{run_id: ^run} = call]} = Server.pending(server)

      supply = [
        tool: tool,
        actor: :host,
        authorize: fn :host, :supply_result, _ -> {:ok, "operator"} end
      ]

      assert {:ok, %{status: :cancelled, revision: closed, pending: 0, continuation: nil}} =
               Server.supply_result(server, call, {:succeeded, "external result"}, supply)

      assert_received {:exagent_event,
                       %Event{type: :deferred_result_supplied, run_id: ^run} = supplied}

      assert_received {:exagent_event,
                       %Event{
                         type: :server_request_cancelled,
                         source: :server,
                         run_id: ^run,
                         root_run_id: ^run,
                         request_id: ^request,
                         payload: %{
                           status: :cancelled,
                           persistence: %{mode: :atomic, status: :confirmed, revision: ^closed}
                         }
                       } = confirmed}

      assert supplied.seq < confirmed.seq

      assert {:ok, %{replayed: true, revision: ^closed}} =
               Server.supply_result(server, call, {:succeeded, "external result"}, supply)

      assert {:ok, %{items: events}} = Server.events_since(server, nil)

      assert [^event, ^confirmed] =
               Enum.filter(events, &(&1.type == :server_request_cancelled and &1.run_id == run))

      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}

      assert {:error, :continuation_conflict} = Server.resume(server, reference)
      refute_received {:model, 1}
      refute_received :effect

      assert {:ok, %{status: :idle}} = Server.health(server)
      assert {:ok, %{effects: effects}} = Server.continuation(server)

      assert Enum.any?(
               effects,
               &match?(%{kind: :tool, status: :succeeded, state: :confirmed}, &1)
             )

      assert {:ok, %{output: "done"}} = Server.chat(server, "next after reconciliation")
    end
  end

  test "resumed cancellation fences a late claim and publishes only when its lost ACK is recovered",
       %{store: {_, table}} do
    owner = self()

    control =
      start_supervised!(%{
        id: :control,
        start: {Agent, :start_link, [fn -> %{owner: owner, block: nil} end]}
      })

    namespace = Run.new_id("server-abort-resume-claim")
    id = "late-claim"
    request = "resume-claim-request"
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    server =
      start_supervised!(
        {Server,
         agent: guarded_agent(owner),
         agent_id: id,
         namespace: namespace,
         store: {DeferredCommitStore, {table, control}},
         pubsub: :local,
         continuation: config()}
      )

    assert {:ok, %{output: "accepted", messages: history}} = Server.chat(server, "previous")
    %{run_id: run} = reference = approve_turn(server, request)
    Agent.update(control, &%{&1 | block: "claim"})
    resuming = Task.async(fn -> Server.resume(server, reference) end)
    assert_receive {:deferred_commit, "claim", claim, _}, 2_000
    on_exit(fn -> if Process.alive?(claim), do: Process.exit(claim, :kill) end)

    Agent.update(control, &%{&1 | block: "cancel"})
    aborting = Task.async(fn -> Server.abort_run(server, run) end)
    assert_receive {:deferred_commit, "cancel", cancel, ^server}, 2_000
    on_exit(fn -> if Process.alive?(cancel), do: Process.exit(cancel, :kill) end)
    send(cancel, :lose_ack)
    assert_receive {:committed_without_ack, "cancel", {:ok, %{record: record}}}, 2_000
    assert {:error, %ExAgent.CheckpointError{}} = Task.await(aborting)
    assert {:error, %ExAgent.RunError{reason: :cancelled}} = Task.await(resuming)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}

    send(claim, :commit)
    assert_receive {:deferred_result, "claim", {:error, :conflict}}, 2_000
    assert :ok = Server.checkpoint(server)

    revision = record["revision"]

    assert_received {:exagent_event,
                     %Event{
                       type: :server_request_cancelled,
                       run_id: ^run,
                       request_id: ^request,
                       payload: %{
                         status: :cancelled,
                         partial: %{run_id: ^run, usage_status: :complete, request_count: 1},
                         persistence: %{revision: ^revision}
                       }
                     }}

    assert {:ok, ^history} = Server.history(server)
    assert {:ok, %{status: :idle}} = Server.health(server)
    assert :ok = Server.checkpoint(server)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    refute_received :effect
  end

  test "aborting a losing resumer leaves the other owner's live claim intact", %{
    store: {_, table}
  } do
    owner = self()

    control =
      start_supervised!(%{
        id: :control,
        start: {Agent, :start_link, [fn -> %{owner: owner, block: nil} end]}
      })

    namespace = Run.new_id("server-abort-foreign-claim")
    id = "foreign-claim"
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))
    armed = :atomics.new(1, [])
    agent = %{agent(owner) | capabilities: [%HoldApprovedTool{owner: owner, armed: armed}]}

    opts = [
      agent: agent,
      agent_id: id,
      namespace: namespace,
      store: {DeferredCommitStore, {table, control}},
      pubsub: :local,
      continuation: config()
    ]

    loser = start_supervised!({Server, opts}, id: :loser)
    %{run_id: run} = reference = approve_turn(loser, "competing-resume")
    winner = start_supervised!({Server, opts}, id: :winner)
    :atomics.put(armed, 1, 1)
    Agent.update(control, &%{&1 | block: "claim"})
    losing = Task.async(fn -> Server.resume(loser, reference) end)
    assert_receive {:deferred_commit, "claim", claim, _}, 2_000
    on_exit(fn -> if Process.alive?(claim), do: Process.exit(claim, :kill) end)

    winning = Task.async(fn -> Server.resume(winner, reference) end)
    assert_receive {:before_approved_tool, worker}, 2_000
    assert {:ok, %{status: :claimed, revision: revision}} = Server.continuation(winner)
    assert {:error, :continuation_abort_conflict} = Server.abort_run(loser, run)
    assert {:error, %ExAgent.RunError{reason: :cancelled}} = Task.await(losing)
    assert {:ok, %{status: :claimed, revision: ^revision}} = Server.continuation(winner)

    send(claim, :commit)
    assert_receive {:deferred_result, "claim", {:error, :conflict}}, 2_000
    send(worker, :release_tool)
    assert {:ok, %{output: "done"}} = Task.await(winning)
    assert_received :effect
    refute_received :effect
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
  end

  test "a targeted paused cancellation retries only its exact checkpoint after a lost ACK",
       %{store: {_, table}} do
    owner = self()
    {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: "cancel"} end)
    store = {DeferredCommitStore, {table, control}}
    id = "pause-lost-ack"
    namespace = "server-c7"
    request = "lost-ack-request"
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    server =
      start_supervised!(
        {Server,
         agent: agent(owner),
         agent_id: id,
         namespace: namespace,
         store: store,
         pubsub: :local,
         continuation: config()}
      )

    assert {:ok, %{status: :paused, run_id: run, continuation: %{revision: revision}}} =
             Server.chat(server, "first",
               request_id: request,
               permissions: Permissions.new!(default: :ask)
             )

    caller = Task.async(fn -> Server.abort_run(server, run) end)
    assert_receive {:deferred_commit, "cancel", commit, ^server}, 2_000
    on_exit(fn -> if Process.alive?(commit), do: Process.exit(commit, :kill) end)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    send(commit, :lose_ack)

    assert_receive {:committed_without_ack, "cancel", {:ok, %{record: cancelled}}}, 2_000
    assert {:error, %ExAgent.CheckpointError{reason: :ack_lost}} = Task.await(caller)

    assert {:ok, %{status: :blocked, persistence: %{status: :unconfirmed}}} =
             Server.health(server)

    assert {:error, :checkpoint_pending} = Server.abort_run(server, run)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}

    # Replay returns the current record alongside the original cancellation receipt.
    operator =
      start_supervised!(
        {Server,
         agent: agent(owner),
         agent_id: id,
         namespace: namespace,
         store: {Store.ETS, table},
         continuation: config()},
        id: :operator
      )

    assert :ok = Server.reset(operator)
    cancelled_revision = revision + 1
    reset_revision = revision + 2
    assert :ok = Server.checkpoint(server)

    assert_received {:exagent_event,
                     %Event{
                       type: :server_request_cancelled,
                       run_id: ^run,
                       root_run_id: ^run,
                       request_id: ^request,
                       payload: %{
                         status: :cancelled,
                         persistence: %{
                           mode: :atomic,
                           status: :confirmed,
                           revision: ^cancelled_revision
                         }
                       }
                     }}

    assert {:ok, %{revision: ^reset_revision, status: :cancelled}} = Server.continuation(server)

    assert {:ok, %{status: :idle, persistence: %{revision: ^reset_revision}}} =
             Server.health(server)

    assert cancelled["revision"] == cancelled_revision
    assert :ok = Server.checkpoint(server)
    assert {:error, :run_not_active} = Server.abort_run(server, run)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    refute_received :effect
  end

  defp abort_store(:ets, _, store), do: {store, :ephemeral}
  defp abort_store(:inline, _, _), do: {{Store.Postgres, ExAgent.TestRepo}, :durable}

  defp abort_store(:segmented, namespace, _) do
    repo = ExAgent.TestRepo
    table = String.replace(namespace, "-", "_")
    :ok = Store.Postgres.migrate(repo, table)

    for stmt <- Store.Postgres.migration_sql(:up, version: 3, table: table),
        do: repo.query!(stmt, [], log: false)

    on_exit(fn ->
      for version <- [4, 2, 1],
          stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: repo.query!(stmt, [], log: false)
    end)

    {{Store.Postgres, {repo, table: table, segments: true}}, :durable}
  end

  for backend <- [:ets, :inline, :segmented] do
    @backend backend
    if backend != :ets, do: @tag(:postgres)

    test "aborting an active model request drops its turn and advances the queue (#{backend})",
         ctx do
      namespace = Run.new_id("server-abort-model")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      id = "abort-model"
      owner = self()
      request = "model-in-flight"

      model = %ExAgent.Models.Test{
        script: [
          "accepted",
          fn messages, _ ->
            if Enum.any?(
                 ExAgent.Message.parts(messages),
                 &match?(%Part.User{content: "discard"}, &1)
               ) do
              send(owner, {:model_in_flight, self()})
              receive do: (:release_model -> "late result")
            else
              send(owner, {:next_model, self(), messages})
              receive do: (:release_next -> "next result")
            end
          end
        ]
      }

      opts = [
        agent: ExAgent.new(model: model),
        agent_id: id,
        namespace: namespace,
        store: store,
        pubsub: :local,
        continuation: %{config() | durability: durability}
      ]

      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))
      server = start_supervised!({Server, opts}, id: :owner)
      assert {:ok, %{output: "accepted", messages: history}} = Server.chat(server, "previous")
      assert {:ok, %{run_id: run}} = Server.send_message(server, "discard", request_id: request)
      assert_receive {:model_in_flight, worker}, 2_000
      monitor = Process.monitor(worker)

      assert {:ok, %{status: :executing, effects: [%{kind: :model, state: :running}]}} =
               Server.continuation(server)

      assert {:ok, %{run_id: next}} = Server.send_message(server, "queued")
      assert :ok = Server.abort_run(server, run)
      assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 2_000

      assert_receive {:exagent_event,
                      %Event{
                        type: :server_request_cancelled,
                        run_id: ^run,
                        root_run_id: ^run,
                        request_id: ^request,
                        payload: %{
                          status: :cancelled,
                          partial: %{
                            request_count: 1,
                            cost_status: :unknown,
                            cost_cents: nil,
                            usage_status: :unknown
                          },
                          persistence: %{mode: :atomic, status: :confirmed}
                        }
                      } = cancelled}

      refute Map.has_key?(cancelled.payload.partial, :status)
      assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^next} = started}, 2_000
      assert cancelled.seq < started.seq
      assert_receive {:next_model, next_worker, messages}, 2_000
      assert Enum.take(messages, length(history)) == history

      refute Enum.any?(
               ExAgent.Message.parts(messages),
               &match?(%Part.User{content: "discard"}, &1)
             )

      send(next_worker, :release_next)
      assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^next}}, 2_000

      assert {:error, :run_not_active} = Server.abort_run(server, run)
      assert {:ok, %{status: :idle}} = Server.health(server)
      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
      refute_received {:exagent_event, %Event{type: :run_finished, run_id: ^run}}

      restored = start_supervised!({Server, opts}, id: :restored)

      for pid <- [server, restored] do
        assert {:ok, %{items: ["previous", "accepted", "queued", "next result"]}} =
                 Server.history_page(pid, projection: :chat)
      end

      scoped = Store.scoped(store, namespace)
      assert {:ok, %{record: record}} = Continuation.get(scoped, id, diagnostics: true)

      assert Enum.any?(record["receipts"], fn {_, r} ->
               r["run_id"] == run and r["operation"] == "cancel" and r["state"] == "cancelled"
             end)
    end

    if backend != :ets, do: @tag(:postgres)

    test "a live Server publishes an externally cancelled claim (#{backend})", ctx do
      namespace = Run.new_id("server-abort-external")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      assert_external_cancellation(store, namespace, durability, :model_reply)
    end

    for lease <- [:open, :expired] do
      if backend != :ets, do: @tag(:postgres)

      test "a replacement cancels the stored turn by ID with lease #{lease} (#{backend})",
           ctx do
        namespace = Run.new_id("server-abort-restored")
        {store, durability} = abort_store(@backend, namespace, ctx.store)
        assert_abort_restored_turn(store, namespace, durability, unquote(lease))
      end
    end

    if backend != :ets, do: @tag(:postgres)

    test "confirmed cancellation preserves the same frame accounting after owner replacement (#{backend})",
         ctx do
      namespace = Run.new_id("server-cancellation-accounting")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      original = cancel_after_report(store, namespace, durability, :original)
      restored = cancel_after_report(store, namespace, durability, :restored)

      fields = [
        :run_step,
        :request_count,
        :tool_calls,
        :usage_status,
        :cost_status,
        :cost_cents,
        :usage
      ]

      assert Map.take(restored, fields) == Map.take(original, fields)
      assert restored.request_count == 2
      assert restored.tool_calls == 1
      assert restored.run_step == 2
      assert is_binary(restored.model_request_id)
      assert restored.usage_status == :partial
      assert restored.cost_status == :unknown
      assert restored[:cost_cents] == nil
      assert restored.usage["input_tokens"] == 3
      assert restored.usage["output_tokens"] == 0
      assert restored.usage["accounting"]["availability"]["output"] == "partial"
      assert restored.usage["accounting"]["cost"]["subtotal_cents"] == 7
    end

    if backend != :ets, do: @tag(:postgres)

    test "abort during the initial effect preserves uncertainty and cleans the owned tool (#{backend})",
         ctx do
      namespace = Run.new_id("server-abort-effect")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      assert_abort_during_effect(store, namespace, durability)
    end

    if backend != :ets, do: @tag(:postgres)

    test "a confirmed finish stays observable when abort arrives before its ACK (#{backend})",
         ctx do
      namespace = Run.new_id("server-abort-after-finish")
      {store, durability} = abort_store(@backend, namespace, ctx.store)
      id = "finished"
      owner = self()
      control = start_supervised!({Agent, fn -> %{owner: owner, block: "finish"} end})
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

      server =
        start_supervised!(
          {Server,
           agent: ExAgent.new(model: %ExAgent.Models.Test{script: ["committed", "next"]}),
           agent_id: id,
           namespace: namespace,
           pubsub: :local,
           store: {DeferredCommitStore, {store, control}},
           continuation: %{config() | durability: durability}}
        )

      assert {:ok, %{run_id: run}} = Server.send_message(server, "first")
      assert_receive {:deferred_commit, "finish", finish, _}, 2_000
      on_exit(fn -> if Process.alive?(finish), do: Process.exit(finish, :kill) end)
      assert {:ok, %{run_id: next}} = Server.send_message(server, "second")
      send(finish, :commit_without_ack)

      assert_receive {:committed_without_ack, "finish",
                      {:ok, %{receipt: %{"revision" => revision, "state" => "completed"}}}},
                     2_000

      assert {:error, :run_not_active} = Server.abort_run(server, run)
      send(finish, :release_ack)

      assert_receive {:exagent_event,
                      %Event{
                        type: :run_finished,
                        run_id: ^run,
                        payload: %{output: "committed", persistence: %{revision: ^revision}}
                      }},
                     2_000

      assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^next}}, 2_000

      assert {:ok, %{items: ["first", "committed", "second", "next"]}} =
               Server.history_page(server, projection: :chat)

      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
      refute_received {:exagent_event, %Event{type: :run_failed, run_id: ^run}}
      refute_received {:exagent_event, %Event{type: :run_finished, run_id: ^run}}
    end

    for order <- [:before, :after] do
      if backend != :ets, do: @tag(:postgres)

      test "model outcome CAS #{order} the active cancellation (#{backend})", ctx do
        namespace = Run.new_id("server-late-model")
        {store, durability} = abort_store(@backend, namespace, ctx.store)
        assert_abort_model_outcome(store, namespace, durability, unquote(order))
      end
    end
  end

  test "a lost lease observes external cancellation while the model is still held", %{
    store: store
  } do
    namespace = Run.new_id("server-abort-lost-lease")
    assert_external_cancellation(store, namespace, :ephemeral, :lease_renewal)
  end

  defp cancel_after_report(store, namespace, durability, owner_mode) do
    id = Atom.to_string(owner_mode)
    caller = self()
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    usage = Usage.with_cost(%Usage{input_tokens: 3, output_tokens: 0}, 7, "req_llm")
    call = %Part.ToolCall{tool_name: "observe", tool_call_id: "first", args: %{}}
    tool = Tool.new(name: "observe", call: fn _, _ -> "observed" end)

    model = %ExAgent.Models.Test{
      script: [
        ExAgent.Message.new_response([call], finish_reason: :tool_calls, usage: usage),
        fn ->
          send(caller, {:waiting_for_response, self()})
          receive do: (:finish_response -> "late")
        end
      ]
    }

    opts = [
      agent: ExAgent.new(model: model, tools: [tool]),
      agent_id: id,
      namespace: namespace,
      store: store,
      pubsub: :local,
      continuation: %{config() | durability: durability}
    ]

    server = start_supervised!({Server, opts}, id: {id, :owner}, restart: :temporary)
    assert {:ok, %{run_id: run}} = Server.send_message(server, "go", request_id: id)
    assert_receive {:waiting_for_response, _}, 2_000

    server =
      if owner_mode == :restored do
        owner_ref = Process.monitor(server)
        writer_ref = Process.monitor(:sys.get_state(server).current.writer)
        Process.exit(server, :kill)
        assert_receive {:DOWN, ^owner_ref, :process, ^server, :killed}, 2_000
        assert_receive {:DOWN, ^writer_ref, :process, _, _}, 2_000
        replacement = start_supervised!({Server, opts}, id: {id, :replacement})
        assert {:ok, [%{status: :blocked, run_id: ^run}]} = Server.turns(replacement)
        replacement
      else
        server
      end

    assert :ok = Server.abort_run(server, run)

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run,
                      request_id: ^id,
                      payload: %{status: :cancelled, persistence: %{status: :confirmed}}
                    } = event},
                   2_000

    assert {:error, :run_not_active} = Server.abort_run(server, run)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    Event.strip_content(event).payload.partial
  end

  defp assert_abort_restored_turn(store, namespace, durability, lease) do
    id = "restored-cancellation"
    observer = self()
    request_id = "original-request"
    key = Server.new_admission_key()
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    model = %ExAgent.Models.Test{
      script: [
        "accepted",
        fn messages, _ ->
          if Enum.any?(
               ExAgent.Message.parts(messages),
               &match?(%Part.User{content: "interrupted"}, &1)
             ) do
            send(observer, :model_in_flight)
            receive do: (:answer -> "lost result")
          else
            "successor"
          end
        end
      ]
    }

    cfg = %{
      config()
      | durability: durability,
        lease_ms: if(lease == :open, do: 10_000, else: 800)
    }

    opts = [
      agent: ExAgent.new(model: model),
      agent_id: id,
      namespace: namespace,
      store: store,
      pubsub: :local,
      continuation: cfg
    ]

    server = start_supervised!({Server, opts}, id: :first, restart: :temporary)
    assert {:ok, %{messages: accepted}} = Server.chat(server, "previous")
    turn_opts = [idempotency_key: key, request_id: request_id]
    assert {:ok, %{run_id: run} = receipt} = Server.send_message(server, "interrupted", turn_opts)
    assert_receive :model_in_flight, 2_000
    monitor = Process.monitor(server)
    writer = :sys.get_state(server).current.writer
    writer_monitor = Process.monitor(writer)
    Process.exit(server, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^server, :killed}, 2_000
    assert_receive {:DOWN, ^writer_monitor, :process, ^writer, _}, 2_000

    restored = start_supervised!({Server, opts}, id: :replacement)
    assert {:ok, %{status: :blocked}} = Server.health(restored)

    assert {:ok, [%{run_id: ^run, request_id: ^request_id, status: :blocked, admission_key: nil}]} =
             Server.turns(restored)

    assert {:ok, ^receipt} = Server.receipt(restored, key)
    assert {:ok, ^receipt} = Server.send_message(restored, "interrupted", turn_opts)
    new_key = Server.new_admission_key()

    assert {:error, :continuation_pending} =
             Server.send_message(restored, "new message", idempotency_key: new_key)

    assert {:error, :not_found} = Server.receipt(restored, new_key)
    assert {:ok, %{pending: 0}} = Server.health(restored)
    assert {:error, :run_not_active} = Server.abort_run(restored, "another-run")

    assert {:ok, %{status: :executing, record: %{"execution" => %{"lease_until" => horizon}}}} =
             Server.continuation(restored, diagnostics: true)

    if lease == :expired,
      do: Process.sleep(max(0, horizon - System.system_time(:millisecond) + 20)),
      else: assert(System.system_time(:millisecond) < horizon)

    assert :ok = Server.abort_run(restored, run)

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run,
                      request_id: ^request_id,
                      payload: %{status: :cancelled, persistence: %{status: :confirmed}}
                    }},
                   2_000

    assert {:error, :run_not_active} = Server.abort_run(restored, run)
    assert {:ok, []} = Server.turns(restored)
    assert {:ok, ^accepted} = Server.history(restored)
    assert {:ok, %{output: "successor"}} = Server.chat(restored, "new message")
    refute_received :model_in_flight
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    refute_received {:exagent_event, %Event{type: :server_request_queued, run_id: ^run}}
  end

  defp assert_external_cancellation(store, namespace, durability, observation) do
    id = "external-cancellation"
    owner = self()
    request = "operator-cancelled"
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    model = %ExAgent.Models.Test{
      script: [
        fn messages, _ ->
          if Enum.any?(ExAgent.Message.parts(messages), &match?(%Part.User{content: "first"}, &1)) do
            send(owner, {:model_in_flight, self()})
            receive do: (:release_model -> "discarded")
          else
            "next"
          end
        end
      ]
    }

    cfg = %{config() | durability: durability}
    cfg = if observation == :lease_renewal, do: %{cfg | lease_ms: 1_200}, else: cfg

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: model),
         agent_id: id,
         namespace: namespace,
         store: store,
         pubsub: :local,
         continuation: cfg}
      )

    assert {:ok, %{run_id: run}} = Server.send_message(server, "first", request_id: request)
    assert_receive {:model_in_flight, worker}, 2_000
    monitor = Process.monitor(worker)
    assert {:ok, %{run_id: next}} = Server.send_message(server, "second")

    assert {:ok, %{status: :executing, revision: revision, record_id: lifetime}} =
             Server.continuation(server)

    scoped = Store.scoped(store, namespace)

    opts = [
      record_id: lifetime,
      revision: revision,
      actor: :host,
      authorize: fn :host, :cancel, _ -> {:ok, "operator"} end,
      operation_id: "cancel-live"
    ]

    assert {:ok, %{status: :cancelled, revision: cancelled_revision}} =
             Continuation.decide(scoped, id, :cancel, opts)

    if observation == :model_reply, do: send(worker, :release_model)

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run,
                      request_id: ^request,
                      payload: %{
                        status: :cancelled,
                        partial: %{request_count: 1, cost_status: :unknown},
                        persistence: %{status: :confirmed, revision: ^cancelled_revision}
                      }
                    } = cancelled},
                   2_000

    assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 2_000
    assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^next} = started}, 2_000
    assert cancelled.seq < started.seq
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^next}}, 2_000
    assert {:ok, %{status: :idle}} = Server.health(server)
    assert {:ok, %{items: ["second", "next"]}} = Server.history_page(server, projection: :chat)
    refute_received {:exagent_event, %Event{type: :run_failed, run_id: ^run}}
    refute_received {:exagent_event, %Event{type: :run_finished, run_id: ^run}}
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
  end

  defp assert_abort_model_outcome(store, namespace, durability, order) do
    owner = self()
    control = start_supervised!({Agent, fn -> %{owner: owner, block: nil} end})
    id = "late-model"
    store = {DeferredCommitStore, {store, control}}
    scoped = Store.scoped(store, namespace)

    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: %ExAgent.Models.Test{script: ["accepted", "late response"]}),
         agent_id: id,
         namespace: namespace,
         store: store,
         pubsub: :local,
         continuation: %{config() | durability: durability}}
      )

    assert {:ok, %{messages: history}} = Server.chat(server, "earlier")
    Agent.update(control, &%{&1 | block: "outcome"})
    assert {:ok, %{run_id: run}} = Server.send_message(server, "discard")
    assert_receive {:deferred_commit, "outcome", outcome, _}, 2_000
    on_exit(fn -> if Process.alive?(outcome), do: Process.exit(outcome, :kill) end)

    case order do
      :before ->
        send(outcome, :commit_without_ack)
        assert_receive {:committed_without_ack, "outcome", {:ok, _}}, 2_000

      :after ->
        :ok
    end

    assert {:ok, %{record: opening, effects: [%{kind: :model} = effect]}} =
             Continuation.get(scoped, id, diagnostics: true)

    assert effect.state == if(order == :before, do: :confirmed, else: :running)
    assert :ok = Server.abort_run(server, run)

    assert_received {:exagent_event,
                     %Event{
                       type: :server_request_cancelled,
                       run_id: ^run,
                       payload: %{status: :cancelled, persistence: %{revision: revision}}
                     }}

    case order do
      :before ->
        send(outcome, :release_ack)
        assert_receive {:deferred_ack, "outcome"}, 2_000

      :after ->
        send(outcome, :commit)
        assert_receive {:deferred_result, "outcome", {:error, :conflict}}, 2_000
    end

    assert {:ok, %{status: :cancelled, revision: ^revision, record: record, effects: effects}} =
             Continuation.get(scoped, id, diagnostics: true)

    assert record["execution"]["effects"] === opening["execution"]["effects"]
    assert effects == [%{effect | state: if(order == :before, do: :confirmed, else: :uncertain)}]
    assert Usage.estimated_cost(Usage.from_map!(record["snapshot"]["usage"])) == nil
    assert {:ok, ^history} = Server.history(server)
    assert {:ok, %{status: :idle}} = Server.health(server)
    assert :ok = Server.reset(server)
    assert {:ok, %{status: :cancelled, effects: ^effects}} = Continuation.get(scoped, id)
    refute_received {:exagent_event, %Event{type: :run_finished, run_id: ^run}}
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
  end

  for action <- [:decide, :abort_run, :abort] do
    test "#{action} closes a recovered agent model intent", %{store: store} do
      assert_cancel_recovered_model(store, unquote(action))
    end
  end

  defp assert_cancel_recovered_model(store, action) do
    namespace = Run.new_id("server-recovered-model")
    id = "recovered-model"
    owner = self()
    scoped = Store.scoped(store, namespace)

    model = %ExAgent.Models.Test{
      script: [
        "accepted",
        fn _, _ ->
          send(owner, :request_in_flight)
          receive do: (:release -> "unconfirmed")
        end
      ]
    }

    agent = ExAgent.new(model: model)
    cfg = Map.merge(config(), %{store: scoped, id: id, lease_ms: 500})
    assert {:ok, %{messages: history}} = ExAgent.run(agent, "earlier", continuation: cfg)
    {:ok, %{record: earlier}} = Continuation.get(scoped, id, diagnostics: true)

    {pid, monitor} =
      spawn_monitor(fn ->
        agent = %{agent | model: %{model | index: 1}}
        ExAgent.run(agent, "discard", message_history: history, continuation: cfg)
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive :request_in_flight, 2_000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 2_000

    assert {:ok, %{status: :executing, record: running}} =
             Continuation.get(scoped, id, diagnostics: true)

    Process.sleep(
      max(running["execution"]["lease_until"] - System.system_time(:millisecond) + 10, 0)
    )

    opts = [
      record_id: running["record_id"],
      revision: running["revision"],
      operation_id: "recover",
      actor: :host,
      authorize: fn :host, operation, _ when operation in [:recover, :cancel] ->
        {:ok, "operator"}
      end
    ]

    assert {:ok, %{status: :uncertain, revision: revision}} =
             Continuation.recover(scoped, id, opts)

    opts = Keyword.merge(opts, operation_id: "cancel", revision: revision)

    if action == :decide do
      assert {:ok, %{status: :cancelled, continuation: nil}} =
               Continuation.decide(scoped, id, :cancel, opts)

      assert {:ok, %{status: :cancelled, replayed: true}} =
               Continuation.decide(scoped, id, :cancel, opts)
    else
      run_id = running["execution"]["run_id"]
      request_id = running["execution"]["request_id"]
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

      server =
        start_supervised!(
          {Server,
           agent: agent,
           agent_id: id,
           namespace: namespace,
           store: store,
           pubsub: :local,
           continuation: config()}
        )

      assert {:ok, %{status: :blocked}} = Server.health(server)

      reply =
        if action == :abort_run, do: Server.abort_run(server, run_id), else: Server.abort(server)

      assert :ok = reply
      assert {:ok, %{status: :idle}} = Server.health(server)
      assert {:ok, ^history} = Server.history(server)

      assert_received {:exagent_event,
                       %Event{
                         type: :server_request_cancelled,
                         run_id: ^run_id,
                         request_id: ^request_id,
                         payload: %{status: :cancelled}
                       }}

      assert {:error, :run_not_active} = Server.abort_run(server, run_id)
      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run_id}}
    end

    assert {:ok, %{record: cancelled, effects: [%{kind: :model, state: :uncertain}]}} =
             Continuation.get(scoped, id, diagnostics: true)

    assert cancelled["snapshot"]["message_history"] === earlier["snapshot"]["message_history"]
    assert cancelled["execution"]["effects"] === running["execution"]["effects"]
  end

  defp assert_abort_during_effect(store, namespace, durability) do
    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic("abort-effect", namespace))
    owner = self()
    base = agent(owner)
    [tool] = base.tools

    tool = %{
      tool
      | call: fn _, _ ->
          send(owner, {:effect_in_flight, self()})

          receive do
            :release_effect -> {:ok, "done"}
          end
        end
    }

    {:ok, server} =
      Server.start_link(
        agent: %{base | tools: [tool]},
        agent_id: "abort-effect",
        namespace: namespace,
        pubsub: :local,
        store: store,
        continuation: %{config() | durability: durability}
      )

    caller = Task.async(fn -> Server.chat(server, "go") end)
    assert_receive {:effect_in_flight, effect}, 1_000
    monitor = Process.monitor(effect)
    assert {:ok, %{current: %{run_id: run}}} = ExAgent.Runtime.info(server)
    assert {:ok, %{run_id: next}} = Server.send_message(server, "queued")
    assert :ok = Server.abort_run(server, run)

    assert {:error, %ExAgent.RunError{reason: :cancelled, partial: %{run_id: ^run}}} =
             reply = Task.await(caller)

    assert_receive {:DOWN, ^monitor, :process, ^effect, _}, 1_000

    assert {:ok, %{status: :uncertain, effects: effects, record: record}} =
             Server.continuation(server, diagnostics: true)

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run,
                      payload:
                        %{
                          status: :uncertain,
                          partial:
                            %{
                              run_id: ^run,
                              request_count: 1,
                              usage_status: :partial,
                              cost_status: :unknown,
                              cost_cents: nil
                            } = partial
                        } = cancelled
                    } = event}

    refute Map.has_key?(partial, :status)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    assert %{version: 2, payload: %{status: :uncertain}} = Event.strip_content(event)

    evaluator = Eval.evaluator("active_cancel", &(&1.result.status == :cancelled))

    queue =
      start_supervised!(
        {Online, scope: namespace, evaluator: evaluator, version: "1", sample_rate: 1.0}
      )

    handle = Online.handle(queue)

    assert {:error, :unconfirmed_terminal} = Online.offer(handle, {:server, reply})
    assert {:error, :unconfirmed_terminal} = Online.offer(handle, {:server, event})

    assert cancelled.persistence == read_ok!(Server.health(server)).persistence
    assert cancelled.persistence.revision == record["revision"]
    assert Enum.any?(record["execution"]["effects"], fn {_, e} -> e["state"] == "running" end)
    assert {:error, :continuation_pending} = Server.reset(server)
    assert read_ok!(Server.health(server)).status == :blocked
    refute_received {:exagent_event, %Event{type: :run_started, run_id: ^next}}

    [%{kind: :tool, effect_id: uncertain}] = Enum.filter(effects, &(&1.state == :uncertain))
    scoped = Store.scoped(store, namespace)

    opts = [
      record_id: record["record_id"],
      revision: record["revision"],
      actor: :host,
      authorize: fn :host, operation, _ when operation in [:cancel, :reconcile] ->
        {:ok, "operator"}
      end,
      operation_id: "reconcile-tool"
    ]

    assert {:error, :invalid_transition} =
             Continuation.decide(scoped, "abort-effect", :cancel, opts)

    assert {:ok, %{status: :cancelled, revision: settled}} =
             Continuation.reconcile(
               scoped,
               "abort-effect",
               uncertain,
               %{"status" => "succeeded", "data" => "verified"},
               opts
             )

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run,
                      payload: %{status: :cancelled, persistence: %{revision: ^settled}}
                    } = event},
                   2_000

    assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^next} = started}, 2_000
    assert event.seq < started.seq
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
    GenServer.stop(server)
  end

  test "abort before initial record dispatch kills the writer instead of allowing a late create",
       %{store: {_, table}} do
    base = agent(self())

    bound = %{
      base
      | model: %ExAgent.ContinuationBindingModel{
          script: base.model.script,
          binding: %{"mode" => "none"}
        }
    }

    fail_dump = start_supervised!({Agent, fn -> false end})
    cfg = config()

    codec = %{
      cfg.model_codec
      | dump: fn model ->
          if Agent.get_and_update(fail_dump, fn flag -> {flag, false} end),
            do: throw(:codec_failed)

          cfg.model_codec.dump.(model)
        end
    }

    {:ok, server} =
      Server.start_link(
        agent: bound,
        agent_id: "abort-create",
        namespace: "server-c7",
        store: {BlockingCreateStore, {table, self()}},
        continuation: %{cfg | model_codec: codec}
      )

    caller = Task.async(fn -> Server.chat(server, "go") end)
    assert_receive {:creating_record, writer}, 1_000
    on_exit(fn -> if Process.alive?(writer), do: Process.exit(writer, :kill) end)
    monitor = Process.monitor(writer)
    Agent.update(fail_dump, fn _ -> true end)
    assert {:error, :model_state_not_persistable} = Server.abort(server)
    assert {:error, :not_found} = Server.continuation(server)
    assert :ok = Server.abort(server)
    assert {:error, %ExAgent.RunError{reason: :cancelled}} = Task.await(caller)
    assert_receive {:DOWN, ^monitor, :process, ^writer, _}, 1_000

    assert {:ok, %{status: :cancelled, record: cancelled}} =
             Server.continuation(server, diagnostics: true)

    assert cancelled["execution"]["effects"] == %{}
    assert cancelled["execution"]["progress"]["runtime"]["abort_frame_version"] == 2
    assert cancelled["execution"]["progress"]["runtime"]["model_binding"] == %{"mode" => "none"}
    scoped = Store.scoped({Store.ETS, table}, "server-c7")
    cfg = Map.merge(config(), %{store: scoped, id: "abort-create"})

    assert {:error, :continuation_model_binding_changed} =
             ExAgent.Continuation.Frame.model_from_record(
               %{bound.model | binding: nil},
               cancelled,
               cfg
             )

    assert {:ok, _} = ExAgent.Continuation.Frame.model_from_record(bound.model, cancelled, cfg)

    for fail <- [
          fn -> raise "codec failed" end,
          fn -> throw(:codec_failed) end,
          fn -> exit(:codec_failed) end,
          fn -> :unexpected end,
          fn -> {:error, :a, :b} end
        ] do
      invalid = %{cfg | model_codec: %{dump: fn _ -> fail.() end, load: fn _, _ -> fail.() end}}
      assert {:error, :model_state_not_persistable} = Frame.dump_model(bound.model, invalid)

      assert {:error, :model_state_not_restorable} =
               Frame.model_from_record(bound.model, cancelled, invalid)
    end

    bad_data = %{cfg | model_codec: %{dump: fn _ -> {:ok, self()} end}}
    assert Frame.dump_model(bound.model, bad_data) == ExAgent.Tool.JSON.normalize(self())

    refusal =
      put_in(cfg, [:model_codec, :load], fn _, _ ->
        send(self(), :loaded)
        {:error, :private_reason}
      end)

    assert {:error, :model_state_not_restorable} =
             Frame.model_from_record(bound.model, cancelled, refusal)

    assert_received :loaded
    invalid = put_in(cancelled, ["execution", "progress", "runtime", "run_id"], nil)
    assert {:error, :invalid_abort_frame} = Frame.model_from_record(bound.model, invalid, refusal)
    refute_received :loaded
    assert read_ok!(Server.health(server)).status == :idle
    refute_receive {:model, _}
    refute_receive :effect
    GenServer.stop(server)
  end

  for operation <- ["create", "start"] do
    @deferred_operation operation
    test "abort cancels #{@deferred_operation} that committed before its ACK reached the writer",
         %{store: {_, table}} do
      operation = @deferred_operation
      owner = self()
      {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: nil} end)

      opts = [
        agent: agent(owner),
        agent_id: "inverse-#{operation}",
        namespace: "server-c7",
        store: {DeferredCommitStore, {table, control}},
        continuation: config()
      ]

      {:ok, server} = Server.start_link(opts)

      if operation == "start" do
        {:ok, _} = Server.chat(server, "first")
        assert_receive {:model, 0}
        assert_receive {:model, 1}
        assert_receive :effect
      end

      Agent.update(control, &%{&1 | block: operation})
      caller = Task.async(fn -> Server.chat(server, "abort before ack") end)
      assert_receive {:deferred_commit, ^operation, external, writer}, 1_000
      on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
      monitor = Process.monitor(writer)
      send(external, :commit_without_ack)
      assert_receive {:committed_without_ack, ^operation, {:ok, _}}, 1_000
      assert :ok = Server.abort(server)
      assert {:error, %ExAgent.RunError{partial: %{run_id: run_id}}} = Task.await(caller)
      assert_receive {:DOWN, ^monitor, :process, ^writer, _}, 1_000

      assert {:ok, %{status: :cancelled, record: record}} =
               Server.continuation(server, diagnostics: true)

      assert record["execution"]["run_id"] == run_id
      assert record["execution"]["effects"] == %{}
      send(external, :release_ack)
      assert_receive {:deferred_ack, ^operation}
      assert {:ok, %{record: ^record}} = Server.continuation(server, diagnostics: true)
      refute_receive {:model, _}
      refute_receive :effect
      GenServer.stop(server)
      {:ok, restarted} = Server.start_link(opts)
      assert read_ok!(Server.health(restarted)).status == :idle
      assert {:ok, _} = Server.chat(restarted, "new explicit run")
      GenServer.stop(restarted)
      Agent.stop(control)
    end

    test "abort fences an already-dispatched #{operation} whose Store commit arrives later", %{
      store: {_, table}
    } do
      operation = @deferred_operation
      owner = self()
      {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: nil} end)
      id = "deferred-#{operation}"
      :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, "server-c7"))

      opts = [
        agent: agent(owner),
        agent_id: id,
        namespace: "server-c7",
        pubsub: :local,
        store: {DeferredCommitStore, {table, control}},
        continuation: config()
      ]

      {:ok, server} = Server.start_link(opts)

      previous =
        if operation == "start" do
          assert {:ok, _} = Server.chat(server, "first completed")
          assert_receive {:model, 0}
          assert_receive {:model, 1}
          assert_receive :effect
          {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)
          record
        end

      Agent.update(control, &%{&1 | block: operation})
      caller = Task.async(fn -> Server.chat(server, "must be aborted") end)
      assert_receive {:deferred_commit, ^operation, external, writer}, 1_000
      on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
      monitor = Process.monitor(writer)
      assert :ok = Server.abort(server)

      assert {:error, %ExAgent.RunError{reason: :cancelled, partial: %{run_id: aborted_id}}} =
               Task.await(caller)

      assert_receive {:DOWN, ^monitor, :process, ^writer, _}, 1_000
      assert Process.alive?(external)
      send(external, :commit)
      assert_receive {:deferred_result, ^operation, result}, 1_000
      assert {:error, reason} = result
      assert reason in [:conflict, :record_mismatch]
      assert {:ok, %{record: fenced}} = Server.continuation(server, diagnostics: true)
      revision = fenced["revision"]

      assert_received {:exagent_event,
                       %Event{
                         type: :server_request_cancelled,
                         run_id: ^aborted_id,
                         payload: %{
                           status: :cancelled,
                           partial: %{run_id: ^aborted_id, usage_status: :partial},
                           persistence: %{mode: :atomic, status: :confirmed, revision: ^revision}
                         }
                       }}

      if previous do
        assert fenced["snapshot"] == previous["snapshot"]
        assert fenced["execution"]["effects"] == previous["execution"]["effects"]
        assert fenced["execution"]["progress"]["admission_fence"]["run_id"] == aborted_id
      else
        assert fenced["execution"]["run_id"] == aborted_id
        assert fenced["execution"]["state"] == "cancelled"
        assert fenced["execution"]["effects"] == %{}
      end

      refute_receive {:model, _}
      refute_receive :effect
      GenServer.stop(server)
      {:ok, restarted} = Server.start_link(opts)
      assert read_ok!(Server.health(restarted)).status == :idle
      assert {:ok, %{status: :succeeded}} = Server.chat(restarted, "new explicit run")
      GenServer.stop(restarted)
      Agent.stop(control)
    end
  end

  test "abrupt Server death while Store holds an ACK leaves inspectable data and never auto-resumes",
       %{store: {_, table}} do
    owner = self()
    {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: "create"} end)

    opts = [
      agent: agent(owner),
      agent_id: "dead-server-ack",
      namespace: "server-c7",
      store: {DeferredCommitStore, {table, control}},
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)
    Process.unlink(server)

    caller = Task.async(fn -> Server.chat(server, "unacknowledged") end)

    assert_receive {:deferred_commit, "create", external, writer}, 1_000
    on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
    monitor = Process.monitor(writer)
    send(external, :commit_without_ack)
    assert_receive {:committed_without_ack, "create", {:ok, _}}, 1_000
    Process.exit(server, :kill)
    assert {:error, :result_unconfirmed} = Task.await(caller)
    assert_receive {:DOWN, ^monitor, :process, ^writer, _}, 1_000
    {:ok, restored} = Server.start_link(opts)
    assert read_ok!(Server.health(restored)).status == :paused
    assert {:error, :continuation_pending} = Server.chat(restored, "cannot skip")
    assert :ok = Server.abort(restored)
    send(external, :release_ack)
    assert_receive {:deferred_ack, "create"}
    assert {:ok, %{status: :cancelled}} = Server.continuation(restored)
    refute_receive {:model, _}
    refute_receive :effect
    GenServer.stop(restored)
    Agent.stop(control)
  end

  test "an approval committed before the Server died can replay its exact receipt",
       %{store: {_, table}} do
    owner = self()
    {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: nil} end)
    store = Store.scoped({Store.ETS, table}, "server-c7")
    id = "lost-decision-ack"

    opts = [
      agent: agent(owner),
      agent_id: id,
      namespace: "server-c7",
      store: {DeferredCommitStore, {table, control}},
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)
    Process.unlink(server)
    on_exit(fn -> if Process.alive?(server), do: Process.exit(server, :kill) end)

    run_opts = [permissions: Permissions.new!(default: :ask)]
    assert {:ok, %{status: :paused}} = Server.chat(server, "approve once", run_opts)

    assert {:ok, %{status: :pending, record: pending}} =
             Server.continuation(server, diagnostics: true)

    approval = decision(pending)

    Agent.update(control, &%{&1 | block: "decide"})
    caller = Task.async(fn -> ExAgent.Test.Review.server_decide(server, :approve, approval) end)
    assert_receive {:deferred_commit, "decide", external, ^server}, 1_000
    on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
    send(external, :commit_without_ack)
    assert_receive {:committed_without_ack, "decide", {:ok, %{record: approved}}}, 1_000
    Process.exit(server, :kill)
    assert {:error, :result_unconfirmed} = Task.await(caller)
    send(external, :release_ack)
    assert_receive {:deferred_ack, "decide"}, 1_000

    assert {:ok, %{status: :approved, record: ^approved}} =
             ExAgent.Continuation.get(store, id, diagnostics: true)

    assert approved["revision"] == pending["revision"] + 1

    restored = start_supervised!({Server, opts})

    assert {:ok, %{replayed: true, record: ^approved, continuation: reference}} =
             ExAgent.Test.Review.server_decide(restored, :approve, approval)

    refute_received :effect

    assert {:ok, %{status: :succeeded, tool_calls: 1}} =
             Server.resume(restored, reference, run_opts)

    assert_receive :effect, 1_000
    refute_received :effect
  end

  for operation <- ["create", "start"], failure <- [:before, :after] do
    @barrier_operation operation
    @barrier_failure failure
    test "abort #{@barrier_operation} barrier #{@barrier_failure} commit retries only its exact data command",
         %{store: {_, table}} do
      operation = @barrier_operation
      failure = @barrier_failure
      owner = self()
      {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: nil} end)
      {:ok, fault} = Agent.start_link(fn -> failure end)

      opts = [
        agent: agent(owner),
        agent_id: "barrier-#{operation}-#{failure}",
        namespace: "server-c7",
        store: {BarrierFaultStore, {table, control, fault}},
        continuation: config()
      ]

      {:ok, server} = Server.start_link(opts)

      if operation == "start" do
        {:ok, _} = Server.chat(server, "first")
        assert_receive {:model, 0}
        assert_receive {:model, 1}
        assert_receive :effect
      end

      Agent.update(control, &%{&1 | block: operation})
      caller = Task.async(fn -> Server.chat(server, "abort dirty") end)
      assert_receive {:deferred_commit, ^operation, external, _}, 1_000
      on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
      assert {:error, %ExAgent.CheckpointError{result: :ok}} = Server.abort(server)
      assert {:error, %ExAgent.RunError{reason: :cancelled}} = Task.await(caller)
      assert read_ok!(Server.health(server)).persistence.status == :unconfirmed
      assert {:error, :checkpoint_pending} = Server.chat(server, "blocked")
      assert {:error, :checkpoint_pending} = Server.reset(server)
      assert :ok = Server.checkpoint(server)
      {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)
      assert read_ok!(Server.health(server)).persistence.revision == record["revision"]
      assert :ok = Server.checkpoint(server)
      send(external, :commit)
      assert_receive {:deferred_result, ^operation, {:error, _}}, 1_000
      assert {:ok, %{record: ^record}} = Server.continuation(server, diagnostics: true)
      refute_receive {:model, _}
      refute_receive :effect
      GenServer.stop(server)
      {:ok, restored} = Server.start_link(opts)
      assert read_ok!(Server.health(restored)).status == :idle
      GenServer.stop(restored)
      Agent.stop(fault)
      Agent.stop(control)
    end
  end

  test "Server stream registers its nested writer and resumes as a new correlated attempt", %{
    store: store
  } do
    id = "stream-writer"
    :ok = ExAgent.PubSub.subscribe({ExAgent.PubSub.Local, []}, Event.agent_topic(id, "server-c7"))

    {:ok, server} =
      Server.start_link(
        agent: agent(self()),
        agent_id: id,
        namespace: "server-c7",
        store: store,
        continuation: config(),
        pubsub: ExAgent.PubSub.Local
      )

    opts = [permissions: Permissions.new!(default: :ask)]

    assert {:ok, %{request_id: request_id}} =
             Server.send_message(server, "go", [stream_text: true] ++ opts)

    assert_receive {:exagent_event,
                    %Event{type: :run_paused, request_id: ^request_id, run_id: run_id}},
                   2_000

    assert read_ok!(Server.health(server)).status == :paused
    {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)

    assert {:ok, %{continuation: reference}} =
             ExAgent.Test.Review.server_decide(server, :approve, decision(record))

    assert {:ok, %{status: :succeeded, run_id: ^run_id}} =
             Server.resume(server, reference, Keyword.put(opts, :stream_text, true))

    assert_receive :effect

    assert_receive {:exagent_event,
                    %Event{type: :run_finished, request_id: ^request_id, run_id: ^run_id}},
                   2_000

    refute_receive :effect
    GenServer.stop(server)
  end

  test "oversized abort model codec rejects the full token before Store and cannot acknowledge cancellation",
       %{store: {_, table}} do
    owner = self()
    {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: "create"} end)
    {:ok, codec_mode} = Agent.start_link(fn -> :small end)

    cfg =
      config()
      |> Map.put(:max_checkpoint_bytes, 10_000)
      |> put_in([:model_codec, :dump], fn m ->
        pad =
          if Agent.get(codec_mode, & &1) == :large, do: String.duplicate("x", 12_000), else: ""

        {:ok, %{"index" => m.index, "padding" => pad}}
      end)

    {:ok, server} =
      Server.start_link(
        agent: agent(owner),
        agent_id: "abort-j",
        namespace: "server-c7",
        store: {DeferredCommitStore, {table, control}},
        continuation: cfg
      )

    caller = Task.async(fn -> Server.chat(server, "blocked create") end)
    assert_receive {:deferred_commit, "create", external, _}, 1_000
    on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
    Agent.update(codec_mode, fn _ -> :large end)

    assert {:error,
            {:retention_limit_exceeded, %{boundary: :checkpoint, bytes: bytes, limit: 10_000}}} =
             Server.abort(server)

    assert bytes > 10_000
    assert {:error, %ExAgent.RunError{reason: :cancelled}} = Task.await(caller)
    assert read_ok!(Server.health(server)).status == :blocked
    assert {:error, :not_found} = Server.continuation(server)
    send(external, :commit)
    assert_receive {:deferred_result, "create", {:ok, _}}, 1_000
    # Explicit abort can now cancel the known row; this is not a Model/tool retry.
    assert :ok = Server.abort(server)
    assert {:ok, %{status: :cancelled}} = Server.continuation(server)
    refute_receive {:model, _}
    refute_receive :effect
    GenServer.stop(server)
    Agent.stop(codec_mode)
    Agent.stop(control)
  end

  test "closed admission frames cannot claim or resume; barrier JSON and receipts are bounded", %{
    store: store
  } do
    alias ExAgent.Continuation.{Record, Transition}
    scoped = Store.scoped(store, "server-c7")
    id = "barrier-caps"
    key = {"server-c7", :agent, id}
    cfg = config()

    execution = %{
      "continuation_id" => "closed",
      "run_id" => "aborted",
      "request_id" => "request",
      "definition" => cfg.definition,
      "policy" => cfg.policy,
      "model_ref" => cfg.model_ref,
      "deadline_at" => nil,
      "expires_at" => nil,
      "progress" => %{
        "runtime" => %{
          "abort_frame_version" => 2,
          "run_id" => "aborted",
          "model_data" => %{"index" => 0, "padding" => ""},
          "model_binding" => nil
        }
      }
    }

    snapshot =
      ExAgent.Server.Snapshot.new(agent_id: id, history: [], usage: Usage.sum([]), revision: 0)
      |> Record.snapshot_data()

    create = %{
      "record_id" => "closed-life",
      "operation_id" => "closed-create",
      "actor_id" => "host",
      "operation" => "create_cancelled",
      "payload" => %{"snapshot" => snapshot, "execution" => execution}
    }

    assert {:ok, %{record: base}} = Store.transition(scoped, :agent, id, :absent, create)
    assert base["execution"]["state"] == "cancelled"
    assert Record.receipt_reserve(base["execution"]) == 0

    claim = %{
      "record_id" => "closed-life",
      "operation_id" => "claim",
      "actor_id" => "host",
      "operation" => "claim",
      "payload" => %{
        "owner_id" => "owner",
        "attempt_id" => "attempt",
        "lease_until" => System.system_time(:millisecond) + 60_000
      }
    }

    assert {:error, :invalid_transition} = Store.transition(scoped, :agent, id, 1, claim)
    ref = Record.runtime_reference(base, id)

    assert {:error, %ExAgent.RunError{reason: {:continuation_not_ready, :cancelled}}} =
             ExAgent.resume(agent(self()), ref,
               continuation: Map.merge(cfg, %{store: scoped, id: id})
             )

    assert {:ok, ^base} = Store.load_record(scoped, :agent, id)
    refute_receive {:model, _}
    refute_receive :effect
    now = System.system_time(:millisecond)
    gap = Record.max_bytes() - byte_size(Jason.encode!(base))

    exact_create =
      put_in(
        create,
        ["payload", "execution", "progress", "runtime", "model_data", "padding"],
        String.duplicate("x", gap)
      )

    assert {:ok, %{record: exact}} =
             Transition.apply(nil, key, :absent, exact_create, base["created_at"])

    assert byte_size(Jason.encode!(exact)) == Record.max_bytes()

    too_big =
      update_in(
        exact_create,
        ["payload", "execution", "progress", "runtime", "model_data", "padding"],
        &(&1 <> "x")
      )

    assert {:error, :record_limit} =
             Transition.apply(nil, key, :absent, too_big, base["created_at"])

    fence = %{
      "record_id" => "closed-life",
      "operation_id" => String.duplicate(<<1>>, 512),
      "actor_id" => String.duplicate(<<1>>, 512),
      "operation" => "fence_admission",
      "payload" => %{"run_id" => String.duplicate(<<1>>, 512)}
    }

    {:ok, %{record: projection}} = Transition.apply(base, key, 1, fence, now)
    fence_gap = Record.max_bytes() - byte_size(Jason.encode!(projection))

    padded =
      put_in(
        base,
        ["execution", "progress", "runtime", "model_data", "padding"],
        String.duplicate("x", fence_gap)
      )

    assert {:ok, %{record: fenced}} = Transition.apply(padded, key, 1, fence, now)
    assert byte_size(Jason.encode!(fenced)) == Record.max_bytes()

    assert {:error, :record_limit} =
             Transition.apply(
               update_in(
                 padded,
                 ["execution", "progress", "runtime", "model_data", "padding"],
                 &(&1 <> "x")
               ),
               key,
               1,
               fence,
               now
             )

    receipt = base["receipts"]["closed-create"]
    filled = %{base | "revision" => 1023, "receipts" => Map.new(1..1023, &{"r#{&1}", receipt})}
    assert {:ok, %{record: last}} = Transition.apply(filled, key, 1023, fence, now)
    assert map_size(last["receipts"]) == 1024
    assert {:ok, %{replayed: true}} = Transition.apply(last, key, 1023, fence, now)

    assert {:error, :receipt_limit} =
             Transition.apply(last, key, 1024, Map.put(fence, "operation_id", "another"), now)
  end

  test "a losing dirty barrier stays blocked and needs authoritative reconciliation, not a changed retry command",
       %{store: {_, table}} do
    owner = self()
    {:ok, control} = Agent.start_link(fn -> %{owner: owner, block: "create"} end)
    {:ok, fault} = Agent.start_link(fn -> :before end)

    opts = [
      agent: agent(owner),
      agent_id: "dirty-barrier-race",
      namespace: "server-c7",
      store: {BarrierFaultStore, {table, control, fault}},
      continuation: config()
    ]

    {:ok, server} = Server.start_link(opts)
    caller = Task.async(fn -> Server.chat(server, "abort conflict") end)
    assert_receive {:deferred_commit, "create", external, _}, 1_000
    on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
    assert {:error, %ExAgent.CheckpointError{}} = Server.abort(server)
    assert {:error, %ExAgent.RunError{partial: %{run_id: target}}} = Task.await(caller)
    send(external, :commit)
    assert_receive {:deferred_result, "create", {:ok, _}}, 1_000

    assert {:error, %ExAgent.CheckpointError{reason: :record_mismatch}} =
             Server.checkpoint(server)

    assert %{status: :unconfirmed, error: %{reason: "record_mismatch"}} =
             read_ok!(Server.health(server)).persistence

    assert read_ok!(Server.health(server)).status == :blocked
    assert {:error, :checkpoint_pending} = Server.chat(server, "must not skip")
    {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)
    scoped = Store.scoped({Store.ETS, table}, "server-c7")
    assert record["execution"]["run_id"] == target

    assert {:ok, _} =
             ExAgent.Continuation.decide(scoped, "dirty-barrier-race", :cancel,
               record_id: record["record_id"],
               revision: record["revision"],
               operation_id: "host-reconciliation",
               actor: :host,
               authorize: fn :host, :cancel, %{record: r} ->
                 if r["execution"]["run_id"] == target,
                   do: {:ok, "operator"},
                   else: {:error, :wrong_run}
               end
             )

    # Reload the authoritative row explicitly; volatile queued requests are not replayed.
    GenServer.stop(server)
    {:ok, restored} = Server.start_link(opts)
    assert {:ok, %{status: :cancelled}} = Server.continuation(restored)
    assert read_ok!(Server.health(restored)).status == :idle
    refute_receive {:model, _}
    refute_receive :effect
    GenServer.stop(restored)
    Agent.stop(fault)
    Agent.stop(control)
  end

  test "the same owner resumes a reconciled write after losing its outcome checkpoint", %{
    store: {_, table}
  } do
    owner = self()
    time = :atomics.new(1, [])
    :atomics.put(time, 1, 10_000)

    :sys.replace_state(table, fn {snapshots, headers, _clock} ->
      {snapshots, headers, fn -> :atomics.get(time, 1) end}
    end)

    control =
      start_supervised!({Agent, fn -> %{owner: owner, block: nil, capture: true} end})

    agent = agent(owner)
    [base_tool] = agent.tools

    tool = %{
      base_tool
      | effect: :write,
        call: fn ctx, _ ->
          Agent.update(control, &%{&1 | block: "outcome"})
          send(owner, {:written, ctx.idempotency_key})
          {:ok, "saved"}
        end,
        reconcile: fn key ->
          send(owner, {:looked_up, key})
          {:confirmed, %{"status" => "succeeded", "data" => "saved"}}
        end
    }

    id = "reconciled-dirty-outcome"
    namespace = "server-c7"
    adapter = {DeferredCommitStore, {table, control}}
    store = Store.scoped(adapter, namespace)

    server =
      start_supervised!(
        {Server,
         agent: %{agent | tools: [tool]},
         agent_id: id,
         namespace: namespace,
         store: adapter,
         continuation: %{config() | active_time_limit_ms: nil}}
      )

    approved = approve_turn(server, "write-once")
    caller = Task.async(fn -> Server.resume(server, approved) end)
    assert_receive {:written, key}, 1_000
    assert_receive {:deferred_commit, "outcome", external, _writer}, 1_000
    on_exit(fn -> if Process.alive?(external), do: Process.exit(external, :kill) end)
    assert_receive {:deferred_command, _, %{"operation_id" => dropped}}, 1_000
    send(external, :reject_save)

    assert {:error, %ExAgent.RunError{reason: {:continuation_checkpoint_failed, :save_failed}}} =
             Task.await(caller)

    assert read_ok!(Server.health(server)).persistence.status == :unconfirmed
    assert {:error, :checkpoint_pending} = Server.resume(server, approved)

    assert {:ok, %{status: :executing, record: record}} =
             Continuation.get(store, id, diagnostics: true)

    :atomics.put(time, 1, record["execution"]["lease_until"])

    opts = [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: "after-outage",
      actor: :host,
      authorize: fn :host, _, _ -> {:ok, "operator"} end
    ]

    assert {:ok, %{status: :uncertain, revision: uncertain}} =
             Continuation.recover(store, id, opts)

    assert {:ok, %{effects: effects}} = Continuation.get(store, id)

    assert [%{effect_id: effect_id, idempotency_key: ^key, state: :uncertain}] =
             Enum.filter(effects, &(&1.kind == :tool))

    reconcile = Keyword.merge(opts, revision: uncertain, operation_id: "lookup", tool: tool)

    assert {:ok, %{status: :ready, continuation: ready}} =
             Continuation.reconcile_tool(store, id, effect_id, reconcile)

    assert_received {:looked_up, ^key}

    assert {:error, :continuation_conflict} =
             Server.resume(server, %{ready | revision: ready.revision + 1})

    assert read_ok!(Server.health(server)).persistence.status == :unconfirmed
    assert {:ok, %{output: "done"}} = Server.resume(server, ready)
    assert read_ok!(Server.health(server)).persistence.status == :confirmed

    assert {:ok, %{status: :completed, record: completed, effects: effects}} =
             Continuation.get(store, id, diagnostics: true)

    assert completed["receipts"]["after-outage"]["state"] == "uncertain"
    assert completed["receipts"]["lookup"]["operation"] == "reconcile_tool"
    refute Map.has_key?(completed["receipts"], dropped)

    assert [%{effect_id: ^effect_id, idempotency_key: ^key, state: :confirmed}] =
             Enum.filter(effects, &(&1.kind == :tool))

    refute_received {:written, _}
    refute_received {:looked_up, _}
  end

  defp config,
    do: %{
      durability: :ephemeral,
      lease_ms: 60_000,
      expires_at: nil,
      deadline_at: nil,
      active_time_limit_ms: 30_000,
      definition: %{"id" => "server-agent", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "test", "version" => "1"},
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => index} -> {:ok, %{m | index: index}} end
      }
    }

  defp closed_gate do
    gate = :atomics.new(1, [])
    :atomics.put(gate, 1, 1)
    gate
  end

  defp agent(owner, gate \\ nil) do
    usage = %Usage{input_tokens: 3, output_tokens: 2}

    script = [
      fn _, _ ->
        send(owner, {:model, 0})

        %Response{
          finish_reason: :tool_calls,
          parts: [%Part.ToolCall{tool_name: "effect", tool_call_id: "call", args: %{}}],
          usage: usage
        }
      end,
      fn _, _ ->
        send(owner, {:model, 1})
        %Response{finish_reason: :stop, parts: [%Part.Text{content: "done"}], usage: usage}
      end,
      fn _, _ ->
        send(owner, {:model, 2})
        %Response{finish_reason: :stop, parts: [%Part.Text{content: "queued"}], usage: usage}
      end
    ]

    model =
      if gate,
        do: %GatedModel{gate: gate, script: script},
        else: %ExAgent.Models.Test{script: script}

    tool =
      Tool.new(
        name: "effect",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ ->
          send(owner, :effect)
          {:ok, "saved"}
        end
      )

    ExAgent.new(model: model, tools: [tool])
  end

  defp deferring_agent(owner) do
    agent = agent(owner)
    [tool] = agent.tools

    call = fn _, _ ->
      send(owner, :effect)
      {:defer, %{"job_id" => "external-job"}}
    end

    %{agent | tools: [%{tool | call: call}]}
  end

  defp guarded_agent(owner) do
    base = agent(owner)
    model = %{base.model | script: ["accepted" | base.model.script]}
    %{base | model: model, output_validators: [fn output, _ -> {:ok, output} end]}
  end

  defp approve_turn(server, request) do
    assert {:ok, %{status: :paused, run_id: run}} =
             Server.chat(server, "tool turn",
               request_id: request,
               permissions: Permissions.new!(default: :ask)
             )

    assert {:ok, %{record: paused}} = Server.continuation(server, diagnostics: true)

    assert {:ok, %{status: :approved, continuation: %{run_id: ^run} = reference}} =
             ExAgent.Test.Review.server_decide(server, :approve, decision(paused))

    reference
  end

  defp decision(record) do
    [{id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    [
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: "approve",
      approval_id: id,
      payload_hash: approval["payload_hash"],
      actor: :host,
      authorize: fn :host, :approve, _ -> {:ok, "human"} end
    ]
  end
end
