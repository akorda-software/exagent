defmodule ExAgent.Chat.SSETest do
  use ExUnit.Case, async: true

  import Plug.Conn, only: [get_req_header: 2, get_resp_header: 2, put_req_header: 3]

  alias ExAgent.{
    Chat.SSE,
    Message,
    Models.Test,
    Permissions,
    Runtime,
    Server,
    Store,
    TestRepo,
    Tool
  }

  alias ExAgent.Continuation.{ApprovalRequest, DeferredCall}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Test.{MCPInputFixture, Synchronization}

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

  test "POST uses trusted per-turn dependencies and permissions for keyed admission" do
    parent = self()

    tool =
      Tool.new(
        name: "lookup",
        takes_ctx: true,
        call: fn ctx, _ ->
          send(parent, {:effect, ctx.deps.actor})
          "lookup result"
        end
      )

    agent =
      ExAgent.new(
        model: %Test{script: [calls([tool]), "First", calls([tool]), "Second"]},
        tools: [tool]
      )

    owner = start_supervised!({Server, agent: agent, agent_id: "chat", namespace: "tenant"})

    config =
      config(owner,
        run_options: fn conn ->
          {actor, policy} = conn.assigns.turn
          [deps: %{actor: actor}, permissions: Permissions.new!(default: policy)]
        end
      )

    body = %{"prompt" => "Check", "deps" => %{"actor" => "forged"}, "permissions" => "allow"}
    key = encoded_key()
    allowed = post_conn(body, key, {:alice, :allow})
    denied = post_conn(body, key, {:bob, :deny})
    assert %{status: 202, resp_body: receipt} = SSE.call(allowed, config)
    assert_receive {:effect, :alice}, 5_000
    assert %{status: 202, resp_body: ^receipt} = SSE.call(allowed, config)
    assert %{status: 409} = SSE.call(denied, config)
    assert %{status: 202} = SSE.call(post_conn(body, encoded_key(), {:bob, :deny}), config)
    Synchronization.await_state(owner, &(&1.status == :idle and :queue.is_empty(&1.pending)))
    refute_received {:effect, _}
    assert {_, "snapshot", %{"rows" => rows}} = List.last(frames(request(config, :get, "/chat")))
    assert %{"text" => "Second"} = List.last(rows)
  end

  test "SSE upserts observed child activity and preserves the final summary after eviction" do
    child = ExAgent.new(model: %Test{label: "Private child reply"})

    tool =
      Tool.new(
        name: "delegate",
        takes_ctx: true,
        call: fn ctx, _ ->
          {:ok, _} = ExAgent.run_child(ctx, child, "Private child prompt")
          "Settled"
        end
      )

    agent = ExAgent.new(model: %Test{script: [calls([tool]), "Accepted"]}, tools: [tool])

    for {label, limit} <- [{"retained", 64}, {"evicted", 1}] do
      owner =
        start_supervised!(
          {Server,
           agent: agent, agent_id: label, namespace: "tenant", event_buffer: [max_events: limit]}
        )

      config = config(owner, run_options: fn _conn -> [child_events: :all] end)
      assert {:ok, %{event_cursor: cursor}} = Server.history_page(owner)
      assert %{status: 202, resp_body: body} = post(config, encoded_key(), "Prompt")
      assert %{"run_id" => root} = Jason.decode!(body)
      Synchronization.await_state(owner, &(&1.status == :idle and :queue.is_empty(&1.pending)))
      response = request(config, :get, "/chat", nil, [{"last-event-id", cursor}])
      frames = frames(response)

      assert {head, "snapshot", %{"activities" => [activity]}} = List.last(frames)
      refute head == cursor

      assert %{
               "id" => child_id,
               "kind" => "child_run",
               "parent_run_id" => ^root,
               "status" => "succeeded"
             } =
               activity

      if label == "retained" do
        assert [
                 {_, "activity",
                  %{"run_id" => ^root, "activity" => %{"id" => ^child_id, "status" => "running"}}},
                 {_, "activity", %{"run_id" => ^root, "activity" => ^activity}}
               ] = Enum.filter(frames, &(elem(&1, 1) == "activity"))
      else
        assert [{^head, "snapshot", _}] = frames
      end

      assert [{^head, "snapshot", %{"activities" => [^activity]}}] =
               frames(request(config, :get, "/chat"))

      refute response.resp_body =~ "Private child"
    end
  end

  for backend <- [:ets, :postgres] do
    if backend == :postgres, do: @tag(:postgres)

    test "SSE reads C7 controls after replacement and restores the active draft on #{backend}" do
      test = self()

      approve =
        Tool.new(
          name: "review",
          requires_approval: true,
          call: fn _, _ ->
            send(test, :approved_effect)
            "effect done"
          end
        )

      at = System.system_time(:millisecond) + 60_000

      timer =
        Tool.new(
          name: "wait",
          requires_deferral: true,
          call: fn _, _ -> {:defer, %{"private" => "timer data"}, kind: :timer, wake_at: at} end
        )

      wait = fn ->
        send(test, {:resumed_draft, self()})

        receive do
          :finish -> :ok
        after
          5_000 -> raise "test did not release the resumed stream"
        end
      end

      final =
        Message.new_response([%Message.Part.Text{content: "Accepted"}], finish_reason: :stop)

      streamed =
        Test.stream(
          [commentary_delta: "Working", text_delta: "Draft", await: wait],
          {:finish, final}
        )

      agent =
        ExAgent.new(
          model: %Test{script: [calls([approve, timer]), streamed]},
          tools: [approve, timer]
        )

      {store, mode} = continuation_store(unquote(backend))
      namespace = ExAgent.Run.new_id("sse")
      store = Store.scoped(store, namespace)
      cfg = MCPInputFixture.options(store, mode, "chat")[:continuation]

      opts = [
        agent: agent,
        agent_id: "chat",
        namespace: namespace,
        store: store,
        continuation: Map.drop(cfg, [:id, :store])
      ]

      owner = start_supervised!({Server, opts})
      assert {:ok, %{event_cursor: initial}} = Server.history_page(owner)
      assert {:ok, %{status: :paused, run_id: root}} = Server.chat(owner, "Prompt")
      assert {:ok, items} = Server.pending(owner)
      assert [approval] = Enum.filter(items, &is_struct(&1, ApprovalRequest))
      assert [deferral] = Enum.filter(items, &is_struct(&1, DeferredCall))
      %{approval_id: approval_id, call_ref: approval_ref} = approval
      %{deferral_id: deferral_id, call_ref: deferral_ref} = deferral
      refute_received :approved_effect

      replay = request(config(owner), :get, "/chat", nil, [{"last-event-id", initial}])

      assert [
               {_, "approval_requested", %{"run_id" => ^root, "pending" => pending}}
             ] = Enum.filter(frames(replay), &(elem(&1, 1) == "approval_requested"))

      assert [
               %{
                 "id" => ^approval_id,
                 "call_ref" => ^approval_ref,
                 "kind" => "approval",
                 "tool" => "review"
               },
               %{
                 "id" => ^deferral_id,
                 "call_ref" => ^deferral_ref,
                 "kind" => "deferred",
                 "deferral_kind" => "timer",
                 "wake_at" => ^at
               }
             ] = pending

      assert {old_cursor, "snapshot", %{"status" => "paused"}} = List.last(frames(replay))
      refute replay.resp_body =~ "timer data"
      refute replay.resp_body =~ "continuation"
      refute replay.resp_body =~ "operation_id"
      stop_supervised!({:exagent_server, "chat"})
      owner = start_supervised!({Server, opts})
      config = config(owner)
      fresh = request(config, :get, "/chat", nil, [{"last-event-id", old_cursor}])

      assert [
               {reopened_cursor, "snapshot",
                %{
                  "status" => "paused",
                  "approvals" => [%{"approval_id" => ^approval_id, "call_ref" => ^approval_ref}],
                  "deferrals" => [
                    %{
                      "id" => ^deferral_id,
                      "call_ref" => ^deferral_ref,
                      "kind" => "timer",
                      "tool" => "wait",
                      "wake_at" => ^at
                    }
                  ]
                }}
             ] = frames(fresh)

      assert reopened_cursor != old_cursor
      refute fresh.resp_body =~ "timer data"
      assert {:ok, reopened_items} = Server.pending(owner)
      approval = Enum.find(reopened_items, &is_struct(&1, ApprovalRequest))
      auth = [actor: :host, authorize: fn :host, _, _ -> {:ok, "reviewer"} end]
      assert {:ok, %{status: :pending}} = Server.decide(owner, approval, :approve, auth)
      assert {:ok, [deferral]} = Server.pending(owner)

      assert {:ok, %{continuation: reference}} =
               Server.supply_result(owner, deferral, {:succeeded, "ready"}, [tool: timer] ++ auth)

      resumed = Task.async(fn -> Server.resume(owner, reference, stream_text: true) end)
      assert_receive :approved_effect, 5_000
      assert_receive {:resumed_draft, worker}, 5_000
      live = request(config, :get, "/chat")

      assert [
               {active, "snapshot",
                %{
                  "status" => "running",
                  "active_run_id" => ^root,
                  "draft" => "Draft",
                  "commentary" => "Working",
                  "approvals" => [],
                  "deferrals" => []
                }}
             ] = frames(live)

      send(worker, :finish)
      assert {:ok, %{run_id: ^root, output: "Accepted"}} = Task.await(resumed)
      replay = frames(request(config, :get, "/chat", nil, [{"last-event-id", active}]))

      assert {_, "run_finished", %{"run_id" => ^root}} =
               Enum.find(replay, &(elem(&1, 1) == "run_finished"))

      assert {_, "snapshot", %{"draft" => "", "rows" => [_, %{"text" => "Accepted"}]}} =
               List.last(replay)

      controls =
        request(config, :get, "/chat", nil, [{"last-event-id", reopened_cursor}])
        |> frames()
        |> Enum.filter(&(elem(&1, 1) in ["approval_decided", "deferred_result_supplied"]))

      assert [
               {_, "approval_decided",
                %{
                  "approval_id" => ^approval_id,
                  "call_ref" => ^approval_ref,
                  "action" => "approve"
                }},
               {_, "deferred_result_supplied",
                %{
                  "deferral_id" => ^deferral_id,
                  "call_ref" => ^deferral_ref,
                  "status" => "succeeded"
                }}
             ] = controls

      refute_received :approved_effect
    end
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

  defp config(owner, opts \\ []) do
    SSE.init(
      [
        stream_timeout: 200,
        heartbeat_ms: 100,
        authorize: fn conn ->
          if get_req_header(conn, "authorization") == ["local-test"],
            do: {:ok, owner},
            else: {:error, :unauthorized}
        end
      ] ++ opts
    )
  end

  defp continuation_store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__})
    {{Store.ETS, __MODULE__}, :ephemeral}
  end

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up()
  end

  defp continuation_store(:postgres) do
    schema = "sse_#{System.unique_integer([:positive])}"
    TestRepo.query!("CREATE SCHEMA #{schema}")
    on_exit(fn -> TestRepo.query!("DROP SCHEMA #{schema} CASCADE") end)

    opts = Keyword.take(TestRepo.config(), [:hostname, :port, :database, :username, :password])
    start_supervised!({Repo, opts ++ [log: false, parameters: [search_path: schema]]})
    assert :ok = Ecto.Migrator.up(Repo, 1, Migration, log: false)
    {{Store.Postgres, Repo}, :durable}
  end

  defp calls(tools) do
    {:tool_calls,
     Enum.map(tools, &%ToolCall{tool_name: &1.name, tool_call_id: &1.name, args: %{}})}
  end

  defp encoded_key, do: Server.new_admission_key() |> Server.encode_admission_key()
  defp headers(key), do: [{"idempotency-key", key}]

  defp post(config, key, prompt) do
    request(config, :post, "/chat", Jason.encode!(%{prompt: prompt}), [
      {"content-type", "application/json"} | headers(key)
    ])
  end

  defp post_conn(body, key, turn) do
    Plug.Test.conn(:post, "/chat", body)
    |> put_req_header("authorization", "local-test")
    |> put_req_header("idempotency-key", key)
    |> Plug.Conn.assign(:turn, turn)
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
