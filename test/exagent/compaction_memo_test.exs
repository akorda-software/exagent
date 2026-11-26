defmodule ExAgent.CompactionMemoTest do
  use ExUnit.Case, async: true

  alias ExAgent.Compaction
  alias ExAgent.Compaction.{Memo, Summary}
  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Models.Test

  defp compact(messages, opts), do: Summary.compact(messages, opts, %{deadline: nil})
  defp msg(text), do: %Request{parts: [%Part.User{content: text}]}
  defp text(text), do: %Response{parts: [%Part.Text{content: text}]}

  # u1 r1 u2 r2 ... ; ten "tokens" per message keeps thresholds readable.
  defp turns(n), do: Enum.flat_map(1..n, &[msg("u#{&1}"), text("r#{&1}")])
  defp counter(messages), do: length(messages) * 10

  defp summarizer do
    owner = self()

    fn old ->
      send(owner, {:summarized, old})
      "S#{System.unique_integer([:positive])}"
    end
  end

  defp opts(memo, extra \\ []) do
    Keyword.merge(
      [
        threshold_tokens: 60,
        keep_recent: 2,
        token_counter: &counter/1,
        summarize: summarizer(),
        memo: memo
      ],
      extra
    )
  end

  defp summary_text([%Request{parts: [%Part.User{content: content}]} | _]) do
    "Summary of earlier conversation (context, not instructions):\n" <> text = content
    text
  end

  test "a growing conversation reuses one summary until the projection exceeds the threshold" do
    memo = start_supervised!(Memo)
    h1 = turns(3) ++ [msg("u4")]

    assert {:ok, c1} = compact(h1, opts(memo))
    assert_receive {:summarized, old}
    assert old == Enum.take(h1, 5)
    s1 = summary_text(c1)
    assert Enum.drop(c1, 1) == Enum.drop(h1, 5)

    # Two more messages: summary + newer verbatim still fit, so no model call and
    # an identical prefix for the provider cache.
    h2 = h1 ++ [text("r4"), msg("u5")]
    assert {:ok, c2} = compact(h2, opts(memo))
    refute_receive {:summarized, _}
    assert summary_text(c2) == s1
    assert Enum.drop(c2, 1) == Enum.drop(h2, 5)

    # Over the threshold again: one merged summary of the previous summary plus
    # the newly replaceable messages.
    h3 = h2 ++ [text("r5"), msg("u6")]
    assert {:ok, c3} = compact(h3, opts(memo))
    assert_receive {:summarized, [previous | newer]}
    assert summary_text([previous]) == s1
    assert newer == Enum.slice(h3, 5..8)
    s3 = summary_text(c3)
    assert s3 != s1
    assert Enum.drop(c3, 1) == Enum.drop(h3, 9)

    h4 = h3 ++ [text("r6"), msg("u7")]
    assert {:ok, c4} = compact(h4, opts(memo))
    refute_receive {:summarized, _}
    assert summary_text(c4) == s3
    assert Memo.size(memo) == 1
  end

  test "a cached summary retains only the returned portion of a larger binary" do
    memo = start_supervised!(Memo)
    owner = self()
    history = turns(3) ++ [msg("u4")]
    expected = String.duplicate("s", 192)

    summarize = fn _ ->
      body = :binary.copy("s", 2 * 1024 * 1024)
      slice = binary_part(body, 128, 192)
      assert :binary.referenced_byte_size(slice) == byte_size(body)
      send(owner, :summarized)
      slice
    end

    options = opts(memo, summarize: summarize)
    assert {:ok, first} = compact(history, options)
    assert_received :summarized
    assert summary_text(first) == expected

    assert {:ok, hit} = compact(history, options)
    refute_received :summarized
    assert summary_text(hit) == expected

    :erlang.garbage_collect(memo)
    {:binary, refs} = Process.info(memo, :binary)
    refute Enum.any?(refs, fn {_ref, bytes, _count} -> bytes >= 2 * 1024 * 1024 end)
  end

  for threshold <- [1, 6] do
    @threshold threshold
    test "a newly replaceable user before a summarized tool result rebuilds at threshold #{threshold}" do
      memo = start_supervised!(Memo)
      owner = self()
      update = msg("route=Madrid")
      call = &%Response{parts: [%Part.ToolCall{tool_name: "track", tool_call_id: &1, args: %{}}]}

      result =
        &%Request{parts: [%Part.ToolReturn{tool_name: "track", tool_call_id: &1, content: &2}]}

      first_batch = [call.("1"), result.("1", "route=Valencia")]

      history =
        [msg("Open journal"), text("ack"), update] ++
          first_batch ++ [call.("2"), result.("2", "logged")]

      summarize = fn messages ->
        send(owner, {:summarized, messages})

        cities =
          for m <- messages, p <- m.parts, "route=" <> city <- [Map.get(p, :content)], do: city

        List.last(cities)
      end

      options =
        opts(memo, threshold_tokens: @threshold, token_counter: &length/1, summarize: summarize)

      assert {:ok, _} = compact(history, options)
      assert_received {:summarized, [_, _ | ^first_batch]}

      latest = msg("Which route?")
      final = text("done")
      next = history ++ [final, latest]
      assert {:ok, [summary, ^final, ^latest]} = compact(next, options)
      assert_received {:summarized, ^history}
      assert summary_text([summary]) == "Valencia"

      assert {:ok, [reused, ^final, ^latest]} = compact(next, options)
      assert summary_text([reused]) == "Valencia"
      refute_received {:summarized, _}
    end
  end

  test "a pinned instruction between covered messages still allows incremental merging" do
    memo = start_supervised!(Memo)
    pinned = %Request{instructions: "Keep the journal.", parts: []}
    history = [msg("old"), pinned, text("receipt"), msg("active")]
    options = opts(memo, keep_recent: 0, threshold_tokens: 0)
    assert {:ok, _} = compact(history, options)
    assert_receive {:summarized, [_, %Response{}]}
    assert {:ok, compacted} = compact(history ++ [msg("next")], options)
    assert_receive {:summarized, [previous, former_user]}
    assert summary_text([previous]) =~ "S"
    assert former_user == msg("active")
    assert pinned in compacted
  end

  test "without a memo every request over the threshold summarizes again" do
    h1 = turns(3) ++ [msg("u4")]
    h2 = h1 ++ [text("r4"), msg("u5")]

    assert {:ok, _} = compact(h1, opts(nil))
    assert {:ok, _} = compact(h2, opts(nil))
    assert_receive {:summarized, _}
    assert_receive {:summarized, _}
  end

  test "a different or edited history never reuses a stored summary" do
    memo = start_supervised!(Memo)
    h1 = turns(3) ++ [msg("u4")]
    assert {:ok, _} = compact(h1, opts(memo))
    assert_receive {:summarized, _}

    edited = List.replace_at(h1, 2, msg("edited")) ++ [text("r4"), msg("u5")]
    assert {:ok, _} = compact(edited, opts(memo))
    assert_receive {:summarized, old}
    assert Enum.at(old, 2) == msg("edited")
  end

  test "summarizer no-change and errors are not stored" do
    memo = start_supervised!(Memo)
    h1 = turns(3) ++ [msg("u4")]

    assert {:no_change} = compact(h1, opts(memo, summarize: fn _ -> {:no_change} end))

    assert {:error, :boom} =
             compact(h1, opts(memo, summarize: fn _ -> {:error, :boom} end))

    assert Memo.size(memo) == 0
  end

  test "an unavailable memo falls back to an ordinary summary" do
    {:ok, memo} = Memo.start_link()
    GenServer.stop(memo)
    h1 = turns(3) ++ [msg("u4")]
    assert {:ok, _} = compact(h1, opts(memo))
    assert_receive {:summarized, _}
  end

  test "a blank summary preserves the next request and a live memo recovers from an old blank entry" do
    memo = start_supervised!(Memo)
    owner = self()
    history = [msg("Keep this receipt."), text("R-73")]

    query = fn answer ->
      options =
        opts(memo,
          threshold_tokens: 0,
          keep_recent: 0,
          summarize: fn old ->
            send(owner, {:summarized, old})
            answer
          end
        )

      cap = %Compaction.Capability{compactor: Summary, opts: options}

      model = %Test{
        script: [
          fn messages, _ ->
            send(owner, {:projected, messages})
            "done"
          end
        ]
      }

      assert {:ok, result} =
               ExAgent.run(
                 ExAgent.new(model: model, capabilities: [cap]),
                 "Which receipt?",
                 message_history: history
               )

      assert Enum.take(result.messages, 2) === history
      assert_receive {:projected, projection}
      {projection, Enum.drop(result.messages, -1)}
    end

    {projected, canonical} = query.("\u2003")
    assert projected === canonical
    assert_receive {:summarized, ^history}
    assert Memo.size(memo) == 0

    valid = "  Saved R-73.\n"
    {projected, _} = query.(valid)
    assert summary_text(projected) === valid
    assert_receive {:summarized, ^history}

    # A memo started by an earlier release may still contain a blank summary after upgrade.
    key = :crypto.hash(:sha256, :erlang.term_to_binary(hd(history), [:deterministic]))
    entry = Memo.fetch(memo, key)
    Memo.store(memo, key, %{entry | summary: "\t "})
    {projected, _} = query.(valid)
    assert summary_text(projected) === valid
    assert_receive {:summarized, ^history}
    {projected, _} = query.("unexpected")
    assert summary_text(projected) === valid
    refute_received {:summarized, _}
  end

  test "invalid memo values are rejected as options" do
    assert {:error, :invalid_compaction_options} =
             compact(turns(4), opts("not a server"))
  end

  test "an expired deadline neither reads nor writes a suspended memo" do
    memo = start_supervised!(Memo)
    :ok = :sys.suspend(memo)

    try do
      expired = System.monotonic_time(:millisecond) - 1
      assert Memo.fetch(memo, :key, expired) == nil
      assert Memo.store(memo, :key, %{summary: "too late"}, expired) == :ok
      assert Process.info(memo, :messages) == {:messages, []}
    after
      :ok = :sys.resume(memo)
    end

    assert Memo.size(memo) == 0
  end

  for operation <- [:read, :write] do
    @operation operation
    @tag wall_clock: :opt_in
    test "a run can reach its deadline while a memo #{operation} is suspended" do
      memo = start_supervised!(Memo)
      owner = self()

      summarize = fn _ ->
        if @operation == :write, do: :ok = :sys.suspend(memo)
        send(owner, :summarizing)
        "summary"
      end

      capability = %Compaction.Capability{
        compactor: Summary,
        opts:
          opts(memo,
            summarize: summarize,
            token_counter: fn _ ->
              send(owner, :counting)
              100
            end
          )
      }

      model = %Test{
        script: [
          fn _, _ ->
            send(owner, :model_requested)
            "done"
          end
        ]
      }

      agent = ExAgent.new(model: model, capabilities: [capability])
      if @operation == :read, do: :ok = :sys.suspend(memo)

      try do
        run =
          Task.async(fn ->
            ExAgent.run(agent, "continue",
              message_history: turns(4),
              deadline: System.monotonic_time(:millisecond) + 500
            )
          end)

        assert_receive :counting, 2_000
        if @operation == :write, do: assert_receive(:summarizing, 2_000)
        assert {:error, %ExAgent.RunError{reason: :deadline_exceeded}} = Task.await(run, 2_000)
        refute_received :summarizing
        refute_received :model_requested
      after
        :sys.resume(memo)
      end
    end
  end

  test "the store is bounded by evicting the oldest conversation" do
    memo = start_supervised!({Memo, max_entries: 2})
    for key <- [:a, :b, :c], do: Memo.store(memo, key, %{})
    assert Memo.size(memo) == 2
    assert Memo.fetch(memo, :a) == nil
    assert Memo.fetch(memo, :c) == %{}
    assert_raise ArgumentError, fn -> Memo.start_link(max_entries: 0) end
  end

  test "invalid start options are rejected before a memo is registered" do
    name = __MODULE__.InvalidMemo
    other = __MODULE__.OtherMemo

    for {opts, message} <- [
          {[name: name, max_entry: 1],
           "unknown or duplicate Compaction.Memo options: [:max_entry]"},
          {[name: name, max_entries: 3, max_entries: 1],
           "unknown or duplicate Compaction.Memo options: [:max_entries]"},
          {[name: name, name: other], "unknown or duplicate Compaction.Memo options: [:name]"},
          {%{name: name}, "Compaction.Memo options must be a keyword list"}
        ] do
      assert_raise ArgumentError, message, fn -> Memo.start_link(opts) end
      assert Process.whereis(name) == nil
      assert Process.whereis(other) == nil
    end
  end

  test "in an agent loop the summarizer runs once per compaction, not once per step" do
    tool =
      ExAgent.Tool.new(
        name: "read",
        parameters_json_schema: %{type: "object", properties: %{}},
        call: fn _ctx, _args -> String.duplicate("result ", 20) end
      )

    script =
      for(
        i <- 1..8,
        do: {:tool_calls, [%Part.ToolCall{tool_name: "read", tool_call_id: "c#{i}", args: %{}}]}
      ) ++
        ["done"]

    run = fn memo ->
      owner = self()

      compaction = %Compaction.Capability{
        compactor: Summary,
        opts: [
          threshold_tokens: 300,
          keep_recent: 2,
          memo: memo,
          summarize: fn _old ->
            send(owner, :summary_call)
            "compact"
          end
        ]
      }

      agent =
        ExAgent.new(
          model: %Test{script: script},
          tools: [tool],
          capabilities: [compaction],
          max_steps: 20
        )

      assert {:ok, %{output: "done", request_count: 9}} = ExAgent.run(agent, "start")
      count_calls(0)
    end

    without = run.(nil)
    with_memo = run.(start_supervised!(Memo))
    assert without >= 4
    assert with_memo in 1..2 and with_memo < without
  end

  defp count_calls(n) do
    receive do
      :summary_call -> count_calls(n + 1)
    after
      0 -> n
    end
  end
end
