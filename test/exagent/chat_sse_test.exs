defmodule ExAgent.Chat.SSETest do
  use ExUnit.Case, async: true

  import Plug.Conn, only: [get_req_header: 2, get_resp_header: 2, put_req_header: 3]
  alias ExAgent.{Chat.SSE, Message, Models.Test, Runtime, Server}

  test "each request is authorized and an encoded key joins retries, receipts and cancellation" do
    test = self()

    wait = fn ->
      send(test, {:model_started, self()})

      receive do
        :finish -> "First reply"
      end
    end

    owner = server([wait, "Never called"])
    key = encoded_key()
    config = config(owner)

    assert %{status: 401} = SSE.call(Plug.Test.conn(:get, "/chat"), config)

    assert %{status: 401} =
             SSE.call(Plug.Test.conn(:post, "/chat", %{"prompt" => "Other"}), config)

    assert %{status: 401} = SSE.call(Plug.Test.conn(:delete, "/chat?run_id=other"), config)
    assert %{status: 400} = request(config, :post, "/chat", %{"prompt" => "No key"})
    assert %{status: 400} = request(config, :get, "/chat", nil, [{"idempotency-key", "bad"}])

    assert %{status: 202, resp_body: first} = post(config, encoded_key(), "First")
    assert_receive {:model_started, worker}, 5_000

    try do
      assert %{"run_id" => active} = Jason.decode!(first)
      assert %{status: 202, resp_body: body} = post(config, key, "Wait in queue")
      assert %{"run_id" => queued, "status" => "admitted"} = Jason.decode!(body)
      assert active != queued
      assert %{status: 202, resp_body: ^body} = post(config, key, "Wait in queue")
      assert %{status: 409} = post(config, key, "Different prompt")
      assert %{status: 200, resp_body: ^body} = request(config, :get, "/chat", nil, headers(key))
      refute body =~ key

      assert %{status: 202, resp_body: cancellation} =
               request(config, :delete, "/chat?run_id=#{queued}")

      assert %{"run_id" => ^queued, "status" => "acknowledged"} = Jason.decode!(cancellation)
      assert {:ok, [%{run_id: ^active, status: :running}]} = Server.turns(owner)

      assert %{status: 200, resp_body: cancelled} =
               request(config, :get, "/chat", nil, headers(key))

      assert %{"run_id" => ^queued, "status" => "cancelled_before_start"} =
               Jason.decode!(cancelled)

      assert %{status: 200, resp_body: ^cancelled} = post(config, key, "Wait in queue")
    after
      send(worker, :finish)
    end
  end

  test "Last-Event-ID replays every retained page before publishing a snapshot" do
    deltas = [commentary_delta: "Narration"] ++ List.duplicate({:text_delta, "draft "}, 80)
    final = Message.new_response([%Message.Part.Text{content: "Accepted"}], finish_reason: :stop)
    owner = server([Test.stream(deltas, {:finish, final})])
    config = config(owner)
    assert {:ok, %{event_cursor: cursor}} = Server.history_page(owner)
    assert {:ok, %{output: "Accepted"}} = Server.chat(owner, "Prompt", stream_text: true)
    assert {:ok, %{event_cursor: head}} = Server.history_page(owner)

    send(self(), {:exagent_events_ready, owner, make_ref()})
    response = request(config, :get, "/chat", nil, [{"last-event-id", cursor}])
    assert response.status == 200
    assert get_resp_header(response, "content-type") == ["text/event-stream; charset=utf-8"]
    assert get_resp_header(response, "x-accel-buffering") == ["no"]
    frames = frames(response)
    assert length(Enum.filter(frames, &(elem(&1, 1) == "text_delta"))) == 80

    assert {_, "commentary_delta", %{"text" => "Narration"}} =
             Enum.find(frames, &(elem(&1, 1) == "commentary_delta"))

    assert {^head, "snapshot", %{"rows" => [%{"text" => "Prompt"}, %{"text" => "Accepted"}]}} =
             List.last(frames)

    assert {:ok, %{attachments: 0}} = Runtime.info(owner)

    assert [{^head, "snapshot", _}] =
             frames(request(config, :get, "/chat", nil, [{"last-event-id", head}]))
  end

  test "a fresh snapshot carries the last failed turn without private error details" do
    error = %ExAgent.RequestError{provider: :test, status: 503, reason: "private cause"}
    script = Test.stream([text_delta: "partial"], {:error, error})
    owner = server([script])
    config = config(owner)
    assert {:error, %ExAgent.RunError{partial: %{run_id: id}}} = Server.chat(owner, "Prompt")

    response = request(config, :get, "/chat")

    assert [
             {_, "snapshot",
              %{
                "status" => "failed",
                "draft" => "",
                "failure" => %{
                  "run_id" => ^id,
                  "error" => %{
                    "type" => "run",
                    "diagnostic" => %{"type" => "request_error", "status" => 503}
                  }
                }
              }}
           ] = frames(response)

    refute response.resp_body =~ "private cause"
  end

  test "expired, replacement and malformed cursors have distinct recovery paths" do
    owner = server(["Accepted"], event_buffer: [max_events: 1])
    config = config(owner)
    assert {:ok, %{event_cursor: cursor}} = Server.history_page(owner)
    assert {:ok, _} = Server.chat(owner, "Earlier")
    assert {:ok, %{event_cursor: head}} = Server.history_page(owner)

    for start <- [cursor, "previous_emitter:0"] do
      assert [{^head, "snapshot", %{"rows" => [%{}, %{"text" => "Accepted"}]}}] =
               frames(request(config, :get, "/chat", nil, [{"last-event-id", start}]))
    end

    assert %{status: 400} = request(config, :get, "/chat", nil, [{"last-event-id", "malformed"}])
    assert {:ok, %{attachments: 0}} = Runtime.info(owner)
  end

  test "the authenticated SSE view keeps protected answer and narration private" do
    result =
      Message.new_response([%Message.Part.Text{content: "Private candidate"}],
        finish_reason: :stop
      )

    script =
      Test.stream(
        [
          commentary_delta: "Private narration",
          text_delta: "Private candidate",
          thinking_delta: "Private reasoning"
        ],
        {:finish, result}
      )

    agent =
      ExAgent.new(
        model: %Test{script: [script]},
        output_validators: [fn _output, _ctx -> {:ok, "Accepted"} end]
      )

    owner = start_supervised!({Server, agent: agent, agent_id: "chat", namespace: "tenant"})
    assert {:ok, %{event_cursor: cursor}} = Server.history_page(owner)
    assert {:ok, %{output: "Accepted"}} = Server.chat(owner, "Prompt", stream_text: true)

    response = request(config(owner), :get, "/chat", nil, [{"last-event-id", cursor}])

    assert {_, "snapshot", %{"output_guarded" => true, "rows" => [_, %{"text" => "Accepted"}]}} =
             List.last(frames(response))

    refute response.resp_body =~ "Private"
    refute response.resp_body =~ "text_delta"
    refute response.resp_body =~ "commentary_delta"
  end

  defp server(script, opts \\ []) do
    defaults = [
      agent: ExAgent.new(model: %Test{script: script}),
      agent_id: "chat",
      namespace: "tenant"
    ]

    start_supervised!({Server, Keyword.merge(defaults, opts)})
  end

  defp config(owner) do
    SSE.init(
      stream_timeout: 200,
      heartbeat_ms: 100,
      authorize: fn conn ->
        if get_req_header(conn, "authorization") == ["local-test"],
          do: {:ok, owner},
          else: {:error, :unauthorized}
      end
    )
  end

  defp encoded_key, do: Server.new_admission_key() |> Server.encode_admission_key()
  defp headers(key), do: [{"idempotency-key", key}]

  defp post(config, key, prompt) do
    request(config, :post, "/chat", Jason.encode!(%{prompt: prompt}), [
      {"content-type", "application/json"} | headers(key)
    ])
  end

  defp request(config, method, path, body \\ nil, headers \\ []) do
    conn = Plug.Test.conn(method, path, body) |> put_req_header("authorization", "local-test")

    conn =
      Enum.reduce(headers, conn, fn {key, value}, conn -> put_req_header(conn, key, value) end)

    SSE.call(conn, config)
  end

  defp frames(response) do
    for "id: " <> part <- String.split(response.resp_body, "\n\n", trim: true) do
      [id, "event: " <> type, "data: " <> json] = String.split(part, "\n")
      {id, type, Jason.decode!(json)}
    end
  end
end
