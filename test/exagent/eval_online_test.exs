defmodule ExAgent.EvalOnlineTest do
  use ExUnit.Case, async: true

  alias ExAgent.{CheckpointError, Eval, Event, Message, Permissions, RequestError, Server}
  alias ExAgent.{PubSub, Session, Store, Tool}
  alias ExAgent.Eval.Online
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.Test
  alias ExAgent.Session.Participant
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.Test.NativeOTLPReceiver, as: Receiver

  @result [:exagent, :eval, :online, :result]
  @discard [:exagent, :eval, :online, :discard]
  @delivery [:exagent, :eval, :online, :delivery]

  defmodule Reviewer do
    @behaviour ExAgent.Model
    defstruct [:owner, :reply]
    @impl true
    def model_name(_), do: "online-test-reviewer"
    @impl true
    def system(_), do: "test"
    @impl true
    def profile(_), do: %ExAgent.ModelProfile{}

    @impl true
    def request(model, messages, settings, _) do
      send(model.owner, {:review, self(), List.last(messages).parts, settings.max_tokens})

      case model.reply do
        :down ->
          {:error, %RequestError{provider: :test, reason: "reviewer-private-diagnostic"}}

        :wait ->
          receive do
            :release_review -> {:ok, answer("VERDICT: PASS"), model}
          end

        text ->
          {:ok, answer(text), model}
      end
    end

    defp answer(text) do
      Message.new_response([%Part.Text{content: text}],
        finish_reason: :stop,
        usage: Usage.normalized(%{input_tokens: 9, output_tokens: nil, total_cost: 0.01})
      )
    end
  end

  defmodule FailingSnapshot do
    def load_agent_snapshot(table, key), do: Store.ETS.load_agent_snapshot(table, key)
    def save_agent_snapshot(_, _), do: {:error, :save_failed}
  end

  setup do
    owner = self()
    scope = "online-#{System.unique_integer([:positive])}"
    handler = {__MODULE__, scope}

    :ok =
      :telemetry.attach_many(handler, [@result, @discard, @delivery], &__MODULE__.deliver/4, {
        scope,
        owner
      })

    on_exit(fn -> :telemetry.detach(handler) end)
    %{scope: scope}
  end

  def deliver(event, _, %{scope: scope} = result, {scope, owner}),
    do: send(owner, {List.last(event), result})

  def deliver(_, _, _, _), do: :ok

  test "a suspended queue admits a bounded number of concurrent offers and remembers duplicates",
       %{scope: scope} do
    evaluator = Eval.evaluator("closure", &(&1.result.status == :succeeded))
    {pid, queue} = queue(scope, evaluator, capacity: 2)
    :sys.suspend(pid)

    receipts =
      try do
        outcomes = Enum.map(1..8, fn _ -> run() end)
        [first | _] = outcomes

        duplicate =
          1..16
          |> Task.async_stream(fn _ -> Online.offer(queue, {:run, first}) end)
          |> Enum.frequencies()

        assert duplicate == %{{:ok, {:ok, :enqueued}} => 1, {:ok, {:ok, :duplicate}} => 15}

        replies =
          outcomes
          |> Task.async_stream(&Online.offer(queue, {:run, &1}))
          |> Enum.map(fn {:ok, result} -> result end)

        assert Enum.frequencies(replies) == %{
                 {:ok, :duplicate} => 1,
                 {:ok, :enqueued} => 1,
                 {:error, :full} => 6
               }

        assert {:messages, mailbox} = Process.info(pid, :messages)
        assert Enum.count(mailbox, &(&1 == :work)) == 1
        outcomes
      after
        :sys.resume(pid)
      end

    assert_receive {:result, %{label: "pass", grading: nil, id: first}}
    assert_receive {:result, %{label: "pass", id: second}}
    refute first == second
    assert {:ok, :duplicate} = Online.offer(queue, {:run, hd(receipts)})
    refute_receive {:result, _}
  end

  test "an active evaluation counts against capacity and does not hold the target", %{
    scope: scope
  } do
    owner = self()

    evaluator =
      Eval.evaluator("wait", fn _ ->
        send(owner, {:grading, self()})

        receive do
          :finish_grading -> true
        end
      end)

    {_, queue} = queue(scope, evaluator, capacity: 1)
    assert {:ok, :enqueued} = Online.offer(queue, {:run, run()})
    assert_receive {:grading, grader}

    assert {:ok, %ExAgent.Result{status: :succeeded, output: "target-private-answer"}} =
             next = run()

    assert {:error, :full} = Online.offer(queue, {:run, next})
    send(grader, :finish_grading)
    assert_receive {:result, %{label: "pass"}}
  end

  test "an occupied slot with a stale free entry is rejected and can still be reused", %{
    scope: scope
  } do
    {pid, %{table: table} = queue} =
      queue(scope, Eval.evaluator("slot-reuse", fn _ -> true end), capacity: 1)

    first = {:run, {:ok, %{run_id: first_id}} = run()}
    next = {:run, {:ok, %{run_id: next_id}} = run()}
    :sys.suspend(pid)

    try do
      assert [free] = :ets.lookup(table, {:free, 0})
      assert {:ok, :enqueued} = Online.offer(queue, first)
      assert [] == :ets.lookup(table, {:free, 0})
      # Recreate the index state after a producer dies just after insert_new.
      :ets.insert(table, free)

      assert {:ok, :duplicate} = Online.offer(queue, first)
      assert {:error, :invalid_response_id} = Online.offer(queue, next, response_id: :invalid)
      assert {:error, :full} = Online.offer(queue, next)
      assert [] == :ets.lookup(table, {:free, 0})
    after
      :sys.resume(pid)
    end

    assert_receive {:result, %{run_id: ^first_id}}
    assert {:ok, :enqueued} = offer_until_idle(queue, next)
    assert_receive {:result, %{run_id: ^next_id}}
    assert {:ok, :duplicate} = Online.offer(queue, first)
  end

  test "sampling is explicit and the evaluator identity includes scope and version", %{
    scope: scope
  } do
    evaluator = Eval.evaluator("status", fn _ -> true end)
    outcome = run()
    {_, disabled} = queue(scope, evaluator, sample_rate: 0.0)
    assert {:ok, :not_sampled} = Online.offer(disabled, {:run, outcome})
    {_, one} = queue(scope, evaluator)
    {_, two} = queue(scope, evaluator, version: "2")
    assert {:ok, :enqueued} = Online.offer(one, {:run, outcome})
    assert {:ok, :enqueued} = Online.offer(two, {:run, outcome})
    assert_receive {:result, %{evaluator_version: "1", id: one_id}}
    assert_receive {:result, %{evaluator_version: "2", id: two_id}}
    refute one_id == two_id

    owner = self()

    {_, other} =
      queue("other-" <> scope, evaluator,
        otel: fn logs ->
          send(owner, {:other, logs})
          :ok
        end
      )

    assert {:ok, :enqueued} = Online.offer(other, {:run, outcome})
    assert_receive {:other, logs}
    other_id = logs |> record() |> attributes() |> Map.fetch!("exagent.evaluation.id")
    refute other_id == %{"stringValue" => one_id}
  end

  test "the queue can reuse the offline evaluator's version", %{scope: scope} do
    evaluator = Eval.evaluator("status", fn _ -> true end, version: "rubric-1")
    pid = start_supervised!({Online, scope: scope, evaluator: evaluator, sample_rate: 1.0})

    assert {:ok, :enqueued} = Online.offer(Online.handle(pid), {:run, run()})
    assert_receive {:result, %{evaluator_version: "rubric-1"}}

    for version <- ["", 1, String.duplicate("v", 513), <<255>>] do
      assert_raise ArgumentError, ~r/version/, fn ->
        Eval.evaluator("status", fn _ -> true end, version: version)
      end
    end
  end

  test "the durable resolver requires the effective evaluator version", %{scope: scope} do
    evaluator = Eval.evaluator("status", fn _ -> true end, version: "rubric-1")
    ref = %{"id" => "status", "version" => "rubric-1"}
    policy = %{"id" => "grading", "version" => "1"}

    assert {:ok, _, %{definition: ^ref}, _} =
             Online.Durable.resolve(scope, ref, evaluator, policy)

    other = %{ref | "version" => "rubric-2"}

    assert_raise ArgumentError, ~r/evaluator/, fn ->
      Online.Durable.resolve(scope, other, evaluator, policy)
    end

    assert {:ok, _, %{definition: ^other}, _} =
             Online.Durable.resolve(scope, other, evaluator, policy, version: "rubric-2")
  end

  test "default content never reaches the reviewer or exports", %{scope: scope} do
    owner = self()

    {_, queue} =
      queue(scope, judge("VERDICT: PASS"),
        otel: fn log ->
          send(owner, {:otel, log})
          :ok
        end
      )

    assert {:ok, :enqueued} =
             Online.offer(queue, {:run, run()},
               content: %{
                 input: "private-input",
                 output: "private-output",
                 transcript: "private-tool"
               }
             )

    assert_receive {:result, %{score: nil, label: "skip", error: nil, grading: nil} = result}
    assert_receive {:otel, logs}
    refute_receive {:review, _, _, _}
    refute inspect(result) =~ "private-"
    refute Jason.encode!(logs) =~ "private-"
  end

  test "judge receives only authorized text and keeps its budget and usage separate", %{
    scope: scope
  } do
    evaluator = judge("reason-private-details\nVERDICT: PASS")
    {_, queue} = queue(scope, evaluator, content: true, judge_max_tokens: 64)
    assert {:ok, target} = outcome = run()

    assert {:ok, :enqueued} =
             Online.offer(queue, {:run, outcome},
               content: %{output: "allowed-answer", input: "allowed-task"}
             )

    assert_receive {:review, _, parts, 64}
    assert %Part.User{content: prompt} = List.last(parts)
    assert prompt =~ "allowed-answer"
    assert prompt =~ "allowed-task"
    refute prompt =~ "target-private"

    assert_receive {:result,
                    %{
                      score: 1.0,
                      label: "pass",
                      error: nil,
                      grading: %{
                        "input_tokens" => 9,
                        "output_tokens" => nil,
                        "input_coverage" => "complete",
                        "output_coverage" => "unknown",
                        "requests" => 1,
                        "request_coverage" => "complete",
                        "quality" => "normalized"
                      }
                    } = result}

    assert target.request_count == 1
    refute inspect(result) =~ "reason-private"
    refute inspect(result) =~ "allowed-answer"
    refute_receive {:review, _, _, _}
  end

  test "a down judge and invalid verdict are grading failures without another model request", %{
    scope: scope
  } do
    for reply <- [:down, "not a verdict"] do
      {_, queue} = queue(scope, judge(reply), content: true)
      assert {:ok, target} = outcome = run()

      assert {:ok, :enqueued} =
               Online.offer(queue, {:run, outcome}, content: %{output: "approved"})

      assert_receive {:review, _, _, _}

      assert_receive {:result,
                      %{score: nil, error: "evaluator_failed", grading: grading} = result}

      assert grading["requests"] == 1
      assert target.status == :succeeded
      refute inspect(result) =~ "reviewer-private-diagnostic"
      refute_receive {:review, _, _, _}
    end
  end

  test "a blocked judge times out with unknown usage and the slot is released", %{scope: scope} do
    {_, queue} = queue(scope, judge(:wait), capacity: 1, content: true, timeout_ms: 200)
    assert {:ok, :enqueued} = Online.offer(queue, {:run, run()}, content: %{output: "ok"})
    assert_receive {:review, reviewer, _, _}
    monitor = Process.monitor(reviewer)

    assert_receive {:result,
                    %{
                      error: "timeout",
                      grading: %{"requests" => nil, "request_coverage" => "unknown"}
                    }},
                   1_000

    assert_receive {:DOWN, ^monitor, :process, ^reviewer, _}
    assert {:ok, :enqueued} = offer_until_idle(queue, {:run, run()})
    assert_receive {:result, %{label: "skip"}}
  end

  test "exports a correlated OTLP log and safe tool identity from a real Server terminal", %{
    scope: scope
  } do
    {:ok, receiver} = Receiver.start_link()
    url = "http://127.0.0.1:#{Receiver.port(receiver)}/v1/logs"
    evaluator = Eval.tool_called("lookup", times: 1, status: :succeeded)

    server = start_supervised!({Server, agent: tool_agent(self()), namespace: scope})

    assert {:ok, %ExAgent.Result{run_id: run_id, output: "target-private-answer"}} =
             Server.chat(server, "target-private-task")

    assert_receive :target_effect
    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    assert %Event{} = terminal = Enum.find(events, &(&1.type == :run_finished))
    evidence = Enum.filter(events, &(&1.type == :tool_call_finished))
    assert [%{payload: %{tool: "lookup", call_ref: call_ref}}] = evidence

    span = :otel_tracer.from_remote_span(257, 127, 1)
    token = :otel_ctx.attach(:otel_tracer.set_current_span(%{}, span))

    {export_logs, trace_context} =
      try do
        documented_exporter(url)
      after
        :otel_ctx.detach(token)
      end

    {_, queue} = queue(scope, evaluator, otel: export_logs)

    assert {:ok, :enqueued} =
             Online.offer(queue, {:server, terminal},
               tools: {:complete, evidence},
               trace_context: trace_context
             )

    assert_receive {:result,
                    %{
                      projection_version: 1,
                      id: evaluation_id,
                      run_id: ^run_id,
                      score: 1.0,
                      tools: [%{"tool" => "lookup", "call_ref" => ^call_ref}]
                    } = result}

    assert_receive {:native_otlp_request, ^receiver, handler,
                    %{method: :POST, path: "/v1/logs", body: body}},
                   2_000

    Receiver.reply(handler, 200, "{}")

    assert_receive {:delivery, %{id: ^evaluation_id, projection_version: 1, status: :dispatched}},
                   2_000

    log = body |> Jason.decode!() |> record()
    assert log["eventName"] == "gen_ai.evaluation.result"
    assert log["traceId"] == Base.encode16(<<257::128>>, case: :lower)
    assert log["spanId"] == Base.encode16(<<127::64>>, case: :lower)
    assert log["flags"] == 1
    assert attributes(log)["gen_ai.evaluation.score.value"] == %{"doubleValue" => 1.0}
    assert attributes(log)["gen_ai.evaluation.name"] == %{"stringValue" => "tool_called:lookup"}
    assert attributes(log)["exagent.evaluation.id"] == %{"stringValue" => evaluation_id}
    assert attributes(log)["exagent.evaluation.projection_version"] == %{"intValue" => "1"}
    assert attributes(log)["exagent.evaluation.version"] == %{"stringValue" => "1"}
    assert body =~ call_ref
    refute body =~ "provider-private-id"
    refute body =~ "target-private"
    refute inspect(result) =~ "target-private"
    refute_receive :target_effect
    refute_received {:discard, _}
  end

  test "C7 evaluation exports the original references when a provider ID is reused", %{
    scope: scope
  } do
    owner = self()
    store = Store.scoped({Store.ETS, Store.ETS}, scope)
    permissions = [permissions: Permissions.new!(default: :ask)]
    reviewer = [actor: :host, authorize: fn :host, _, _ -> {:ok, "reviewer"} end]

    server =
      start_supervised!(
        {Server,
         agent: tool_agent(owner, 2),
         agent_id: "reused-provider-id",
         namespace: scope,
         store: store,
         continuation: continuation()}
      )

    assert {:ok, %{status: :paused}} = Server.chat(server, "go", permissions)
    assert {:ok, [first]} = Server.pending(server)
    assert {:ok, %{status: :approved}} = Server.decide(server, first, :approve, reviewer)
    assert {:ok, %{status: :paused}} = Server.resume(server, permissions)
    assert {:ok, [second]} = Server.pending(server)
    assert first.call_id == second.call_id
    assert first.run_id == second.run_id
    assert first.approval_id != second.approval_id
    refute first.call_ref == second.call_ref

    assert {:ok, %{status: :approved}} = Server.decide(server, second, :deny, reviewer)
    assert {:ok, %{status: :succeeded, continuation: ref}} = Server.resume(server, permissions)
    assert_received :target_effect
    refute_received :target_effect

    assert {:ok, %{items: events}} = Server.events_since(server, nil)

    assert [{first.call_ref, :succeeded}, {second.call_ref, :denied}] ==
             for(
               %Event{type: :tool_call_finished, payload: payload} <- events,
               do: {payload.call_ref, payload.status}
             )

    {_, queue} =
      queue(scope, Eval.tool_called("lookup", status: :succeeded),
        store: store,
        otel: fn log ->
          send(owner, {:otel, log})
          :ok
        end
      )

    assert {:ok, :enqueued} = Online.offer(queue, {:continuation, ref})
    assert_receive {:result, %{label: "pass", tools_complete: false, tools: tools}}

    assert Map.new(tools, &{&1["call_ref"], &1["status"]}) ==
             %{first.call_ref => "succeeded", second.call_ref => "denied"}

    assert_receive {:otel, log}
    encoded = Jason.encode!(log)
    assert encoded =~ first.call_ref and encoded =~ second.call_ref
    refute encoded =~ first.call_id
  end

  test "the documented OTLP callback reports a 503 as unconfirmed", %{scope: scope} do
    {:ok, receiver} = Receiver.start_link()
    {export_logs, _} = documented_exporter("http://127.0.0.1:#{Receiver.port(receiver)}/v1/logs")
    owner = self()

    exporter = fn request ->
      reply = export_logs.(request)
      send(owner, {:export_reply, reply})
      reply
    end

    {_, queue} =
      queue(scope, Eval.evaluator("finished", &(&1.result.status == :succeeded)), otel: exporter)

    terminal = {:run, run()}
    assert {:ok, :enqueued} = Online.offer(queue, terminal)
    assert_receive {:result, %{id: id, score: 1.0}}, 2_000

    assert_receive {:native_otlp_request, ^receiver, handler, %{method: :POST, path: "/v1/logs"}},
                   2_000

    Receiver.reply(handler, 503, "{}")

    assert_receive {:export_reply, {:error, {:collector_http_status, 503}}}, 2_000

    assert_receive {:delivery, %{id: ^id, status: :delivery_unconfirmed, projection_version: 1}},
                   2_000

    refute_received {:discard, _}
    assert {:ok, :duplicate} = Online.offer(queue, terminal)
  end

  test "an exporter timeout leaves the grade and reports unconfirmed delivery once", %{
    scope: scope
  } do
    owner = self()

    {_, queue} =
      queue(scope, Eval.evaluator("finished", fn _ -> true end),
        otel: fn _ ->
          send(owner, {:exporting, self()})
          Process.sleep(:infinity)
        end,
        timeout_ms: 200
      )

    terminal = {:run, run()}
    assert {:ok, :enqueued} = Online.offer(queue, terminal)
    assert_receive {:result, %{id: id, score: 1.0}}
    assert_receive {:exporting, exporter}
    monitor = Process.monitor(exporter)
    assert_receive {:delivery, %{id: ^id, status: :delivery_unconfirmed}}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^exporter, _}
    assert {:ok, :duplicate} = Online.offer(queue, terminal)
    refute_received {:discard, _}
    refute_received {:delivery, _}
  end

  test "result and delivery run in one bounded task and a stalled handler cannot repeat delivery",
       %{scope: scope} do
    owner = self()
    terminal = {:run, {:ok, %{run_id: run_id}} = run()}
    handler = {__MODULE__, :publication, scope}

    :ok =
      :telemetry.attach_many(handler, [@result, @delivery], &__MODULE__.publication/4, {
        scope,
        run_id,
        owner
      })

    on_exit(fn -> :telemetry.detach(handler) end)

    {_, queue} =
      queue(scope, Eval.evaluator("publication", fn _ -> true end),
        capacity: 1,
        timeout_ms: 500,
        otel: fn _ ->
          send(owner, {:publishing, :export, self()})
          :ok
        end
      )

    assert {:ok, :enqueued} = Online.offer(queue, terminal)
    assert_receive {:publishing, :result, publisher}
    assert_receive {:publishing, :export, ^publisher}
    assert_receive {:publishing, :delivery, ^publisher}
    monitor = Process.monitor(publisher)
    assert_receive {:DOWN, ^monitor, :process, ^publisher, :killed}, 2_000
    assert {:ok, :enqueued} = offer_until_idle(queue, {:run, run()}, 400)
    refute_received {:publishing, :delivery, _}
    refute_received {:discard, _}
  end

  def publication(event, _, %{scope: scope, run_id: run_id}, {scope, run_id, owner}) do
    send(owner, {:publishing, List.last(event), self()})
    if event == @delivery, do: Process.sleep(:infinity)
  end

  def publication(_, _, _, _), do: :ok

  defp documented_exporter(url) do
    snippet = DocumentationSnippet.block("docs/guides/testing.md", "### Export evaluation logs")

    {{trace_context, bindings}, diagnostics} =
      Code.with_diagnostics(fn -> DocumentationSnippet.eval(snippet, url: url) end)

    assert diagnostics == []
    {Keyword.fetch!(bindings, :export_logs), trace_context}
  end

  test "rejects a Server checkpoint failure and accepts a confirmed stream terminal", %{
    scope: scope
  } do
    {_, queue} = queue(scope, Eval.evaluator("finished", &(&1.result.status == :succeeded)))

    server =
      start_supervised!(
        {Server, agent: target(), namespace: scope, store: {FailingSnapshot, ExAgent.Store.ETS}}
      )

    assert {:error, %CheckpointError{}} = error = Server.chat(server, "private")
    assert {:error, :unconfirmed_terminal} = Online.offer(queue, {:server, error})
    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    terminal = Enum.find(events, &(&1.type == :run_failed))
    assert terminal.payload.persistence.status == :unconfirmed
    assert {:error, :unconfirmed_terminal} = Online.offer(queue, {:server, terminal})

    assert {:error, :scope_mismatch} =
             Online.offer(queue, {:server, %{terminal | namespace: "other"}})

    assert {:result, result} = target() |> ExAgent.run_stream("private") |> Enum.at(-1)
    assert {:ok, :enqueued} = Online.offer(queue, {:run, {:ok, result}})
    assert_receive {:result, %{run_id: id, label: "pass"}} when id == result.run_id
    refute_received {:delivery, _}
  end

  test "accepts the native acknowledgement from Session.chat", %{scope: scope} do
    {_, queue} = queue(scope, Eval.evaluator("finished", &(&1.result.status == :succeeded)))

    session =
      start_supervised!(
        {Session,
         namespace: scope,
         participants: [Participant.new(id: "worker", kind: :agent, ref: target())]}
      )

    assert {:ok, "worker"} = Session.start(session)
    assert {:ok, %{run_id: id}} = reply = Session.chat(session, "worker", "private", [])
    assert {:ok, :enqueued} = Online.offer(queue, {:session, reply})

    assert_receive {:result,
                    %{run_id: ^id, source: "session", run_status: "succeeded", label: "pass"}}

    assert {:error, :unconfirmed_terminal} =
             Online.offer(queue, {:session, {:error, :result_unconfirmed}})
  end

  test "grades a confirmed queued cancellation with a reserved run ID", %{scope: scope} do
    owner = self()

    gate = fn ->
      send(owner, :started)
      Process.sleep(:infinity)
    end

    agent = ExAgent.new(model: %Test{script: [gate]})

    server =
      start_supervised!(
        {Server, agent: agent, namespace: scope, agent_id: "queue", pubsub: :local}
      )

    :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic("queue", scope))

    {_, queue} =
      queue(
        scope,
        Eval.evaluator("queued_cancel", &(&1.result.status == :cancelled_before_start))
      )

    assert {:ok, %{run_id: active}} =
             Server.send_message(server, "active", idempotency_key: Server.new_admission_key())

    assert_receive :started

    assert {:ok, %{run_id: queued}} =
             Server.send_message(server, "queued", idempotency_key: Server.new_admission_key())

    assert {:ok, %{run_id: unkeyed_run}} = Server.send_message(server, "unkeyed")
    :ok = GenServer.stop(server)

    assert_receive {:exagent_event,
                    %Event{type: :server_request_cancelled, run_id: ^active} = stopped}

    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^queued,
                      payload: %{
                        status: :cancelled_before_start,
                        persistence: %{status: :confirmed}
                      }
                    } = cancelled}

    # An unkeyed admission also reserves its run, so its confirmed
    # cancellation before start is a gradable terminal too.
    assert_receive {:exagent_event,
                    %Event{
                      type: :server_request_cancelled,
                      run_id: ^unkeyed_run,
                      payload: %{status: :cancelled_before_start}
                    } = unkeyed}

    for event <- [stopped, put_in(cancelled.payload.persistence.status, :unconfirmed)] do
      assert {:error, :unconfirmed_terminal} = Online.offer(queue, {:server, event})
    end

    assert {:error, :scope_mismatch} =
             Online.offer(queue, {:server, %{cancelled | namespace: "other"}})

    assert {:ok, :enqueued} = Online.offer(queue, {:server, Event.strip_content(cancelled)})

    assert_receive {:result,
                    %{run_id: ^queued, run_status: "cancelled_before_start", label: "pass"}}

    assert {:ok, :enqueued} = Online.offer(queue, {:server, Event.strip_content(unkeyed)})

    assert_receive {:result,
                    %{run_id: ^unkeyed_run, run_status: "cancelled_before_start", label: "pass"}}

    refute_received {:exagent_event, %Event{type: :run_started, run_id: ^queued}}
  end

  test "waits for exact C7 evidence and an acknowledged Session turn without replay", %{
    scope: scope
  } do
    origin = "origin-" <> scope
    store = Store.scoped({Store.ETS, Store.ETS}, origin)
    {_, queue} = queue(scope, Eval.tool_called("lookup"), store: store)
    permissions = Permissions.new!(default: :ask)

    server =
      start_supervised!(
        {Server,
         agent: tool_agent(self()),
         agent_id: "conversation",
         namespace: origin,
         store: store,
         continuation: continuation()}
      )

    session =
      start_supervised!(
        {Session,
         namespace: origin,
         store: store,
         participants: [Participant.new(id: "worker", kind: :agent, ref: server)],
         continuations: %{"worker" => %{store: store, id: "conversation"}}}
      )

    assert {:ok, "worker"} = Session.start(session)

    assert {:ok, %{status: :paused, continuation: ref}} =
             pause =
             Server.chat(server, "target-private-task", permissions: permissions)

    assert {:error, :unconfirmed_terminal} = Online.offer(queue, {:server, pause})

    assert {:error, :scope_mismatch} =
             Online.offer(queue, {:continuation, Map.put(ref, :namespace, scope)})

    assert {:ok, :enqueued} = Online.offer(queue, {:continuation, ref})
    assert_receive {:discard, %{reason: :unconfirmed_terminal, projection_version: 1}}
    refute_receive :target_effect, 20

    {:ok, %{record: record}} = Server.continuation(server, diagnostics: true)
    [{id, approval}] = Map.to_list(record["execution"]["progress"]["approvals"])

    assert {:ok, _} =
             ExAgent.Test.Review.server_decide(server, :approve,
               record_id: record["record_id"],
               revision: record["revision"],
               operation_id: "allow",
               approval_id: id,
               payload_hash: approval["payload_hash"],
               actor: :host,
               authorize: fn :host, :approve, _ -> {:ok, "host"} end
             )

    assert {:ok, %{status: :succeeded, continuation: final_ref}} =
             Server.resume(server, permissions: permissions)

    assert_receive :target_effect
    assert {:ok, %{reference: witness}} = Session.continuation(session, "worker")

    assert {:error, :unconfirmed_terminal} =
             Online.offer(
               queue,
               {:session, {:error, :result_unconfirmed}, {:continuation, witness}}
             )

    assert {:ok, _, _} =
             reply =
             Session.complete_turn(session, "worker", witness, fn _ -> %{"done" => true} end)

    assert {:ok, :enqueued} = Online.offer(queue, {:session, reply, {:continuation, witness}})

    assert_receive {:result,
                    %{
                      label: "pass",
                      source: "session",
                      tools_complete: false,
                      tools: [%{"tool" => "lookup"}]
                    }}

    assert {:ok, :duplicate} = Online.offer(queue, {:continuation, final_ref})
    refute_receive :target_effect
  end

  defp target, do: ExAgent.new(model: %Test{label: "target-private-answer"})
  defp run, do: ExAgent.run(target(), "target-private-task")

  defp judge(reply) do
    Eval.judge(model: %Reviewer{owner: self(), reply: reply}, criteria: "criterion")
  end

  defp queue(scope, evaluator, opts \\ []) do
    opts =
      Keyword.merge([scope: scope, evaluator: evaluator, version: "1", sample_rate: 1.0], opts)

    pid = start_supervised!({Online, opts}, id: make_ref())
    {pid, Online.handle(pid)}
  end

  defp tool_agent(owner, batch_count \\ 1) do
    tool =
      Tool.new(
        name: "lookup",
        parameters_json_schema: %{"type" => "object"},
        takes_ctx: false,
        call: fn _ ->
          send(owner, :target_effect)
          "target-private-tool-result"
        end
      )

    call = %Part.ToolCall{
      tool_name: "lookup",
      tool_call_id: "provider-private-id",
      args: %{"value" => "target-private-args"}
    }

    script = List.duplicate({:tool_calls, [call]}, batch_count) ++ ["target-private-answer"]
    ExAgent.new(model: %Test{script: script}, tools: [tool])
  end

  defp continuation do
    %{
      durability: :ephemeral,
      lease_ms: 60_000,
      expires_at: nil,
      definition: %{"id" => "agent", "version" => "1"},
      policy: %{"id" => "policy", "version" => "1"},
      model_ref: %{"id" => "model", "version" => "1"},
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => n} -> {:ok, %{model | index: n}} end
      }
    }
  end

  defp offer_until_idle(queue, terminal, attempts \\ 20)
  defp offer_until_idle(_, _, 0), do: {:error, :full}

  defp offer_until_idle(queue, terminal, attempts) do
    case Online.offer(queue, terminal) do
      {:error, :full} ->
        Process.sleep(5)
        offer_until_idle(queue, terminal, attempts - 1)

      other ->
        other
    end
  end

  defp record(%{"resourceLogs" => [%{"scopeLogs" => [%{"logRecords" => [log]}]}]}), do: log
  defp attributes(log), do: Map.new(log["attributes"], &{&1["key"], &1["value"]})
end
