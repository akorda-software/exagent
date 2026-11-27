defmodule ExAgent.ChatTest do
  use ExUnit.Case, async: true

  alias ExAgent.{Chat, Event, Message, Models.Test, Server}
  alias ExAgent.Continuation.ApprovalRequest
  alias ExAgent.Message.Part.JobNotice
  alias ExAgent.Server.Draft

  test "folding each replay partition yields the same root drafts and ignores covered events" do
    chat = view()

    events = [
      event(1, :server_request_queued, run: "queued"),
      event(2, :run_started),
      delta(3, :text_delta, "Hel"),
      delta(4, :commentary_delta, "Looking"),
      delta(5, :text_delta, "child", run: "child", parent: "turn"),
      delta(6, :commentary_delta, "foreign", namespace: "other"),
      delta(7, :text_delta, "stale", emitter: "old"),
      delta(8, :text_delta, "lo"),
      delta(9, :thinking_delta, "private"),
      delta(10, :commentary_delta, " it up")
    ]

    complete = reduce(chat, events, 10)
    assert Chat.draft(complete) == "Hello"
    assert Chat.draft(complete, :commentary) == "Looking it up"
    assert complete.cursor == "owner:10"

    assert [%{run_id: "turn", status: :running}, %{run_id: "queued", status: :queued}] =
             complete.turns

    for cut <- 0..length(events) do
      {prefix, suffix} = Enum.split(events, cut)
      assert chat |> reduce(prefix, cut) |> reduce(prefix ++ suffix, 10) == complete
    end

    assert Chat.reduce(complete, %{items: events, cursor: "replacement:10"}) == complete
    assert reduce(complete, events, 7) == complete
  end

  test "guard policy is checked at both the snapshot and each delta" do
    guarded =
      view(
        status: :running,
        active_run_id: "turn",
        draft: "hidden",
        commentary: "hidden",
        output_guarded?: true
      )

    historical =
      event(1, :commentary_delta, payload: %{text: "old guarded delta", output_guarded?: true})

    unmarked = event(2, :text_delta, payload: %{text: "no display evidence"})
    allowed = [delta(3, :text_delta, "answer"), delta(4, :commentary_delta, "narration")]

    guarded = reduce(guarded, [historical, unmarked | allowed], 4)
    assert Chat.draft(guarded) == ""
    assert Chat.draft(guarded, :commentary) == ""

    revised = view(status: :running, active_run_id: "turn")
    revised = reduce(revised, [historical, unmarked | allowed], 4)
    assert Chat.draft(revised) == "answer"
    assert Chat.draft(revised, :commentary) == "narration"
  end

  test "activity follows the active tree and is cleared across a replacement page" do
    chat = view()

    events = [
      event(1, :run_started),
      event(2, :run_started, run: "child", parent: "turn"),
      event(3, :run_started, run: "grandchild", parent: "child", root: "turn"),
      event(4, :run_started, run: "unrelated", parent: "elsewhere"),
      event(5, :run_started, run: "foreign", parent: "turn", namespace: "other"),
      event(6, :run_started, run: "stale", parent: "turn", emitter: "other"),
      event(7, :child_run_stopped, run: "child", parent: "turn", payload: %{status: :cancelled}),
      event(8, :run_finished),
      event(9, :run_started, run: "late-child", parent: "turn")
    ]

    complete = reduce(chat, events, 9)

    assert complete.activities == [
             %{kind: :child_run, id: "child", parent_run_id: "turn", status: :cancelled},
             %{kind: :child_run, id: "grandchild", parent_run_id: "child", status: :unknown}
           ]

    for cut <- 0..length(events) do
      assert chat |> reduce(Enum.take(events, cut), cut) |> reduce(events, 9) == complete
    end

    {refreshed, _} = Chat.apply_page(complete, page(event_cursor: "owner:9"))
    assert refreshed.activities == complete.activities
    {replaced, _} = Chat.apply_page(complete, page(emitter_id: "new", event_cursor: "new:0"))
    assert replaced.activities == []
    assert reduce(complete, [event(10, :run_started, run: "next")], 10).activities == []
  end

  test "guarded pages and events expose reviewed drafts across a remount" do
    guarded =
      view(
        status: :running,
        active_run_id: "turn",
        output_guarded?: true,
        stream_checked?: true,
        draft: "reviewed ",
        commentary: "checked"
      )

    events = [
      event(1, :text_delta, payload: %{text: "hidden", output_guarded?: true}),
      event(2, :text_delta,
        payload: %{text: "tail", output_guarded?: true, stream_checked?: true}
      )
    ]

    guarded = reduce(guarded, events, 2)
    assert Chat.draft(guarded) == "reviewed tail"
    assert Chat.draft(guarded, :commentary) == "checked"

    terminal = reduce(guarded, [event(3, :run_failed)], 3)
    assert Chat.draft(terminal) == ""
    assert Chat.draft(terminal, :commentary) == ""
  end

  test "overflow is sticky for its channel until the next root turn" do
    text = String.duplicate("x", Draft.max_bytes())
    chat = view(status: :running, active_run_id: "turn", commentary: text)
    chat = reduce(chat, [delta(1, :commentary_delta, "!"), delta(2, :text_delta, "safe")], 2)
    assert Chat.draft(chat, :commentary) == :omitted
    assert Chat.draft(chat) == "safe"

    chat = reduce(chat, [event(3, :run_finished), event(4, :run_started, run: "next")], 4)
    assert chat.active_run_id == "next"
    assert Chat.draft(chat) == ""
    assert Chat.draft(chat, :commentary) == ""
  end

  test "a queued cancellation leaves the active draft and only confirmed evidence settles it" do
    chat =
      reduce(
        view(),
        [
          event(1, :run_started),
          delta(2, :commentary_delta, "narration"),
          event(3, :server_request_queued, run: "queued")
        ],
        3
      )

    for {persistence, expected} <- [
          {%{mode: :atomic, status: :unconfirmed, revision: 1}, :unconfirmed},
          {%{mode: :atomic, status: :confirmed, revision: 0}, :unconfirmed},
          {%{mode: :atomic, status: :confirmed, revision: 2}, :cancelled_before_start}
        ] do
      event =
        event(4, :server_request_cancelled,
          run: "queued",
          payload: %{status: :cancelled_before_start, persistence: persistence}
        )

      changed = reduce(chat, [event], 4)
      assert changed.cancellation == %{run_id: "queued", status: expected}
      assert changed.status == :running
      assert Chat.draft(changed, :commentary) == "narration"

      assert Enum.any?(changed.turns, &(&1.status == :cancellation_unconfirmed)) ==
               (expected == :unconfirmed)

      assert Chat.cancellation_evidence(changed, "queued", [event]) ==
               if(expected == :unconfirmed, do: nil, else: expected)
    end
  end

  test "an uncertain cancellation blocks until confirmed reconciliation releases it" do
    chat = reduce(view(), [event(1, :run_started), delta(2, :text_delta, "draft")], 2)
    uncertain = cancel_event(3, :uncertain)
    changed = reduce(chat, [uncertain], 3)
    assert changed.status == :blocked
    assert changed.blocked == :recovery
    assert Chat.draft(changed) == ""
    assert [%{run_id: "turn", status: :blocked}] = changed.turns

    cancelled = cancel_event(4, :cancelled)
    assert Chat.admission_evidence(changed, "request", [uncertain, cancelled]) == :cancelled
    resolved = reduce(changed, [cancelled], 4)
    assert resolved.status == :idle
    assert resolved.blocked == nil
    assert resolved.turns == []
    assert Chat.admission_refused(resolved, :continuation_pending).blocked == :recovery
    assert Chat.admission_refused(resolved, :checkpoint_pending).blocked == :checkpoint
  end

  test "authorized reviews disappear on a decision and a root pause moves the active turn" do
    chat =
      reduce(
        view(),
        [event(1, :run_started), delta(2, :text_delta, "draft"), event(3, :run_paused)],
        3
      )

    assert [%{status: :paused, run_id: "turn"}] = chat.turns
    assert chat.status == :paused
    assert Chat.draft(chat) == ""

    request =
      struct(ApprovalRequest,
        id: "chat",
        namespace: "tenant",
        run_id: "turn",
        approval_id: "review"
      )

    chat = Chat.put_controls(chat, chat.turns, [%{request | namespace: "other"}, request], nil)
    assert chat.approvals == [request]
    resolved = reduce(chat, [event(4, :approval_decided, payload: %{approval_id: "review"})], 4)
    assert resolved.approvals == []
  end

  test "rows preserve offsets and older windows leave the active draft alone" do
    rev = make_ref()
    note = %JobNotice{job_id: "job_1", status: :succeeded, tool_name: "lookup"}

    head =
      page(
        revision: rev,
        start: 2,
        items: [nil, {:job_notice, note}, :omitted, "Answer"],
        status: :running,
        active_run_id: "turn",
        draft: "currently",
        commentary: "working",
        event_cursor: "owner:22"
      )

    assert {chat, {:reset, rows}} = Chat.apply_page(Chat.new("tenant", "chat"), head)
    assert Enum.map(rows, &{&1.id, &1.kind}) == [{3, :activity}, {4, :message}, {5, :message}]
    assert List.first(rows).text == "Background job lookup (job_1) succeeded"
    assert chat.before == {rev, 2}
    older = page(revision: rev, items: ["Earlier", nil], event_cursor: "owner:0")
    assert {chat, {:prepend, [%{id: 0, text: "Earlier"}]}} = Chat.apply_page(chat, older, :older)
    assert chat.before == nil
    assert chat.cursor == "owner:22"
    assert Chat.draft(chat) == "currently"
    assert Chat.draft(chat, :commentary) == "working"

    next = page(revision: rev, start: 6, items: ["Next"], event_cursor: "owner:23")
    assert {chat, {:append, [%{id: 6, text: "Next"}]}} = Chat.apply_page(chat, next)
    changed = page(items: ["Different"], emitter_id: "replacement", event_cursor: "replacement:0")

    assert {%{cursor: "replacement:0"}, {:reset, [%{id: 0, text: "Different"}]}} =
             Chat.apply_page(chat, changed)
  end

  test "a failed root turn keeps a diagnostic after the draft is cleared" do
    chat =
      reduce(
        view(),
        [
          event(1, :run_started),
          delta(2, :text_delta, "Discarded"),
          event(3, :run_failed,
            payload: %{
              type: :run,
              reason: ["crashed", "private details"],
              diagnostic: %{type: "crashed"}
            }
          )
        ],
        3
      )

    failure = %{run_id: "turn", error: %{type: :run, diagnostic: %{type: "crashed"}}}
    assert %{status: :failed, failure: ^failure, turns: [], active_run_id: nil} = chat
    assert Chat.draft(chat) == ""

    assert %{status: :running, failure: nil} =
             reduce(chat, [event(4, :run_started, run: "next")], 4)
  end

  for {finish_reason, terminal, final_status} <- [
        {:stop, :run_finished, :idle},
        {:length, :run_failed, :failed}
      ] do
    test "a chat page without drafts follows the active run to #{terminal}" do
      parent = self()

      wait = fn ->
        send(parent, {:draft_ready, self()})

        receive do
          :finish -> :ok
        after
          5_000 -> raise "test did not release the stream"
        end
      end

      response =
        Message.new_response([%Message.Part.Text{content: "Answer"}],
          finish_reason: unquote(finish_reason)
        )

      script =
        Test.stream(
          [text_delta: "Answer", commentary_delta: "Working", await: wait],
          {:finish, response}
        )

      agent = ExAgent.new(model: %Test{script: [script]})

      server =
        start_supervised!({Server, agent: agent, namespace: "tenant", agent_id: "chat-page"})

      turn = Task.async(fn -> Server.chat(server, "Question", stream_text: true) end)
      assert_receive {:draft_ready, worker}, 2_000

      assert {:ok, %{status: :running, event_cursor: cursor} = page} =
               Server.history_page(server, projection: :chat)

      refute Map.has_key?(page, :draft)
      refute Map.has_key?(page, :commentary)

      assert {:ok, %{status: :running, event_cursor: ^cursor, active_run_id: run_id} = full} =
               Server.history_page(server, projection: :chat, include_draft: true)

      chat = Chat.new("tenant", "chat-page")
      {plain, _} = Chat.apply_page(chat, page)
      {drafted, _} = Chat.apply_page(chat, full)

      assert Chat.draft(plain) == ""
      assert Chat.draft(plain, :commentary) == ""
      assert Chat.draft(drafted) == "Answer"
      assert Chat.draft(drafted, :commentary) == "Working"

      send(worker, :finish)
      Task.await(turn)
      assert {:ok, %{items: items, cursor: next} = batch} = Server.events_since(server, cursor)
      assert %Event{type: unquote(terminal), run_id: ^run_id} = List.last(items)

      assert %{status: unquote(final_status), active_run_id: nil, cursor: ^next} =
               Chat.reduce(plain, batch)

      assert %{status: unquote(final_status), active_run_id: nil, cursor: ^next} =
               Chat.reduce(drafted, batch)

      assert %{status: :running, active_run_id: ^run_id, cursor: ^cursor} = plain
    end
  end

  defp view(opts \\ []) do
    {chat, {:reset, _}} = Chat.apply_page(Chat.new("tenant", "chat"), page(opts))
    chat
  end

  defp page(opts) do
    rev = Keyword.get_lazy(opts, :revision, &make_ref/0)
    items = Keyword.get(opts, :items, [])
    start = Keyword.get(opts, :start, 0)

    Enum.into(opts, %{
      revision: rev,
      items: items,
      start: start,
      head: {rev, start + length(items)},
      before: if(start > 0, do: {rev, start}),
      active_run_id: nil,
      draft: nil,
      commentary: nil,
      output_guarded?: false,
      emitter_id: "owner",
      event_cursor: "owner:0",
      status: :idle
    })
  end

  defp reduce(chat, events, seq), do: Chat.reduce(chat, %{items: events, cursor: "owner:#{seq}"})

  defp delta(seq, type, text, opts \\ []),
    do: event(seq, type, Keyword.put(opts, :payload, %{text: text, output_guarded?: false}))

  defp cancel_event(seq, status),
    do:
      event(seq, :server_request_cancelled,
        payload: %{
          status: status,
          persistence: %{mode: :atomic, status: :confirmed, revision: seq}
        }
      )

  defp event(seq, type, opts \\ []) do
    run = Keyword.get(opts, :run, "turn")
    parent = opts[:parent]

    Event.new(
      seq: seq,
      type: type,
      source: :run,
      run_id: run,
      root_run_id: opts[:root] || parent || run,
      parent_run_id: parent,
      request_id: "request",
      agent_id: "chat",
      namespace: opts[:namespace] || "tenant",
      emitter_id: opts[:emitter] || "owner",
      payload: opts[:payload] || %{}
    )
  end
end
