defmodule ExAgent.ServerDemandTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Event, Jobs, Message, Models.Test, PubSub, Runtime, Server}
  alias ExAgent.Message.Part

  test "one notice survives 4,096 deltas and the terminal in a stalled reader's mailbox" do
    parent = self()
    text = String.duplicate("piece ", 4_096)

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
        List.duplicate({:text_delta, "piece "}, 4_096) ++ [await: wait],
        {:finish, response}
      )

    server = server(%Test{script: [script, "Next reply"]}, event_buffer: [max_events: 8])
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)
    refute_received {:exagent_events_ready, ^server, _}

    chat = Task.async(fn -> Server.chat(server, "Stream", stream_text: true) end)
    assert_receive {:draft_ready, worker}, 10_000
    assert [{:exagent_events_ready, ^server, notice}] = notices(server)

    assert {:ok, %{draft: ^text, status: :running, event_cursor: active, items: []}} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert {:error, {:cursor_expired, ^active}} = Server.events_since(server, start)

    send(worker, :finish)
    assert {:ok, %{output: ^text}} = Task.await(chat)
    assert [{:exagent_events_ready, ^server, ^notice}] = notices(server)
    assert_receive {:exagent_events_ready, ^server, ^notice}
    assert {:error, {:cursor_expired, terminal}} = Server.events_since(server, start, ack: notice)

    assert {:ok, %{status: :idle, draft: nil, items: ["Stream", ^text], event_cursor: ^terminal}} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert {:ok, %{items: retained, cursor: ^terminal}} = Server.events_since(server, nil)
    assert length(retained) == 8
    assert %Event{type: :run_finished} = List.last(retained)
    refute_received {:exagent_events_ready, ^server, _}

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
    assert {:ok, %{items: [first | rest] = all}} = Server.events_since(server, start)
    bytes = :erlang.external_size([first])

    # An ordinary poll and a different process sending the same ref leave
    # the original notice outstanding.
    assert {:ok, %{items: [^first]}} = Server.events_since(server, start, max_bytes: bytes)
    parent = self()
    spawn(fn -> send(parent, Server.events_since(server, start, ack: notice, limit: 1)) end)
    assert_receive {:ok, %{items: [^first]}}
    assert [{:exagent_events_ready, ^server, ^notice}] = notices(server)

    assert_receive {:exagent_events_ready, ^server, ^notice}

    assert {:ok, %{items: [^first], cursor: after_first}} =
             Server.events_since(server, start, ack: notice, limit: length(all), max_bytes: bytes)

    assert after_first == Event.cursor(first)
    assert_receive {:exagent_events_ready, ^server, second_notice}
    assert second_notice != notice

    [second | after_second] = rest

    assert {:ok, %{items: [^second]}} =
             Server.events_since(server, after_first, ack: notice, limit: 1)

    refute_received {:exagent_events_ready, ^server, _}

    assert {:ok, %{items: [^second], cursor: cursor}} =
             Server.events_since(server, after_first, ack: second_notice, limit: 1)

    assert cursor == Event.cursor(second)
    assert_receive {:exagent_events_ready, ^server, tail_notice}

    assert {:ok, %{items: ^after_second, cursor: head}} =
             Server.events_since(server, cursor, ack: tail_notice)

    assert head == Event.cursor(List.last(all))
    refute_received {:exagent_events_ready, ^server, _}
  end

  test "an event too large for the requested batch is never silently consumed" do
    server = server(%Test{})
    assert :ok = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{event_cursor: start}} = Server.history_page(server)
    assert {:ok, _} = Server.chat(server, "Batch")
    assert_receive {:exagent_events_ready, ^server, notice}

    assert {:error, {:event_too_large, bytes}} =
             Server.events_since(server, start, ack: notice, max_bytes: 64)

    refute_received {:exagent_events_ready, ^server, _}

    assert {:ok, %{items: [%Event{type: :run_started}] = items}} =
             Server.events_since(server, start, max_bytes: bytes)

    assert :erlang.external_size(items) == bytes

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
    assert {:error, {:cursor_expired, head}} = Server.events_since(server, start, ack: notice)

    assert {:ok, %{event_cursor: ^head, draft: nil, items: [activity, "Job transcript"]}} =
             Server.history_page(server, projection: :chat, include_draft: true)

    assert {:job_notice, %Part.JobNotice{job_id: "job", status: :succeeded}} = activity

    assert {:ok, %{status: :admitted, run_id: ^run_id, request_id: "job"}} =
             Server.receipt(server, Jobs.notification_key(job))

    assert {:ok, %{items: [], cursor: ^head}} = Server.events_since(server, head)
  end

  test "validation fails before dispatch and a disabled buffer cannot arm a reader" do
    server = server(%Test{}, event_buffer: false)
    assert {:error, :event_buffer_disabled} = Server.attach(server, self(), delivery: :demand)
    assert {:ok, %{attachments: 0}} = Runtime.info(server)
    assert :ok = Server.attach(server, self())

    for opts <- [[delivery: :push], [delivery: :demand, delivery: :none]] do
      assert_raise ArgumentError, ~r/:delivery/, fn -> Server.attach(server, self(), opts) end
    end

    for opts <- [[limit: 0], [max_bytes: 63], [ack: nil], [limit: 1, limit: 2]] do
      assert_raise ArgumentError, ~r/Server.events_since/, fn ->
        Server.events_since(server, nil, opts)
      end
    end

    assert_raise ArgumentError, ~r/:include_draft/, fn ->
      Server.history_page(server, include_draft: :yes)
    end
  end

  defp notices(server) do
    {:messages, messages} = Process.info(self(), :messages)
    for {:exagent_events_ready, ^server, _} = notice <- messages, do: notice
  end

  defp server(model, opts \\ []) do
    start_supervised!({Server, [agent: ExAgent.new(model: model)] ++ opts})
  end
end
