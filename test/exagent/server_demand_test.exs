defmodule ExAgent.ServerDemandTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Jobs, Message, Models.Test, PubSub, Runtime, Server, Store}
  alias ExAgent.Message.Part

  test "one notice survives 4,096 deltas and the terminal in a stalled reader's mailbox" do
    parent = self()
    text = String.duplicate("piece ", 4_095)

    wait = fn ->
      send(parent, {:draft_ready, self()})

      receive do
        :finish -> :ok
      after
        5_000 -> raise "test did not release the stream"
      end
    end

    response = Message.new_response([%Part.Text{content: text}], finish_reason: :stop)

    script =
      Test.stream(
        [commentary_delta: "Looking it up"] ++
          List.duplicate({:text_delta, "piece "}, 4_095) ++ [await: wait],
        {:finish, response}
      )

    server = server(%Test{script: [script, "Next reply"]}, event_buffer: [max_events: 8])
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)
    refute_received {:exagent_events_ready, ^server, _}

    chat = Task.async(fn -> Server.chat(server, "Stream", stream_text: true) end)
    assert_receive {:draft_ready, worker}, 10_000
    assert [{:exagent_events_ready, ^server, notice}] = notices(server)

    assert {:ok,
            %{
              draft: ^text,
              commentary: "Looking it up",
              active_run_id: id,
              status: :running,
              event_cursor: active,
              items: []
            }} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert is_binary(id)

    assert {:error, {:cursor_expired, ^active}} = Server.events_since(server, start)

    send(worker, :finish)
    assert {:ok, %{output: ^text}} = Task.await(chat)
    assert [{:exagent_events_ready, ^server, ^notice}] = notices(server)
    assert_receive {:exagent_events_ready, ^server, ^notice}

    assert {:error, {:cursor_expired, terminal}} =
             Server.events_since(server, start, notice: notice)

    assert {:ok,
            %{
              status: :idle,
              draft: nil,
              commentary: nil,
              active_run_id: nil,
              items: ["Stream", ^text],
              event_cursor: ^terminal
            }} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert {:ok, %{items: retained, cursor: ^terminal}} = Server.events_since(server, nil)
    assert length(retained) == 8
    assert %Event{type: :run_finished} = List.last(retained)
    refute_received {:exagent_events_ready, ^server, _}
    assert :ok = Server.ack_events(server, notice, terminal)

    assert {:ok, _} = Server.chat(server, "Next")
    assert_receive {:exagent_events_ready, ^server, next_notice}
    refute next_notice == notice
  end

  test "a batch stops at both limits and only its reader may acknowledge its notice" do
    server = server(%Test{})
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)
    assert {:ok, _} = Server.chat(server, "Batch", stream_text: true)
    assert [{:exagent_events_ready, ^server, notice}] = notices(server)
    assert :ok = Server.attach(server, self(), delivery: :demand)

    assert {:ok, %{items: [first | rest] = all, cursor: head}} =
             Server.events_since(server, start)

    bytes = :erlang.external_size([first])

    # An ordinary poll and a different process sending the same ref leave
    # the original notice outstanding.
    assert {:ok, %{items: [^first]}} = Server.events_since(server, start, max_bytes: bytes)
    parent = self()

    spawn(fn ->
      send(parent, {
        :foreign,
        Server.events_since(server, start, notice: notice),
        Server.ack_events(server, notice, head)
      })
    end)

    assert_receive {:foreign, {:error, :stale_notice}, {:error, :stale_notice}}
    assert [{:exagent_events_ready, ^server, ^notice}] = notices(server)

    assert_receive {:exagent_events_ready, ^server, ^notice}

    assert {:ok, %{items: [^first], cursor: after_first}} =
             batch =
             Server.events_since(server, start,
               notice: notice,
               limit: length(all),
               max_bytes: bytes
             )

    assert after_first == Event.cursor(first)
    refute_received {:exagent_events_ready, ^server, _}
    assert Server.events_since(server, start, notice: notice, limit: 1) == batch

    assert {:error, {:cursor_expired, ^head}} =
             Server.ack_events(server, notice, "another-emitter:1")

    assert {:error, {:cursor_expired, ^head}} =
             Server.ack_events(server, notice, head <> "0")

    assert :ok = Server.ack_events(server, notice, after_first)
    assert_receive {:exagent_events_ready, ^server, second_notice}
    assert second_notice != notice

    [second | after_second] = rest

    assert :ok = Server.ack_events(server, notice, after_first)
    assert {:error, :stale_notice} = Server.ack_events(server, notice, head)

    assert {:error, :stale_notice} =
             Server.events_since(server, after_first, notice: notice, limit: 1)

    assert {:error, {:cursor_expired, ^head}} = Server.ack_events(server, second_notice, start)

    refute_received {:exagent_events_ready, ^server, _}

    assert {:ok, %{items: [^second], cursor: cursor}} =
             Server.events_since(server, after_first, notice: second_notice, limit: 1)

    assert cursor == Event.cursor(second)
    assert :ok = Server.ack_events(server, second_notice, cursor)
    assert_receive {:exagent_events_ready, ^server, tail_notice}

    assert {:ok, %{items: ^after_second, cursor: ^head}} =
             Server.events_since(server, cursor, notice: tail_notice)

    assert head == Event.cursor(List.last(all))
    assert :ok = Server.ack_events(server, tail_notice, head)
    refute_received {:exagent_events_ready, ^server, _}
  end

  test "a timed-out read leaves the original notice pending and a lost ACK rearms once" do
    server = server(%Test{})
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)
    assert {:ok, _} = Server.chat(server, "Only turn")
    assert_receive {:exagent_events_ready, ^server, notice}

    :ok = :sys.suspend(server)

    try do
      assert {:error, :unavailable} =
               Server.events_since(server, start, notice: notice, limit: 1, timeout: 0)

      assert {:messages, inbox} = Process.info(server, :messages)
      assert Enum.any?(inbox, &match?({:"$gen_call", _, {:events_since, _, 1, _, ^notice}}, &1))
    after
      :ok = :sys.resume(server)
    end

    assert {:ok, %{items: [%Event{type: :run_started}], cursor: next}} =
             Server.events_since(server, start, notice: notice, limit: 1)

    refute_received {:exagent_events_ready, ^server, _}
    :ok = :sys.suspend(server)

    try do
      # A zero wait on a pinned PID still dispatches. A positive deadline can
      # expire during owner lookup and legitimately return :unavailable.
      assert {:error, :result_unconfirmed} = Server.ack_events(server, notice, next, timeout: 0)
      assert {:messages, inbox} = Process.info(server, :messages)
      assert Enum.any?(inbox, &match?({:"$gen_call", _, {:ack_events, ^notice, _}}, &1))
    after
      :ok = :sys.resume(server)
    end

    assert :ok = Server.ack_events(server, notice, next)
    assert_receive {:exagent_events_ready, ^server, next_notice}
    refute_received {:exagent_events_ready, ^server, _}

    assert {:ok, %{items: rest, cursor: head}} =
             Server.events_since(server, next, notice: next_notice)

    assert %Event{type: :run_finished} = List.last(rest)
    assert :ok = Server.ack_events(server, next_notice, head)
    refute_received {:exagent_events_ready, ^server, _}
  end

  test "a late reader gets every retained delta and terminal from its own namespace" do
    chunks = for n <- 1..78, do: "[#{n}]"
    text = Enum.join(chunks)
    response = Message.new_response([%Part.Text{content: text}], finish_reason: :stop)
    script = Test.stream(Enum.map(chunks, &{:text_delta, &1}), {:finish, response})

    left = server(%Test{script: [script]}, [namespace: "left", agent_id: "same"], :left)
    right = server(%Test{label: "other answer"}, [namespace: "right", agent_id: "same"], :right)
    assert :ok = Server.attach(left, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(left)
    assert {:ok, %{event_cursor: foreign}} = Server.history_page(right)

    assert {:ok, %{output: "other answer"}} =
             Server.chat(right, "Other prompt", stream_text: true)

    refute_received {:exagent_events_ready, _, _}
    assert {:ok, %{output: ^text}} = Server.chat(left, "Own prompt", stream_text: true)
    assert {:ok, %{event_cursor: head}} = Server.history_page(left)
    assert {:error, {:cursor_expired, ^head}} = Server.events_since(left, foreign)
    assert [{:exagent_events_ready, ^left, _}] = notices(left)

    assert_receive {:exagent_events_ready, ^left, notice}
    assert {:ok, %{items: first, cursor: next}} = Server.events_since(left, start, notice: notice)
    refute next == head
    assert :ok = Server.ack_events(left, notice, next)
    assert_receive {:exagent_events_ready, ^left, next_notice}

    assert {:ok, %{items: rest, cursor: ^head}} =
             Server.events_since(left, next, notice: next_notice)

    events = first ++ rest
    assert Enum.all?(events, &(&1.namespace == "left" and &1.agent_id == "same"))
    assert chunks == for(%Event{type: :text_delta, payload: %{text: chunk}} <- events, do: chunk)
    assert %Event{type: :run_finished, payload: %{output: ^text}} = List.last(events)
    assert :ok = Server.ack_events(left, next_notice, head)
    refute_received {:exagent_events_ready, _, _}
  end

  test "a replacement owner restores history, rejects old cursors and rearms demand for new turns" do
    start_supervised!({Store.ETS, name: __MODULE__})
    scope = Store.scoped({Store.ETS, __MODULE__}, "restart")
    opts = [agent_id: "thread", namespace: "restart", store: scope]
    original = server(%Test{label: "Before restart"}, opts, :original)
    assert :ok = Server.attach(original, self(), delivery: :demand)
    assert {:ok, _} = Server.chat(original, "First")
    assert {:ok, %{event_cursor: old_cursor}} = Server.history_page(original)
    assert_receive {:exagent_events_ready, ^original, old_notice}
    stop_supervised!(:original)

    restarted = server(%Test{label: "After restart"}, opts, :restarted)
    assert :ok = Server.attach(restarted, self(), delivery: :demand)

    assert {:ok, %{items: ["First", "Before restart"], draft: nil, event_cursor: cursor}} =
             Server.history_page(restarted, projection: :chat, include_draft: true)

    assert {:error, {:cursor_expired, ^cursor}} = Server.events_since(restarted, old_cursor)
    assert {:error, :stale_notice} = Server.ack_events(restarted, old_notice, old_cursor)

    assert {:ok, _} = Server.chat(restarted, "Second", stream_text: true)
    assert_receive {:exagent_events_ready, ^restarted, notice}

    assert {:ok, %{items: events, cursor: head}} =
             Server.events_since(restarted, cursor, notice: notice)

    assert %Event{type: :run_finished, payload: %{output: "After restart"}} = List.last(events)
    assert :ok = Server.ack_events(restarted, notice, head)

    assert {:ok, %{items: ["First", "Before restart", "Second", "After restart"]}} =
             Server.history_page(restarted, projection: :chat)
  end

  test "after a gap a guarded demand reader sees only the accepted replacement" do
    owner = self()

    validator = fn "hidden candidate", _ctx ->
      send(owner, {:validating, self()})

      receive do
        :accept -> {:ok, "Accepted replacement"}
      after
        5_000 -> {:error, :test_validator_not_released}
      end
    end

    response =
      Message.new_response([%Part.Text{content: "hidden candidate"}], finish_reason: :stop)

    script =
      Test.stream(
        [commentary_delta: "hidden narration", text_delta: "hidden candidate"],
        {:finish, response}
      )

    agent = ExAgent.new(model: %Test{script: [script]}, output_validators: [validator])
    server = start_supervised!({Server, agent: agent, event_buffer: [max_events: 1]})
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)
    turn = Task.async(fn -> Server.chat(server, "Request", stream_text: true) end)
    assert_receive {:validating, worker}, 3_000
    assert_receive {:exagent_events_ready, ^server, notice}
    assert {:error, {:cursor_expired, head}} = Server.events_since(server, start, notice: notice)

    assert {:ok,
            %{draft: nil, commentary: nil, items: [], output_guarded?: true, event_cursor: ^head}} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert :ok = Server.ack_events(server, notice, head)
    send(worker, :accept)
    assert {:ok, %{output: "Accepted replacement"}} = Task.await(turn)

    assert {:ok, %{draft: nil, items: ["Request", "Accepted replacement"]}} =
             Server.history_page(server, projection: :chat, include_draft: true)
  end

  test "a matching root terminal can remain readable after its keyed receipt expires" do
    agent_id = "expired-admission"
    server = server(%Test{label: "Confirmed"}, agent_id: agent_id, pubsub: :local)
    :ok = PubSub.subscribe(PubSub.normalize(:local), Event.agent_topic(agent_id))
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: cursor, emitter_id: emitter}} = Server.history_page(server)
    {expires, nonce} = key = Server.new_admission_key(1_000)
    request_id = "req_" <> nonce

    assert {:ok, %{request_id: ^request_id, run_id: run}} =
             Server.send_message(server, "Turn", request_id: request_id, idempotency_key: key)

    assert_receive {:exagent_event, %Event{type: :run_finished, run_id: ^run}}, 5_000
    assert_receive {:exagent_events_ready, ^server, notice}
    Process.sleep(max(expires - System.system_time(:millisecond) + 2, 0))
    assert {:error, :idempotency_expired} = Server.receipt(server, key)

    assert {:ok, %{items: events, cursor: head}} =
             Server.events_since(server, cursor, notice: notice)

    assert %Event{
             type: :run_finished,
             request_id: ^request_id,
             run_id: ^run,
             root_run_id: ^run,
             parent_run_id: nil,
             emitter_id: ^emitter
           } = List.last(events)

    assert :ok = Server.ack_events(server, notice, head)
  end

  test "a gap recovers conversation state after a failed turn without its terminal" do
    failed = Message.new_response([%Part.Text{content: "Partial answer"}], finish_reason: :length)
    server = server(%Test{script: [failed, "Second answer"]}, event_buffer: [max_events: 3])
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: cursor}} = Server.history_page(server)

    assert {:error, %ExAgent.RunError{reason: {:incomplete_response, :length}}} =
             Server.chat(server, "First request", request_id: "first")

    assert {:ok, _} = Server.chat(server, "Second request", request_id: "second")
    assert_receive {:exagent_events_ready, ^server, notice}
    assert {:error, {:cursor_expired, head}} = Server.events_since(server, cursor, notice: notice)

    assert {:ok,
            %{
              status: :idle,
              draft: nil,
              items: ["First request", "Second request", "Second answer"],
              event_cursor: ^head
            }} = Server.history_page(server, projection: :chat, include_draft: true)

    assert {:ok, %{items: latest}} = Server.events_since(server, nil)
    refute Enum.any?(latest, &match?(%Event{request_id: "first", type: :run_failed}, &1))
    assert :ok = Server.ack_events(server, notice, head)
  end

  test "an event too large for the requested batch is never silently consumed" do
    server = server(%Test{})
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)
    assert {:ok, _} = Server.chat(server, "Batch")
    assert_receive {:exagent_events_ready, ^server, notice}

    assert {:error, {:event_too_large, bytes}} =
             Server.events_since(server, start, notice: notice, max_bytes: 64)

    refute_received {:exagent_events_ready, ^server, _}

    assert {:ok, %{items: [%Event{type: :run_started}] = items, cursor: next}} =
             Server.events_since(server, start, notice: notice, max_bytes: bytes)

    assert :erlang.external_size(items) == bytes
    assert :ok = Server.ack_events(server, notice, next)
    assert_receive {:exagent_events_ready, ^server, _}

    assert :ok = Server.detach(server, self())
    assert {:ok, _} = Server.chat(server, "After detach")
    refute_received {:exagent_events_ready, ^server, _}
    assert {:ok, %{attachments: 0}} = Runtime.info(server)
  end

  test "a gap recovers a Jobs notice turn and its scoped admission receipt" do
    topic = Event.agent_topic("jobs-demand", "team")

    server =
      server(%Test{label: "Job transcript"},
        agent_id: "jobs-demand",
        namespace: "team",
        pubsub: :local,
        event_buffer: [max_events: 1]
      )

    :ok = PubSub.subscribe(PubSub.normalize(:local), topic)
    :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)

    job = %Jobs.Job{
      id: "job",
      name: "check",
      result: "private",
      status: :succeeded,
      finished_at: DateTime.utc_now()
    }

    assert :ok = Jobs.notify_server(server, job)

    assert_receive {:exagent_event,
                    %Event{type: :run_finished, run_id: run_id, request_id: "job"}},
                   5_000

    assert_receive {:exagent_events_ready, ^server, notice}
    assert {:error, {:cursor_expired, head}} = Server.events_since(server, start, notice: notice)

    assert {:ok, %{event_cursor: ^head, draft: nil, items: [activity, "Job transcript"]}} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert {:job_notice, %Part.JobNotice{job_id: "job", status: :succeeded}} = activity

    assert {:ok, %{status: :admitted, run_id: ^run_id, request_id: "job"}} =
             Server.receipt(server, Jobs.notification_key(job))

    assert {:ok, %{items: [], cursor: ^head}} = Server.events_since(server, head)
    assert :ok = Server.ack_events(server, notice, head)
  end

  test "validation fails before dispatch and a disabled buffer cannot arm a reader" do
    server = server(%Test{}, event_buffer: false)
    assert {:error, :event_buffer_disabled} = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{attachments: 0}} = Runtime.info(server)
    assert :ok = Server.attach(server, self())

    for opts <- [[delivery: :push], [delivery: :demand, delivery: :none]] do
      assert_raise ArgumentError, ~r/:delivery/, fn -> Server.attach(server, self(), opts) end
    end

    for opts <- [
          [limit: 0],
          [max_bytes: 63],
          [notice: nil],
          [ack: make_ref()],
          [limit: 1, limit: 2]
        ] do
      assert_raise ArgumentError, ~r/Server.events_since/, fn ->
        Server.events_since(server, nil, opts)
      end
    end

    assert_raise ArgumentError, ~r/invalid event cursor/, fn ->
      Server.ack_events(server, make_ref(), nil)
    end

    assert_raise ArgumentError, ~r/Server.ack_events/, fn ->
      Server.ack_events(server, nil, "emitter:0")
    end

    assert_raise ArgumentError, ~r/:include_draft/, fn ->
      Server.history_page(server, include_draft: :yes)
    end
  end

  defp notices(server) do
    {:messages, messages} = Process.info(self(), :messages)
    for {:exagent_events_ready, ^server, _} = notice <- messages, do: notice
  end

  defp server(model, opts \\ [], id \\ Server) do
    start_supervised!({Server, [agent: ExAgent.new(model: model)] ++ opts}, id: id)
  end
end
