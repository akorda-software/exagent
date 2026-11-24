defmodule ExAgent.ToolRepeatGuardTest do
  use ExUnit.Case, async: true

  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Models.Test
  alias ExAgent.Tool
  alias ExAgent.Tool.RepeatGuard

  defp search do
    Tool.new(
      name: "search",
      parameters_json_schema: %{type: "object", properties: %{q: %{type: "string"}}},
      takes_ctx: false,
      call: fn %{"q" => q} -> "no results for #{q}" end
    )
  end

  defp search(q, id),
    do: {:tool_calls, [%Part.ToolCall{tool_name: "search", tool_call_id: id, args: %{"q" => q}}]}

  # Records the last request message of every model call.
  defp spy(script) do
    owner = self()

    %Test{
      script:
        Enum.map(script, fn item ->
          fn messages, _params ->
            send(owner, {:request, messages})
            item
          end
        end)
    }
  end

  defp requests do
    receive do
      {:request, messages} -> [messages | requests()]
    after
      0 -> []
    end
  end

  defp note(%Request{parts: [%Part.User{content: "Runtime note" <> _ = note}]}), do: note
  defp note(_message), do: nil

  defp notes(requests \\ requests()), do: Enum.map(requests, &note(List.last(&1)))

  test "the model is told about a repeated identical call from the threshold on" do
    script = [
      search("x", "1"),
      search("x", "2"),
      search("y", "3"),
      search("x", "4"),
      search("x", "5"),
      search("y", "6"),
      "done"
    ]

    agent = ExAgent.new(model: spy(script), tools: [search()], capabilities: [RepeatGuard.new()])
    assert {:ok, %{output: "done", messages: messages}} = ExAgent.run(agent, "find it")

    # Requests 1..7: a note follows the third and fourth identical call only,
    # never a different call.
    requests = requests()
    assert [nil, nil, nil, nil, n4, n5, nil] = notes(requests)
    assert n4 =~ "`search` 3 times"
    assert n5 =~ "`search` 4 times"

    # Earlier notes stay in place, so each request extends the previous one.
    for [previous, next] <- Enum.chunk_every(requests, 2, 1, :discard),
        do: assert(List.starts_with?(next, previous))

    assert requests |> List.last() |> Enum.map(&note/1) |> Enum.count(& &1) == 2

    # The canonical history never records the note.
    refute Enum.any?(messages, fn
             %Request{parts: parts} ->
               Enum.any?(parts, &match?(%Part.User{content: "Runtime note" <> _}, &1))

             _ ->
               false
           end)
  end

  test "a repeated read after an update directs the model to the latest result" do
    counter = :atomics.new(1, [])

    read =
      Tool.new(
        name: "read",
        parameters_json_schema: %{type: "object"},
        takes_ctx: false,
        call: fn _ -> :atomics.get(counter, 1) end
      )

    advance = %{read | name: "advance", call: fn _ -> :atomics.add_get(counter, 1, 1) end}

    calls =
      for {name, id} <- [{"read", "1"}, {"advance", "2"}, {"read", "3"}],
          do: {:tool_calls, [%Part.ToolCall{tool_name: name, tool_call_id: id, args: %{}}]}

    agent =
      ExAgent.new(
        model: spy(calls ++ ["done"]),
        tools: [read, advance],
        capabilities: [RepeatGuard.new(warn_at: 2)]
      )

    assert {:ok, %{messages: messages}} = ExAgent.run(agent, "read before and after the update")

    assert [0, 1] =
             for(
               message <- messages,
               %Part.ToolReturn{tool_name: "read", content: value} <- message.parts,
               do: value
             )

    assert [nil, nil, nil, warning] = notes()
    assert warning =~ "`read` 2 times"
    assert warning =~ "latest tool result"
    refute warning =~ "same result"
  end

  test "a warning identifies the latest tool call for each ambiguous argument set" do
    batch =
      for {q, i} <- Enum.with_index(["Paris", "Lima", "Lima", "Paris"], 1),
          do: %Part.ToolCall{tool_name: "search", tool_call_id: "city-#{i}", args: %{"q" => q}}

    agent =
      ExAgent.new(
        model: spy([{:tool_calls, batch}, "done"]),
        tools: [search()],
        capabilities: [RepeatGuard.new(warn_at: 2)]
      )

    assert {:ok, %{tool_calls: 4}} = ExAgent.run(agent, "check cities")
    assert [nil, note] = notes()

    assert note =~
             "`search` 2 times (latest was tool call 4 in the preceding response), " <>
               "`search` 2 times (latest was tool call 3 in the preceding response)"

    refute note =~ "Paris"
    refute note =~ "city-"
  end

  test "ordinals count unwatched and malformed calls and skip text in the response" do
    valid = %Part.ToolCall{tool_name: "search", tool_call_id: "one", args: %{"q" => "x"}}

    parts = [
      %Part.Text{content: "Search again"},
      %{valid | tool_name: "clock"},
      %{valid | tool_call_id: "bad", args: "{"},
      %{valid | tool_call_id: "good"}
    ]

    history = [%ExAgent.Message.Response{parts: [valid]}, %ExAgent.Message.Response{parts: parts}]
    guard = RepeatGuard.new(warn_at: 2, tools: ["search"])

    project = fn messages ->
      RepeatGuard.before_model_request(guard, %{messages: messages, request_messages: nil}).request_messages
    end

    assert note(List.last(project.(history))) =~
             "latest was tool call 3 in the preceding response"

    # A second spelling of the same arguments, or another tool, introduces no ambiguity.
    unambiguous = [
      %{valid | tool_name: "clock", tool_call_id: "clock"},
      valid,
      %{valid | args: ~s({"q":"x"}), tool_call_id: "two"}
    ]

    repeated = %ExAgent.Message.Response{parts: unambiguous}
    same = %ExAgent.Message.Response{parts: [valid]}
    assert note(List.last(project.([repeated]))) == note(List.last(project.([same, same])))
  end

  test "counting restarts at each user message and ignores unwatched tools" do
    script = [search("x", "1"), search("x", "2"), "first"]

    agent =
      ExAgent.new(
        model: spy(script),
        tools: [search()],
        capabilities: [RepeatGuard.new(warn_at: 2)]
      )

    assert {:ok, %{messages: history}} = ExAgent.run(agent, "one")
    assert [nil, nil, note] = notes()
    assert note =~ "2 times"

    again =
      ExAgent.new(
        model: spy([search("x", "3"), "second"]),
        tools: [search()],
        capabilities: [RepeatGuard.new(warn_at: 2)]
      )

    assert {:ok, _} = ExAgent.run(again, "two", message_history: history)
    assert [nil, nil] = notes()

    unwatched =
      ExAgent.new(
        model: spy(script),
        tools: [search()],
        capabilities: [RepeatGuard.new(warn_at: 2, tools: ["other"])]
      )

    assert {:ok, _} = ExAgent.run(unwatched, "one")
    assert [nil, nil, nil] = notes()
  end

  test "excluding polling still watches tools added after the guard was configured" do
    guard = RepeatGuard.new(warn_at: 2, tools: {:except, ["job_status"]})
    poll = %{search() | name: "job_status"}
    later = %{search() | name: "later_added"}

    script =
      for {name, id} <- Enum.with_index(~w(job_status job_status later_added later_added), 1) do
        {:tool_calls,
         [%Part.ToolCall{tool_name: name, tool_call_id: to_string(id), args: %{"q" => "x"}}]}
      end

    agent =
      ExAgent.new(model: spy(script ++ ["done"]), tools: [poll, later], capabilities: [guard])

    assert {:ok, %{tool_calls: 4, messages: history}} = ExAgent.run(agent, "check")
    assert [nil, nil, nil, nil, warning] = notes()
    assert warning =~ "`later_added` 2 times"
    refute warning =~ "job_status"

    {:ok, restored} = ExAgent.Message.from_json(ExAgent.Message.to_json(history))

    projection =
      RepeatGuard.before_model_request(guard, %{messages: restored, request_messages: nil})

    assert [^warning] = projection.request_messages |> Enum.map(&note/1) |> Enum.reject(&is_nil/1)
  end

  test "identical responses preserve existing request parts and get individual counts" do
    response = %ExAgent.Message.Response{
      parts: [%Part.ToolCall{tool_name: "search", tool_call_id: "call_1", args: %{"q" => "x"}}],
      finish_reason: :tool_calls
    }

    agent =
      ExAgent.new(
        model: spy([response, response, response, "done"]),
        tools: [search()],
        capabilities: [RepeatGuard.new(warn_at: 2)]
      )

    assert {:ok, %{messages: canonical}} = ExAgent.run(agent, "go")
    projections = requests()
    texts = fn history -> Enum.map(history, &note/1) |> Enum.reject(&is_nil/1) end
    assert [[], [], [second], [same_second, third]] = Enum.map(projections, texts)
    assert second == same_second and second =~ "2 times" and third =~ "3 times"
    assert texts.(canonical) == []

    for [previous, next] <- Enum.chunk_every(projections, 2, 1, :discard) do
      assert List.starts_with?(Enum.map(next, & &1.parts), Enum.map(previous, & &1.parts))
    end
  end

  test "a retained suffix gets the latest matching note; an extra copy gets none" do
    guard = RepeatGuard.new(warn_at: 2)
    user = ExAgent.Message.new_request([%Part.User{content: "go"}])

    response = %ExAgent.Message.Response{
      parts: [%Part.ToolCall{tool_name: "search", tool_call_id: "1", args: %{"q" => "x"}}]
    }

    answer =
      ExAgent.Message.new_request([
        %Part.ToolReturn{tool_name: "search", tool_call_id: "1", content: "result"}
      ])

    exchange = [response, answer]
    history = [user | exchange ++ exchange]

    project = fn projection ->
      RepeatGuard.before_model_request(guard, %{messages: history, request_messages: projection}).request_messages
    end

    assert {:ok, [summary, ^user, ^response, ^answer] = compacted} =
             ExAgent.Compaction.Summary.compact(history,
               threshold_tokens: 0,
               keep_recent: 2,
               summarize: fn _ -> "summary" end
             )

    assert [^summary, ^user, ^response, ^answer, warning] = project.(compacted)
    assert note(warning) =~ "2 times"
    rewritten = ExAgent.Message.new_request([%Part.User{content: "redacted"}])
    assert [^rewritten, ^response, ^answer, warning] = project.([rewritten | exchange])
    assert note(warning) =~ "2 times"
    extra = history ++ exchange
    assert project.(extra) == extra

    previous = ExAgent.Message.new_request([%Part.User{content: "earlier task"}])
    history = [previous | exchange] ++ history

    assert [^previous, ^response, ^answer, ^user, ^response, ^answer, ^response, ^answer, warning] =
             RepeatGuard.before_model_request(guard, %{messages: history, request_messages: nil}).request_messages

    assert note(warning) =~ "2 times"
    ambiguous = [rewritten | exchange]

    assert RepeatGuard.before_model_request(guard, %{
             messages: history,
             request_messages: ambiguous
           }).request_messages == ambiguous
  end

  test "invalid options are rejected" do
    for opts <- [[warn_at: 1], [warn_at: "3"], [tools: :some]] do
      assert_raise ArgumentError, fn -> RepeatGuard.new(opts) end
    end
  end

  test "duplicate thresholds and tool filters are rejected in either order" do
    for {key, left, right} <- [{:warn_at, 2, 6}, {:tools, ["search"], []}],
        values <- [[left, right], [right, left]] do
      options = Enum.map(values, &{key, &1})

      message = "unknown or duplicate Tool.RepeatGuard options: #{inspect([key])}"
      assert_raise ArgumentError, message, fn -> RepeatGuard.new(options) end
    end

    options = Keyword.merge([warn_at: 6, tools: ["search"]], warn_at: 2)
    guard = RepeatGuard.new(options)
    assert %{warn_at: 2, tools: ["search"]} = guard

    assert_raise ArgumentError, "Tool.RepeatGuard options must be a keyword list", fn ->
      RepeatGuard.new(Map.new(options))
    end

    agent =
      ExAgent.new(
        model: spy([search("x", "1"), search("x", "2"), "done"]),
        tools: [search()],
        capabilities: [guard]
      )

    assert {:ok, %{request_count: 3, tool_calls: 2}} = ExAgent.run(agent, "find it")
    assert [nil, nil, warning] = notes()
    assert warning =~ "`search` 2 times"
  end
end
