defmodule ExAgent.ServerAdmissionTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Chat, Conversations, Event, Jobs, PubSub, Server, Store}
  alias ExAgent.Chat.Reader
  alias ExAgent.Server.Admission
  alias ExAgent.Test.DocumentationSnippet

  @wait 8_000

  defmodule LostAdmissionAck do
    def capabilities({{mod, config}, _, _}), do: mod.capabilities(config)
    def load_record({{mod, config}, _, _}, key), do: mod.load_record(config, key)
    def scan_records({{mod, config}, _, _}, ns, query), do: mod.scan_records(config, ns, query)

    def transition({{mod, config}, _, _}, key, expected, cmd),
      do: mod.transition(config, key, expected, cmd)

    def turn_admission({{mod, config}, _, :claimed}, scope, key, action) do
      case mod.turn_admission(config, scope, key, action) do
        {:ok, {:new, _}} -> exit(:lost_reply)
        other -> other
      end
    end

    def turn_admission({{mod, config}, _, :committed}, scope, key, {:cancel, _, _} = action) do
      {:ok, _} = mod.turn_admission(config, scope, key, action)
      exit(:lost_reply)
    end

    def turn_admission({_table, test, :delayed}, scope, key, {:cancel, _, _} = action) do
      send(test, {:delayed_cancellation, scope, key, action})
      exit(:lost_reply)
    end

    def turn_admission({{mod, config}, _, _}, scope, key, action),
      do: mod.turn_admission(config, scope, key, action)
  end

  defp opts(owner) do
    gate = fn ->
      send(owner, {:effect, self()})

      receive do
        :release -> "done"
      end
    end

    [
      agent: ExAgent.new(model: %ExAgent.Models.Test{script: [gate, gate]}),
      namespace: "admission",
      agent_id: ExAgent.RuntimeIdentity.generate_id("chat_"),
      pubsub: :local
    ]
  end

  defp config(durability) do
    ref = %{"id" => "test", "version" => "1"}

    %{
      durability: durability,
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
  end

  test "the chat reader confirms a receipt only for the original request" do
    opts = opts(self())
    server = start_supervised!({Server, opts})
    chat = Chat.new(opts[:namespace], opts[:agent_id])
    key = Server.new_admission_key()

    assert {:ok, %{request_id: request_id}} =
             Server.send_message(server, "once", idempotency_key: key)

    assert {:ok, :admitted} = Reader.admission(server, chat, key, request_id)
    assert {:error, :idempotency_conflict} = Reader.admission(server, chat, key, "other-request")
  end

  test "simultaneous idle-only submissions reserve one run and preserve terminal identity" do
    opts = opts(self())

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts})
    key = Server.new_admission_key()
    caller = fn -> Server.send_message(server, "once", queue: false, idempotency_key: key) end
    a = Task.async(caller)
    b = Task.async(caller)
    assert {:ok, %{run_id: run, status: :admitted}} = ack = Task.await(a)
    assert Task.await(b) == ack
    assert_receive {:effect, worker}, 2_000
    assert Server.receipt(server, key) == ack

    assert {:error, :idempotency_conflict} =
             Server.send_message(server, "changed", queue: false, idempotency_key: key)

    assert {:error, :idempotency_conflict} =
             Server.send_message(server, "once",
               queue: false,
               deps: %{a: 1},
               idempotency_key: key
             )

    assert {:error, :idempotency_conflict} =
             Server.send_message(server, "once", idempotency_key: key)

    next = Server.new_admission_key()

    assert {:error, :busy} =
             Server.send_message(server, "fresh", queue: false, idempotency_key: next)

    assert {:error, :receipt_not_durable} = Server.receipt(server, next)

    send(worker, :release)
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run}}, 2_000
    assert caller.() == ack
    refute_received {:effect, _}
  end

  test "chat waits for the outcome and an expired wait preserves the in-flight turn" do
    server = start_supervised!({Server, opts(self())})
    chat = Task.async(fn -> Server.chat(server, "wait") end)
    assert_receive {:effect, worker}, 2_000
    assert Task.yield(chat, 0) == nil
    send(worker, :release)
    assert {:ok, %ExAgent.Result{status: :succeeded, output: "done"}} = Task.await(chat)

    assert {:error, :result_unconfirmed} = Server.chat(server, "once", timeout: 0)
    assert_receive {:effect, worker}, 2_000
    assert {:error, :busy} = Server.chat(server, "must wait for idle")
    send(worker, :release)
  end

  test "a keyed retry still has an input budget and receipt lookup does not resend the input" do
    agent = ExAgent.new(model: %ExAgent.Models.Test{})

    server =
      start_supervised!({Server, agent: agent, max_input_bytes: 512, max_admission_receipts: 1})

    key = Server.new_admission_key()

    assert {:ok, receipt} =
             Server.send_message(server, "one", idempotency_key: key, request_id: "original")

    assert {:ok, ^receipt} =
             Server.send_message(server, "one", idempotency_key: key, request_id: "retry")

    assert {:error, {:input_too_large, %{bytes: bytes, limit: 512}}} =
             Server.send_message(server, "one",
               idempotency_key: key,
               request_id: String.duplicate("x", 512)
             )

    assert bytes > 512
    assert {:ok, ^receipt} = Server.receipt(server, key)
  end

  test "a lost admission reply leaves the same receipt across caller timeouts" do
    for {kind, extra} <- [volatile: [], c7: [continuation: config(:ephemeral), store: :ets]] do
      server = start_supervised!({Server, opts(self()) ++ extra}, id: kind)
      key = Server.new_admission_key()
      deadline = System.monotonic_time(:millisecond) + 60_000
      opts = [idempotency_key: key, request_id: "mine", deadline: deadline]

      :ok = :sys.suspend(server)

      try do
        assert {:error, {:delivery_unconfirmed, "mine"}} =
                 Server.send_message(server, "once", [timeout: 0] ++ opts)

        assert {:error, :unavailable} = Server.receipt(server, key, timeout: 0)
      after
        :ok = :sys.resume(server)
      end

      assert {:ok, %{status: :admitted, request_id: "mine"}} =
               receipt =
               Server.receipt(server, key, timeout: :infinity)

      assert ^receipt = Server.send_message(server, "once", [timeout: :infinity] ++ opts)

      assert {:error, :idempotency_conflict} =
               Server.send_message(server, "once", Keyword.put(opts, :deadline, deadline + 1))

      assert_receive {:effect, worker}, 2_000
      send(worker, :release)
    end
  end

  # This is 130 serial durable turns in a single test. Keep the individual
  # completion deadlines even on an instrumented VM under scheduler load.
  @tag timeout: 180_000
  test "a default conversation admits 65 recent prompts and their Jobs notices" do
    agent = ExAgent.new(model: %ExAgent.Models.Test{label: "done"})
    opts = Keyword.replace!(opts(self()), :agent, agent)

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts ++ [continuation: config(:ephemeral), store: :ets]})
    minted_before = System.system_time(:millisecond)
    {expiry, _} = first_key = Server.new_admission_key()
    assert expiry in (minted_before + 900_000)..(System.system_time(:millisecond) + 900_000)

    for turn <- 1..65 do
      key = if turn == 1, do: first_key, else: Server.new_admission_key()

      assert {:ok, %{run_id: run, status: :admitted}} =
               Server.send_message(server, "Turn #{turn}",
                 idempotency_key: key,
                 timeout: :infinity
               )

      assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run}}, 15_000

      id = "job-#{turn}"
      job = %Jobs.Job{id: id, name: "check", status: :succeeded, finished_at: DateTime.utc_now()}
      assert :ok = Jobs.notify_server(server, job)
      assert_receive {:exagent_event, %Event{type: :run_finished, request_id: ^id}}, 15_000

      assert {:ok, %{request_id: ^id}} =
               Server.receipt(server, Jobs.notification_key(job), timeout: :infinity)
    end

    assert {:ok, %{status: :admitted}} = Server.receipt(server, first_key, timeout: :infinity)
  end

  test "the window expires explicitly and reclaimed receipts cannot revive on clock rollback" do
    a = String.duplicate("a", 64)
    b = String.duplicate("b", 64)
    expire = {10, a}
    fresh = {30, b}
    first = {:claim, %{"fingerprint" => a, "request_id" => "first", "run_id" => "run-1"}, 1}
    next = {:claim, %{"fingerprint" => b, "request_id" => "next", "run_id" => "run-2"}, 1}

    assert {{:ok, {:new, _}}, journal} =
             Admission.apply_action(Admission.blank(), expire, first, 1)

    assert {{:error, :receipt_limit}, ^journal} = Admission.apply_action(journal, fresh, next, 2)
    assert {{:error, :not_found}, ^journal} = Admission.apply_action(journal, fresh, :lookup, 2)

    assert {{:error, :idempotency_expired}, journal} =
             Admission.apply_action(journal, expire, :lookup, 10)

    assert {{:ok, {:new, _}}, journal} = Admission.apply_action(journal, fresh, next, 10)

    assert {{:error, :idempotency_expired}, ^journal} =
             Admission.apply_action(journal, expire, first, 1)
  end

  test "observing expiry of an unseen key prunes the journal and prevents admission after clock rollback" do
    unseen = {10, String.duplicate("a", 64)}
    stored = {9, String.duplicate("b", 64)}
    live = {12, String.duplicate("c", 64)}
    row = %{"fingerprint" => String.duplicate("d", 64), "request_id" => "r", "run_id" => "run"}
    claim = {:claim, row, 2}
    {{:ok, {:new, _}}, journal} = Admission.apply_action(Admission.blank(), stored, claim, 1)
    {{:ok, {:new, _}}, journal} = Admission.apply_action(journal, live, claim, 1)

    assert {{:error, :idempotency_expired}, %{"floor" => 11, "entries" => entries} = next} =
             Admission.apply_action(journal, unseen, :lookup, 11)

    assert Map.keys(entries) == [elem(live, 1)]

    assert {{:error, :idempotency_expired}, ^next} =
             Admission.apply_action(next, unseen, claim, 8)

    assert {{:error, :idempotency_expired}, ^next} =
             Admission.apply_action(next, stored, :lookup, 8)
  end

  test "in-memory admission compares the exact turn and retains its cancellation to expiry" do
    key = {10, String.duplicate("a", 64)}
    row = %{"fingerprint" => String.duplicate("b", 64), "request_id" => "r", "run_id" => "run"}

    journal = %{
      "floor" => 1,
      "entries" => %{elem(key, 1) => Map.put(row, "expires", 10)}
    }

    wrong = {:cancel, %{row | "run_id" => "different"}, :cancelled}

    assert {{:error, :idempotency_conflict}, ^journal} =
             Admission.apply_action(journal, key, wrong, 2)

    assert {{:ok, {:existing, cancelled}}, next} =
             Admission.apply_action(journal, key, {:cancel, row, :cancelled}, 2)

    assert %{"expires" => 10, "cancellation" => %{"reason" => "cancelled", "revision" => 2}} =
             cancelled

    assert {{:ok, {:existing, ^cancelled}}, ^next} =
             Admission.apply_action(next, key, {:cancel, row, :superseded}, 9)

    assert {{:ok, {:existing, ^cancelled}}, ^next} =
             Admission.apply_action(next, key, {:claim, row, 1}, 9)

    assert {{:error, :idempotency_expired}, expired} =
             Admission.apply_action(next, key, :lookup, 10)

    assert expired["entries"] == %{}

    assert {{:error, :idempotency_expired}, ^expired} =
             Admission.apply_action(expired, key, {:claim, row, 1}, 9)
  end

  test "a key beyond the admission horizon does not occupy a receipt slot" do
    opts =
      opts(self()) ++ [max_admission_receipts: 1, continuation: config(:ephemeral), store: :ets]

    too_far = {System.system_time(:millisecond) + 10 * 365 * 86_400_000, "far-future"}
    {:ok, first} = Server.start_link(opts)

    assert {:error, :idempotency_expiry_out_of_range} =
             Server.send_message(first, "bad expiry", idempotency_key: too_far)

    assert {:error, :not_found} = Server.receipt(first, too_far)
    :ok = GenServer.stop(first)
    refute_received {:effect, _}

    server = start_supervised!({Server, opts})

    assert {:ok, %{status: :admitted}} =
             Server.send_message(server, "new turn", idempotency_key: Server.new_admission_key())
  end

  test "a durable Jobs key fits the horizon and live receipts survive a rewind beyond the ceiling" do
    now = System.system_time(:millisecond)
    expires = now + 4_294_967_295
    {notice_expires, _} = ExAgent.Server.Admission.job_key(["test", "job"], expires)
    notice = {notice_expires, String.duplicate("a", 64)}
    another = {notice_expires, String.duplicate("b", 64)}
    row = %{"fingerprint" => String.duplicate("c", 64), "request_id" => "r", "run_id" => "run"}
    claim = {:claim, row, 2}

    assert {{:ok, {:new, original}}, journal} =
             Admission.apply_action(Admission.blank(), notice, claim, now)

    assert {{:ok, {:existing, ^original}}, ^journal} =
             Admission.apply_action(journal, notice, claim, now - 1)

    assert {{:error, :idempotency_expiry_out_of_range}, ^journal} =
             Admission.apply_action(journal, another, claim, now - 1)
  end

  test "an ETS table identifier uses its supervised owner for keyed C7 admission" do
    owner = __MODULE__.Receipts
    start_supervised!({Store.ETS, name: owner})
    table = :ets.whereis(owner)
    assert Store.ETS.capabilities(table).continuation == :atomic

    opts = opts(self())
    model = %ExAgent.Models.Test{label: "done"}
    opts = Keyword.put(opts, :agent, ExAgent.new(model: model))

    server =
      start_supervised!(
        {Server, opts ++ [continuation: config(:ephemeral), store: {Store.ETS, table}]}
      )

    assert {:ok, %{status: :succeeded}} = Server.chat(server, "ordinary turn")
    key = Server.new_admission_key()

    assert {:ok, %{status: :admitted}} =
             receipt = Server.send_message(server, "keyed turn", idempotency_key: key)

    assert Server.receipt(server, key) == receipt
  end

  for {mode, store} <- [
        ephemeral: {Store.ETS, Store.ETS},
        durable: {Store.Postgres, ExAgent.TestRepo}
      ] do
    if mode == :durable, do: @tag(:postgres)
    @mode mode
    @store store
    test "#{mode} commit without an ACK preserves intent before any C7 or model dispatch" do
      opts = opts(self()) ++ [continuation: config(@mode), store: @store]
      adapter = {LostAdmissionAck, {@store, self(), :claimed}}
      key = Server.new_admission_key()
      {:ok, first} = Server.start_link(Keyword.put(opts, :store, adapter))

      assert {:error, {:delivery_unconfirmed, "original-request"}} =
               Server.send_message(first, "once",
                 idempotency_key: key,
                 request_id: "original-request"
               )

      GenServer.stop(first)
      {:ok, restored} = Server.start_link(opts)

      assert {:ok, %{status: :admitted, request_id: "original-request"}} =
               ack = Server.receipt(restored, key)

      assert Server.send_message(restored, "once", idempotency_key: key) == ack

      assert {:error, :idempotency_conflict} =
               Server.send_message(restored, "other", idempotency_key: key)

      assert {:ok, []} = Server.turns(restored)

      assert {:error, :not_found} =
               Store.load_record(Store.scoped(@store, opts[:namespace]), :agent, opts[:agent_id])

      refute_received {:effect, _}
      GenServer.stop(restored)
    end
  end

  test "a persisted keyed chat retries with idle-only admission and its original expiry" do
    opts = opts(self()) ++ [continuation: config(:ephemeral), store: :ets]
    {expiry, nonce} = key = Server.new_admission_key(86_400_000)
    key_id = :crypto.hash(:sha256, <<expiry::64, nonce::binary>>) |> Base.encode16(case: :lower)
    scope = {opts[:namespace], opts[:agent_id]}

    # v1 hash for {:chat, "legacy turn", [stream_text: true]}.
    row = %{
      "fingerprint" => "263e60de117cf2fc905178fb9697b53a980d171b9a050afaf69b53c98f681808",
      "run_id" => "legacy-run",
      "request_id" => "legacy-request"
    }

    assert {:ok, {:new, %{"expires" => ^expiry} = persisted}} =
             Store.ETS.turn_admission(Store.ETS, scope, {expiry, key_id}, {:claim, row, 64})

    server = start_supervised!({Server, opts})
    receipt = {:ok, %{status: :admitted, run_id: "legacy-run", request_id: "legacy-request"}}
    assert Server.receipt(server, key) == receipt

    assert Server.send_message(server, "legacy turn",
             stream_text: true,
             idempotency_key: key,
             queue: false
           ) == receipt

    assert {:error, :idempotency_conflict} =
             Server.send_message(server, "legacy turn", idempotency_key: key, stream_text: true)

    assert {:error, :idempotency_conflict} =
             Server.send_message(server, "legacy turn", idempotency_key: key, queue: false)

    assert {:ok, {:existing, ^persisted}} =
             Store.ETS.turn_admission(Store.ETS, scope, {expiry, key_id}, :lookup)

    legacy_request = {:keyed, :chat, "fresh", [idempotency_key: Server.new_admission_key()]}
    assert {:error, :unsupported_request} = GenServer.call(server, legacy_request)

    assert {:ok, %{status: :idle}} = Server.health(server)
    refute_received {:effect, _}
  end

  test "the guide recovers the saved request and run IDs after a lost admission acknowledgement" do
    manager = __MODULE__.Chats
    adapter = {LostAdmissionAck, {{Store.ETS, Store.ETS}, self(), :claimed}}
    opts = opts(self()) ++ [continuation: config(:ephemeral), store: adapter]
    conversation = {opts[:namespace], opts[:agent_id]}
    start_supervised!({Conversations, name: manager, server: fn ^conversation -> opts end})

    guide = "docs/guides/runtime-and-events.md"
    heading = "### Recover a turn admission after losing the reply"
    request_id = "original-request"

    {turn, _} =
      DocumentationSnippet.eval(DocumentationSnippet.block(guide, heading),
        request_id: request_id
      )

    snippet = DocumentationSnippet.block(guide, heading, 2)
    bindings = [manager: manager, conversation: conversation, turn: turn]

    assert {{:ok, %{status: :admitted, run_id: run_id, request_id: ^request_id} = receipt}, _} =
             DocumentationSnippet.eval(snippet, bindings)

    assert is_binary(run_id)
    assert :ok = Conversations.stop(manager, conversation)
    assert {{:ok, ^receipt}, _} = DocumentationSnippet.eval(snippet, bindings)
    refute_received {:effect, _}
  end

  test "a keyed steer uses its reserved run ID once when dequeued" do
    opts = opts(self())

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts ++ [max_pending: 1]})
    {:ok, _} = Server.send_message(server, "hold")
    assert_receive {:effect, first}, 2_000
    key = Server.new_admission_key()
    steer = fn -> Server.steer(server, "next", idempotency_key: key) end
    assert {:ok, %{run_id: run}} = receipt = steer.()
    assert steer.() == receipt

    assert {:error, :queue_full} =
             Server.send_message(server, "third", idempotency_key: Server.new_admission_key())

    send(first, :release)
    assert_receive {:effect, second}, 2_000
    send(second, :release)
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run}}, 2_000
    assert steer.() == receipt
    refute_received {:effect, _}
  end

  test "queue and cancellation events carry each reserved run even when request IDs are shared" do
    opts = opts(self())

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts})
    assert {:ok, _} = Server.send_message(server, "hold")
    assert_receive {:effect, _}, 2_000

    request = "reused"
    key = Server.new_admission_key()

    assert {:ok, %{run_id: run, request_id: ^request}} =
             Server.steer(server, "keyed", request_id: request, idempotency_key: key)

    assert {:ok, %{run_id: unkeyed_run, request_id: ^request, status: :admitted}} =
             Server.send_message(server, "unkeyed", request_id: request)

    assert is_binary(unkeyed_run) and unkeyed_run != run

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_queued,
                      request_id: ^request,
                      run_id: ^run,
                      root_run_id: ^run
                    }}

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_queued,
                      request_id: ^request,
                      run_id: ^unkeyed_run,
                      root_run_id: ^unkeyed_run
                    }}

    :ok = GenServer.stop(server)

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      request_id: ^request,
                      run_id: ^run,
                      root_run_id: ^run
                    }}

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      request_id: ^request,
                      run_id: ^unkeyed_run,
                      root_run_id: ^unkeyed_run
                    }}

    refute_received {:exagent_event, %Event{type: :run_started, run_id: ^run}}
  end

  test "aborting a queued receipt frees its bytes and keeps other turns with the same request ID" do
    opts = opts(self())

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts ++ [max_pending_bytes: 1_700]})
    assert {:ok, _} = Server.send_message(server, "hold")
    assert_receive {:effect, first}, 2_000

    request = "shared"
    assert {:ok, %{run_id: kept}} = Server.send_message(server, "kept", request_id: request)
    assert {:ok, %{pending: 1, pending_bytes: kept_bytes}} = Server.health(server)

    key = Server.new_admission_key()
    prompt = String.duplicate("x", 1_000)
    submit = fn -> Server.steer(server, prompt, request_id: request, idempotency_key: key) end
    assert {:ok, %{run_id: cancelled} = receipt} = submit.()
    assert {:error, :queue_full} = Server.send_message(server, prompt)

    snippet =
      DocumentationSnippet.block(
        "docs/guides/runtime-and-events.md",
        "## Cancel and checkpoint",
        1
      )

    assert {:ok, _} = DocumentationSnippet.eval(snippet, server: server, receipt: receipt)

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      request_id: ^request,
                      run_id: ^cancelled,
                      root_run_id: ^cancelled,
                      payload: %{
                        reason: "cancelled",
                        status: :cancelled_before_start,
                        persistence: %{status: :confirmed}
                      }
                    }},
                   2_000

    assert {:ok, %{status: :running, pending: 1, pending_bytes: ^kept_bytes}} =
             Server.health(server)

    assert {:ok, %{status: :cancelled_before_start, run_id: ^cancelled} = terminal} =
             Server.receipt(server, key)

    assert submit.() == {:ok, terminal}
    assert {:error, :run_not_active} = Server.abort_run(server, cancelled)

    assert {:ok, _} = Server.send_message(server, prompt)
    send(first, :release)
    assert_receive {:effect, next}, 2_000
    assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^kept}}, 2_000
    send(next, :release)
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^kept}}, 2_000
    refute_received {:exagent_event, %Event{type: :run_started, run_id: ^cancelled}}
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^cancelled}}
  end

  test "turns lists bounded cancellable metadata in dispatch order, even without replay" do
    server = start_supervised!({Server, opts(self()) ++ [max_pending: 2, event_buffer: false]})
    active_key = Server.new_admission_key()
    queued_key = Server.new_admission_key()

    assert {:ok, %{run_id: active, request_id: active_request}} =
             Server.send_message(server, "private active prompt", idempotency_key: active_key)

    assert_receive {:effect, worker}, 2_000

    assert {:ok, %{run_id: queued, request_id: queued_request}} =
             Server.send_message(server, "private queued prompt", idempotency_key: queued_key)

    assert {:ok, %{run_id: front, request_id: front_request}} =
             Server.steer(server, "private front prompt", deps: %{note: "private deps"})

    assert {:error, :queue_full} = Server.send_message(server, "over the limit")

    assert {:ok,
            [
              %{
                run_id: ^active,
                request_id: ^active_request,
                admission_key: ^active_key,
                status: :running
              },
              %{run_id: ^front, request_id: ^front_request, admission_key: nil, status: :queued},
              %{
                run_id: ^queued,
                request_id: ^queued_request,
                admission_key: ^queued_key,
                status: :queued
              }
            ] = turns} = Server.turns(server)

    assert Enum.all?(turns, &(map_size(&1) == 4))
    assert :ok = Server.abort_run(server, front)
    send(worker, :release)
    assert_receive {:effect, _}, 2_000

    assert {:ok, [%{run_id: ^queued, admission_key: ^queued_key, status: :running}]} =
             Server.turns(server)

    assert :ok = Server.abort_run(server, queued)
    assert {:ok, []} = Server.turns(server)
  end

  test "aborting the queued receipt after dequeue cancels the matching active turn" do
    opts = opts(self())

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    server = start_supervised!({Server, opts})
    assert {:ok, %{run_id: first_run}} = Server.send_message(server, "first")
    assert_receive {:effect, first}, 2_000
    assert {:ok, %{run_id: second_run}} = Server.send_message(server, "second")
    assert {:ok, %{pending: 1}} = Server.health(server)

    send(first, :release)
    assert_receive {:effect, second}, 2_000
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^first_run}}, 2_000
    assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^second_run}}, 2_000

    assert {:error, :run_not_active} = Server.abort_run(server, first_run)
    monitor = Process.monitor(second)
    assert :ok = Server.abort_run(server, second_run)
    assert_receive {:DOWN, ^monitor, :process, ^second, _}, 2_000

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^second_run,
                      payload: %{
                        status: :cancelled,
                        partial: %{run_id: ^second_run, usage_status: :partial}
                      }
                    }},
                   2_000

    assert {:ok, %{status: :idle, pending: 0, pending_bytes: 0}} = Server.health(server)
  end

  test "an admitted read cannot release a queued turn after a potentially late cancellation CAS" do
    store = {LostAdmissionAck, {{Store.ETS, Store.ETS}, self(), :delayed}}
    opts = opts(self()) ++ [continuation: config(:ephemeral), store: store]
    server = start_supervised!({Server, opts})
    subscribe(opts)
    assert {:ok, _} = Server.send_message(server, "hold")
    assert_receive {:effect, first}, 2_000
    key = Server.new_admission_key()

    assert {:ok, %{run_id: run} = admitted} =
             Server.send_message(server, "cancel", idempotency_key: key)

    assert {:ok, %{run_id: kept}} = Server.send_message(server, "keep")

    assert {:error, :result_unconfirmed} = Server.abort_run(server, run)
    assert_receive {:delayed_cancellation, scope, stored_key, command}
    assert {:ok, ^admitted} = Server.receipt(server, key)
    assert {:ok, %{pending: 2}} = Server.health(server)
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}

    send(first, :release)
    assert_receive {:effect, _}, 2_000
    assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^kept}}, 2_000
    assert {:ok, %{pending: 1, pending_bytes: bytes}} = Server.health(server)
    assert bytes > 0
    refute_received {:exagent_event, %Event{type: :run_started, run_id: ^run}}
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}

    assert {:ok, {:existing, _}} = Store.ETS.turn_admission(Store.ETS, scope, stored_key, command)
    assert :ok = Server.abort_run(server, run)
    assert_cancelled_event(run)
    assert {:error, :run_not_active} = Server.abort_run(server, run)
    assert {:ok, %{pending: 0, pending_bytes: 0}} = Server.health(server)
    refute_received {:exagent_event, %Event{type: :run_started, run_id: ^run}}
    refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
  end

  test "a misplaced journal fails closed and differently scoped keys are independent" do
    opts = opts(self()) ++ [continuation: config(:ephemeral), store: :ets]
    {:ok, first} = Server.start_link(opts)
    {:ok, other} = Server.start_link(Keyword.put(opts, :namespace, "other"))
    key = Server.new_admission_key()
    assert {:ok, _} = Server.send_message(first, "one", idempotency_key: key)
    assert {:error, :not_found} = Server.receipt(other, key)
    assert {:ok, _} = Server.send_message(other, "two", idempotency_key: key)
    {:ok, one_id} = ExAgent.RuntimeIdentity.key(opts[:namespace], :agent, opts[:agent_id])
    {:ok, other_id} = ExAgent.RuntimeIdentity.key("other", :agent, opts[:agent_id])
    [{{:admission, ^one_id}, bytes}] = :ets.lookup(Store.ETS, {:admission, one_id})
    :ets.insert(Store.ETS, {{:admission, other_id}, bytes})
    assert {:error, :invalid_record} = Server.receipt(other, key)

    assert {:error, :invalid_record} =
             Server.send_message(other, "three", idempotency_key: Server.new_admission_key())

    GenServer.stop(first)
    GenServer.stop(other)
    :ets.delete(Store.ETS, {:admission, other_id})
  end

  for {mode, store} <- [ephemeral: :ets, durable: {Store.Postgres, ExAgent.TestRepo}] do
    if mode == :durable, do: @tag(:postgres)
    @mode mode
    @store store
    test "#{mode} Store arbitrates competing owners, links C7 and preserves queued intent across restart" do
      opts = opts(self()) ++ [continuation: config(@mode), store: @store]

      :ok =
        PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

      {:ok, a} = Server.start_link(opts)
      {:ok, b} = Server.start_link(opts)
      key = Server.new_admission_key()

      submit = fn server ->
        Server.send_message(server, "once", idempotency_key: key, queue: false)
      end

      a_call = Task.async(fn -> submit.(a) end)
      b_call = Task.async(fn -> submit.(b) end)
      assert {:ok, %{run_id: run}} = ack = Task.await(a_call, :infinity)
      assert Task.await(b_call, :infinity) == ack

      receive do
        {:effect, _worker} -> :ok
        {:exagent_event, %Event{type: :run_failed, run_id: ^run}} = event -> flunk(inspect(event))
      end

      scoped = Store.scoped(@store, opts[:namespace])

      assert {:ok, %{"execution" => %{"run_id" => ^run}}} =
               Store.load_record(scoped, :agent, opts[:agent_id])

      [active] =
        Enum.filter([a, b], fn pid -> match?({:ok, %{status: :running}}, Server.health(pid)) end)

      queued_key = Server.new_admission_key()

      assert {:ok, _} =
               queued = Server.send_message(active, "queued", idempotency_key: queued_key)

      assert Server.send_message(active, "queued", idempotency_key: queued_key) == queued
      # An abrupt owner loss leaves queued admissions unresolved.
      for pid <- [a, b] do
        Process.unlink(pid)
        monitor = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
      end

      {:ok, restored} = Server.start_link(opts)
      assert Server.receipt(restored, key) == ack
      assert submit.(restored) == ack
      assert Server.send_message(restored, "queued", idempotency_key: queued_key) == queued

      assert {:error, :idempotency_conflict} =
               Server.send_message(restored, "other", idempotency_key: key, queue: false)

      refute_received {:effect, _}
      GenServer.stop(restored)
    end

    if mode == :durable, do: @tag(:postgres)

    test "#{mode} Store recovers a queued cancellation with an expired cursor and an unchanged run journal" do
      opts = opts(self()) ++ [continuation: config(@mode), store: @store]
      subscribe(opts)
      {:ok, server} = Server.start_link(opts)
      assert {:ok, %{run_id: first_run}} = Server.send_message(server, "hold")
      assert_receive {:effect, first}, @wait
      key = Server.new_admission_key()
      submit = &Server.steer(&1, "cancel", idempotency_key: key)
      assert {:ok, %{run_id: run, request_id: request}} = submit.(server)
      assert {:ok, %{event_cursor: cursor}} = Server.history_page(server)
      scoped = Store.scoped(@store, opts[:namespace])
      assert {:ok, before} = Store.load_record(scoped, :agent, opts[:agent_id])

      assert :ok = Server.abort_run(server, run)
      persistence = assert_cancelled_event(run)
      assert {:ok, ^before} = Store.load_record(scoped, :agent, opts[:agent_id])
      assert {:ok, %{pending: 0, pending_bytes: 0}} = Server.health(server)
      send(first, :release)
      assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^first_run}}, @wait
      :ok = GenServer.stop(server)
      {:ok, restored} = Server.start_link(opts)

      assert {:error, {:cursor_expired, _}} = Server.events_since(restored, cursor)
      assert {:ok, %{items: ["hold", "done"]}} = Server.history_page(restored, projection: :chat)
      assert {:ok, %{run_id: ^first_run, status: :completed}} = Server.continuation(restored)

      assert {:ok,
              %{
                run_id: ^run,
                request_id: ^request,
                status: :cancelled_before_start,
                persistence: ^persistence
              }} = terminal = Server.receipt(restored, key)

      assert submit.(restored) == terminal

      assert {:error, :idempotency_conflict} =
               Server.steer(restored, "different", idempotency_key: key)

      assert {:error, :run_not_active} = Server.abort_run(restored, run)
      refute_received {:exagent_event, %Event{type: :run_started, run_id: ^run}}
      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
      refute_received {:effect, _}
      :ok = GenServer.stop(restored)
    end

    if mode == :durable, do: @tag(:postgres)

    test "#{mode} Store keeps an admitted receipt when dequeue wins the targeted abort race" do
      opts = opts(self()) ++ [continuation: config(@mode), store: @store]
      subscribe(opts)
      server = start_supervised!({Server, opts})
      assert {:ok, _} = Server.send_message(server, "hold")
      assert_receive {:effect, first}, 2_000
      key = Server.new_admission_key()

      assert {:ok, %{run_id: run} = admitted} =
               Server.send_message(server, "start", idempotency_key: key)

      send(first, :release)
      assert_receive {:effect, _}, 2_000
      assert_receive {:exagent_event, %Event{type: :run_started, run_id: ^run}}, 2_000

      assert :ok = Server.abort_run(server, run)
      assert {:ok, ^admitted} = Server.receipt(server, key)
      assert {:ok, %{run_id: ^run}} = Server.continuation(server)

      refute_received {:exagent_event,
                       %Event{
                         type: :server_request_cancelled,
                         run_id: ^run,
                         payload: %{status: :cancelled_before_start}
                       }}
    end

    if mode == :durable, do: @tag(:postgres)

    test "#{mode} Store recovers a committed cancellation with a lost acknowledgement before removal" do
      store = if @store == :ets, do: {Store.ETS, Store.ETS}, else: @store
      adapter = {LostAdmissionAck, {store, self(), :committed}}
      opts = opts(self()) ++ [continuation: config(@mode), store: adapter]
      server = start_supervised!({Server, opts})
      subscribe(opts)
      assert {:ok, _} = Server.send_message(server, "hold")
      assert_receive {:effect, _}, 2_000
      key = Server.new_admission_key()
      assert {:ok, %{run_id: run}} = Server.send_message(server, "cancel", idempotency_key: key)

      assert :ok = Server.abort_run(server, run)
      persistence = assert_cancelled_event(run)

      assert {:ok, %{run_id: ^run, status: :cancelled_before_start, persistence: ^persistence}} =
               Server.receipt(server, key)

      assert {:ok, %{pending: 0, pending_bytes: 0}} = Server.health(server)
      refute_received {:exagent_event, %Event{type: :run_started, run_id: ^run}}
    end

    if mode == :durable, do: @tag(:postgres)

    test "#{mode} Store retains the cancellation of keyed work during an orderly stop" do
      store = if @store == :ets, do: {Store.ETS, Store.ETS}, else: @store
      adapter = {LostAdmissionAck, {store, self(), :committed}}
      opts = opts(self()) ++ [continuation: config(@mode), store: adapter]
      subscribe(opts)
      {manager, conversation, server} = managed_owner(opts)
      assert {:ok, _} = Server.send_message(server, "hold")
      assert_receive {:effect, _}, 2_000
      key = Server.new_admission_key()
      assert {:ok, %{run_id: run}} = Server.send_message(server, "cancel", idempotency_key: key)

      monitor = Process.monitor(server)
      assert :ok = Conversations.stop(manager, conversation)
      assert_received {:DOWN, ^monitor, :process, ^server, {:shutdown, :stopped}}
      persistence = assert_cancelled_event(run)

      assert {:ok,
              %{
                run_id: ^run,
                status: :cancelled_before_start,
                reason: :stopped,
                persistence: ^persistence
              }} = Conversations.call(manager, conversation, &Server.receipt(&1, key))

      refute_received {:exagent_event, %Event{type: :run_started, run_id: ^run}}
    end

    if mode == :durable, do: @tag(:postgres)

    test "#{mode} orderly stop reports an unconfirmed keyed cancellation and keeps the receipt readable" do
      store = if @store == :ets, do: {Store.ETS, Store.ETS}, else: @store
      adapter = {LostAdmissionAck, {store, self(), :delayed}}
      opts = opts(self()) ++ [continuation: config(@mode), store: adapter]
      subscribe(opts)
      {manager, conversation, server} = managed_owner(opts)
      assert {:ok, _} = Server.send_message(server, "hold")
      assert_receive {:effect, _}, 2_000

      key = Server.new_admission_key()
      submit = &Server.send_message(&1, "cancel", idempotency_key: key)
      assert {:ok, %{run_id: run, request_id: request}} = admitted = submit.(server)
      assert {:ok, %{run_id: unkeyed}} = Server.send_message(server, "unkeyed")
      assert {:error, :result_unconfirmed} = Server.abort_run(server, run)
      assert_receive {:delayed_cancellation, _, _, _}

      assert {:ok,
              [
                %{status: :running},
                %{run_id: ^run, admission_key: ^key, status: :cancellation_unconfirmed},
                %{run_id: ^unkeyed, status: :queued}
              ]} = Server.turns(server)

      monitor = Process.monitor(server)
      assert {:error, :result_unconfirmed} = Conversations.stop(manager, conversation)
      assert_received {:DOWN, ^monitor, :process, ^server, {:shutdown, :stopped}}
      assert_received {:delayed_cancellation, _, _, _}

      assert_received {:exagent_event,
                       %Event{
                         type: :server_request_cancelled,
                         run_id: ^run,
                         request_id: ^request,
                         payload: %{
                           status: :cancelled_before_start,
                           reason: "cancelled",
                           persistence: %{mode: :atomic, status: :unconfirmed, revision: nil}
                         }
                       }}

      assert_received {:exagent_event,
                       %Event{
                         type: :server_request_cancelled,
                         run_id: ^unkeyed,
                         payload: %{
                           status: :cancelled_before_start,
                           persistence: %{mode: :disabled, status: :confirmed, revision: 0}
                         }
                       }}

      assert_received {:exagent_event, %Event{type: :server_stopped}}
      assert Conversations.call(manager, conversation, &Server.receipt(&1, key)) == admitted
      assert Conversations.call(manager, conversation, submit) == admitted

      assert {:error, :run_not_active} =
               Conversations.call(manager, conversation, &Server.abort_run(&1, run))

      refute_received {:exagent_event, %Event{type: :server_request_cancelled, run_id: ^run}}
      refute_received {:exagent_event, %Event{type: :run_started, run_id: ^run}}
      refute_received {:exagent_event, %Event{type: :run_started, run_id: ^unkeyed}}
      refute_received {:effect, _}
    end
  end

  defp managed_owner(opts) do
    manager = __MODULE__.StopChats
    conversation = {opts[:namespace], opts[:agent_id]}
    start_supervised!({Conversations, name: manager, server: fn ^conversation -> opts end})
    {:ok, owner} = Conversations.ensure(manager, conversation)
    {manager, conversation, owner}
  end

  defp subscribe(opts),
    do:
      :ok =
        PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

  defp assert_cancelled_event(run) do
    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^run,
                      root_run_id: ^run,
                      payload: %{status: :cancelled_before_start, persistence: persistence}
                    }},
                   2_000

    assert %{status: :confirmed, mode: :atomic, revision: revision} = persistence
    assert is_integer(revision) and revision > 0
    persistence
  end

  test "ETS indexes each live receipt and keeps its sibling's terminal" do
    table = __MODULE__.IndexedReceipts
    start_supervised!({Store.ETS, name: table})
    scope = {"tenant", "conversation"}
    {:ok, physical} = ExAgent.RuntimeIdentity.key("tenant", :agent, "conversation")
    now = System.system_time(:millisecond)
    expires = now + 86_400_000
    first = String.duplicate("a", 64)
    second = String.duplicate("b", 64)
    identity = %{"fingerprint" => first, "request_id" => "request", "run_id" => "run"}
    claim = {:claim, identity, 3}
    row = Map.put(identity, "expires", expires)
    assert {:ok, {:new, ^row}} = Store.ETS.turn_admission(table, scope, {expires, first}, claim)
    assert {:ok, {:new, ^row}} = Store.ETS.turn_admission(table, scope, {expires, second}, claim)

    assert {:ok, {:existing, cancelled}} =
             Store.ETS.turn_admission(
               table,
               scope,
               {expires, first},
               {:cancel, identity, :stopped}
             )

    assert cancelled["cancellation"] == %{"reason" => "stopped", "revision" => 2}

    assert {:ok, {:existing, ^cancelled}} =
             Store.ETS.turn_admission(table, scope, {expires, first}, :lookup)

    assert {:ok, {:existing, closed_second}} =
             Store.ETS.turn_admission(
               table,
               scope,
               {expires, second},
               {:cancel, identity, :cancelled}
             )

    assert closed_second["cancellation"] == %{"reason" => "cancelled", "revision" => 2}

    assert [{{:admission_receipt, ^physical, ^first}, ^expires, ^cancelled}] =
             :ets.lookup(table, {:admission_receipt, physical, first})

    assert [{{:admission_receipt, ^physical, ^second}, ^expires, ^closed_second}] =
             :ets.lookup(table, {:admission_receipt, physical, second})

    assert {:ok, {:existing, ^cancelled}} =
             Store.ETS.turn_admission(
               table,
               scope,
               {expires, first},
               {:cancel, identity, :cancelled}
             )

    assert {:error, :receipt_limit} =
             Store.ETS.turn_admission(
               table,
               scope,
               {expires, String.duplicate("c", 64)},
               put_elem(claim, 2, 2)
             )
  end

  test "an indexed ETS receipt expires with its watermark across a clock rewind" do
    table = :ets.new(:admission_expiry, [:ordered_set])
    digest = String.duplicate("a", 64)
    key = {10, digest}
    identity = %{"fingerprint" => digest, "request_id" => "r", "run_id" => "run"}
    claim = {:claim, identity, 1}

    access = fn key, action, now ->
      Store.ETS.Admissions.access(table, {:admission, "chat"}, key, action, fn -> now end)
    end

    assert {:ok, {:new, _}} = access.(key, claim, 1)
    assert {:ok, {:existing, terminal}} = access.(key, {:cancel, identity, :cancelled}, 2)
    assert {:ok, {:existing, ^terminal}} = access.(key, :lookup, 9)

    assert {:error, :idempotency_expired} =
             access.({10, String.duplicate("b", 64)}, :lookup, 10)

    assert :ets.lookup(table, {:admission_receipt, "chat", digest}) == []
    assert {:error, :idempotency_expired} = access.(key, claim, 9)
    assert {:ok, {:new, _}} = access.({12, digest}, claim, 11)
  end

  @tag :postgres
  test "Postgres prunes the expired receipt and commits the watermark before answering expiry" do
    opts =
      opts(self()) ++ [continuation: config(:durable), store: {Store.Postgres, ExAgent.TestRepo}]

    {:ok, scope} = ExAgent.RuntimeIdentity.key(opts[:namespace], :agent, opts[:agent_id])
    physical = "admission:" <> scope
    expired = {10, "not-previously-admitted"}
    old = String.duplicate("a", 64)
    live = String.duplicate("b", 64)
    row = %{"fingerprint" => old, "request_id" => "request", "run_id" => "run"}
    stale_expiry = 9
    live_expiry = System.system_time(:millisecond) + 86_400_000

    assert {:ok, _} =
             ExAgent.TestRepo.query(
               "INSERT INTO exagent_snapshots (key, data) VALUES ($1, $2)",
               [physical, Admission.encode_watermark(1, scope)]
             )

    for {suffix, expires} <- [{old, stale_expiry}, {live, live_expiry}] do
      ExAgent.TestRepo.query!(
        "INSERT INTO exagent_snapshots (key, data, admission_scope, admission_expires_at) VALUES ($1, $2, $3, $4)",
        [
          "admission_receipt:#{scope}:#{suffix}",
          Jason.encode!(Map.put(row, "expires", expires)),
          physical,
          expires
        ]
      )
    end

    server = start_supervised!({Server, opts})
    assert {:error, :idempotency_expired} = Server.receipt(server, expired)

    assert {:ok, %{rows: [[bytes]]}} =
             ExAgent.TestRepo.query("SELECT data FROM exagent_snapshots WHERE key = $1", [
               physical
             ])

    assert %{"version" => 1, "conversation" => ^scope, "floor" => floor} = Jason.decode!(bytes)
    assert floor >= elem(expired, 0)

    assert [[^live_expiry, stored]] =
             ExAgent.TestRepo.query!(
               "SELECT admission_expires_at, data FROM exagent_snapshots WHERE admission_scope = $1",
               [physical]
             ).rows

    assert Jason.decode!(stored) == Map.put(row, "expires", live_expiry)
  end

  @tag :postgres
  test "Postgres keeps a terminal, races one fresh claimant, and rejects a receipt rollback" do
    repo = ExAgent.TestRepo
    table = "indexed_admissions_#{System.unique_integer([:positive])}"
    :ok = Store.Postgres.migrate(repo, table)
    on_exit(fn -> repo.query!("DROP TABLE #{table}") end)
    config = {repo, table: table}
    scope = {"tenant", "conversation"}
    {:ok, encoded} = ExAgent.RuntimeIdentity.key("tenant", :agent, "conversation")
    physical = "admission:" <> encoded
    expires = System.system_time(:millisecond) + 86_400_000
    first = String.duplicate("a", 64)
    second = String.duplicate("b", 64)
    identity = %{"fingerprint" => first, "request_id" => "request", "run_id" => "run"}
    admitted = Map.put(identity, "expires", expires)

    assert {:ok, {:new, ^admitted}} =
             Store.Postgres.turn_admission(config, scope, {expires, first}, {:claim, identity, 2})

    assert {:ok, {:existing, cancelled}} =
             Store.Postgres.turn_admission(
               config,
               scope,
               {expires, first},
               {:cancel, identity, :stopped}
             )

    assert cancelled["cancellation"] == %{"reason" => "stopped", "revision" => 2}

    assert {:ok, {:existing, ^cancelled}} =
             Store.Postgres.turn_admission(config, scope, {expires, first}, :lookup)

    claim = fn ->
      Store.Postgres.turn_admission(config, scope, {expires, second}, {:claim, identity, 2})
    end

    a = Task.async(claim)
    b = Task.async(claim)

    assert Enum.sort([Task.await(a), Task.await(b)]) ==
             [{:ok, {:existing, admitted}}, {:ok, {:new, admitted}}]

    before =
      repo.query!("SELECT key, data, xmin::text FROM #{table} WHERE admission_scope = $1", [
        physical
      ]).rows
      |> Map.new(fn [key, bytes, xmin] -> {key, {Jason.decode!(bytes), xmin}} end)

    assert map_size(before) == 2

    assert {:error, :idempotency_conflict} =
             Store.Postgres.turn_admission(config, scope, {expires, second}, {
               :cancel,
               %{identity | "run_id" => "different-run"},
               :cancelled
             })

    assert {:ok, {:existing, new_terminal}} =
             Store.Postgres.turn_admission(
               config,
               scope,
               {expires, second},
               {:cancel, identity, :cancelled}
             )

    assert new_terminal["cancellation"] == %{"reason" => "cancelled", "revision" => 2}

    assert {:ok, {:existing, ^cancelled}} =
             Store.Postgres.turn_admission(config, scope, {expires, first}, :lookup)

    for [key, bytes, xmin] <-
          repo.query!("SELECT key, data, xmin::text FROM #{table} WHERE admission_scope = $1", [
            physical
          ]).rows,
        Jason.decode!(bytes) == cancelled do
      assert before[key] == {cancelled, xmin}
    end

    [down] = Store.Postgres.migration_sql(:down, version: 5, table: table)
    assert {:error, %{postgres: %{message: message}}} = repo.query(down, [])
    assert message =~ "still holds admission data"

    repo.query!("DELETE FROM #{table} WHERE key = $1", [physical])
    marker = "retention_subject:" <> ExAgent.Retention.Subject.key(encoded)

    assert [[^marker, "open", nil]] =
             repo.query!("SELECT key, data, admission_scope FROM #{table}").rows

    assert {:error, :idempotency_expired} =
             Store.Postgres.turn_admission(config, scope, {0, first}, :lookup)

    rows =
      repo.query!("SELECT key, data, admission_scope FROM #{table}").rows
      |> Map.new(fn [key, data, scope] -> {key, {data, scope}} end)

    assert %{^marker => {"open", nil}, ^physical => {watermark, nil}} = rows
    assert map_size(rows) == 2
    assert {:ok, _} = Admission.decode_watermark(watermark, encoded)
    assert {:error, %{postgres: %{message: ^message}}} = repo.query(down, [])
  end

  test "admission watermarks reject development layouts" do
    for version <- 1..3 do
      layout = %{"version" => version, "conversation" => "scope", "floor" => 1}
      layout = if version < 3, do: Map.put(layout, "entries", %{}), else: layout

      assert {:error, :invalid_record} =
               Admission.decode_watermark(Jason.encode!(layout), "scope")
    end

    assert {:ok, 1} = Admission.decode_watermark(Admission.encode_watermark(1, "scope"), "scope")
  end

  test "snapshot history restores but a missing process receipt cannot establish non-delivery" do
    opts = opts(self()) ++ [store: :ets]

    :ok =
      PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(opts[:agent_id], opts[:namespace]))

    {:ok, first} = Server.start_link(opts)
    key = Server.new_admission_key()
    submit = fn -> Server.send_message(first, "once", idempotency_key: key, queue: false) end

    assert {:ok, %{run_id: run_id}} = receipt = submit.()
    assert_receive {:effect, worker}, 2_000
    assert Server.receipt(first, key) == receipt
    assert submit.() == receipt
    send(worker, :release)
    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run_id}}, 2_000
    assert {:ok, [_, _] = history} = Server.history(first)
    :ok = GenServer.stop(first)

    restored = start_supervised!({Server, opts})
    assert {:ok, ^history} = Server.history(restored)
    assert {:error, :receipt_not_durable} = Server.receipt(restored, key)
    refute_received {:effect, _}
  end

  test "a fresh memory-only Server reports a missing volatile receipt and invalid keys fail before IO" do
    opts = opts(self())
    {:ok, first} = Server.start_link(opts)
    key = Server.new_admission_key()
    assert {:ok, _} = Server.send_message(first, "once", idempotency_key: key)
    GenServer.stop(first)
    {:ok, second} = Server.start_link(opts)
    assert {:error, :receipt_not_durable} = Server.receipt(second, key)

    assert_raise ArgumentError, ~r/idempotency_key/, fn ->
      Server.send_message(:absent, "once", idempotency_key: "bad")
    end

    assert_raise ArgumentError, ~r/idempotency_key/, fn ->
      Server.chat(:absent, "once", idempotency_key: key)
    end

    assert_raise ArgumentError, ~r/:queue/, fn ->
      Server.send_message(:absent, "once", queue: :idle)
    end

    GenServer.stop(second)
  end

  test "new_admission_key reports its positional integer TTL for invalid arguments" do
    for ttl <- [[], 0, 1.5, 4_294_967_296] do
      assert_raise ArgumentError,
                   ~r/Server\.new_admission_key\/1 expects an integer TTL.*milliseconds/,
                   fn ->
                     Server.new_admission_key(ttl)
                   end
    end
  end
end
