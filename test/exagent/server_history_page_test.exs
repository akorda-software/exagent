defmodule ExAgent.ServerHistoryPageTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Event, Guardrail, Message, Models.Test, Server, Session, Store}
  alias ExAgent.Message.Part
  alias ExAgent.Server.Snapshot

  @snapshot_store {Store.ETS, Store.ETS}
  @published_chat Path.expand("../fixtures/published-2.3.0/server_snapshot.json", __DIR__)
  @count_schema %{
    "type" => "object",
    "properties" => %{"count" => %{"type" => "integer"}},
    "required" => ["count"],
    "additionalProperties" => false
  }

  test "all process reads tolerate an absent or suspended owner and validate timeout" do
    {:ok, server} = Server.start_link(agent: ExAgent.new(model: %Test{}))
    {:ok, session} = Session.start_link([])

    for {owner, calls} <- [
          {server,
           [
             history: [],
             history_page: [],
             usage: [],
             health: [],
             pending: [],
             continuation: [],
             events_since: [nil]
           ]},
          {session,
           [
             read_state: [],
             current: [],
             status: [],
             participants: [],
             health: [],
             continuation: ["participant"]
           ]}
        ] do
      mod = if owner == server, do: Server, else: Session
      :sys.suspend(owner)

      try do
        for {name, args} <- calls do
          for target <- [
                owner,
                :missing_exagent_owner,
                {:via, Registry, {MissingExAgentRegistry, :owner}}
              ] do
            assert {:error, :unavailable} = apply(mod, name, [target | args] ++ [[timeout: 1]])
          end

          assert_raise ArgumentError, fn ->
            apply(mod, name, [owner | args] ++ [[timeout: -1]])
          end
        end
      after
        :sys.resume(owner)
      end
    end
  end

  test "recent and earlier pages join in order, preserve append cursors, and expire on replacement" do
    {:ok, server} = Server.start_link(agent: ExAgent.new(model: %Test{label: "final"}))
    {:ok, _} = Server.chat(server, "first", message_history: seed(20))
    {:ok, full} = Server.history(server)

    assert {:ok, %{items: latest, before: cursor, head: head, revision: revision, start: start}} =
             Server.history_page(server, limit: 5)

    assert latest == Enum.drop(full, start)
    assert {:ok, %{items: []}} = Server.history_page(server, since: head)
    {:ok, _} = Server.chat(server, "append")

    assert {:ok, %{items: ["append", "final"]}} =
             Server.history_page(server, since: head, projection: :visible_text)

    assert {:ok, %{revision: ^revision, items: earlier, before: nil}} =
             Server.history_page(server, before: cursor, limit: 100)

    assert earlier ++ latest == full
    {:ok, _} = Server.chat(server, "other", message_history: seed(20, "replacement"))
    assert {:error, :cursor_expired} = Server.history_page(server, before: cursor)
    {:ok, %{before: cursor}} = Server.history_page(server, limit: 1)
    :ok = Server.reset(server)
    assert {:error, :cursor_expired} = Server.history_page(server, before: cursor)
    assert {:ok, %{items: [], before: nil}} = Server.history_page(server)
    {:ok, other} = Server.start_link(agent: ExAgent.new(model: %Test{}))
    assert {:error, :cursor_expired} = Server.history_page(other, before: cursor)
  end

  test "byte ceiling permits progress over single oversized items and never cuts an item" do
    text = String.duplicate("large", 500)
    {:ok, server} = Server.start_link(agent: ExAgent.new(model: %Test{label: text}))
    {:ok, _} = Server.chat(server, "small", message_history: seed(20))
    {:ok, page} = Server.history_page(server, projection: :visible_text, max_bytes: 64)
    assert page.items == [:omitted]
    assert is_tuple(page.before)

    {:ok, older} =
      Server.history_page(server, projection: :visible_text, max_bytes: 64, before: page.before)

    assert List.last(older.items) == "small"
    assert :erlang.external_size(older.items) <= 64
    assert older.start < page.start

    for opts <- [
          [limit: 0],
          [limit: 1, limit: 2],
          [max_bytes: 0],
          [before: :bad],
          [projection: :bad]
        ] do
      assert_raise ArgumentError, fn -> Server.history_page(server, opts) end
    end
  end

  test "visible projection keeps only accepted final output through rejected turns and owner restart" do
    guard =
      Guardrail.output("accept", fn
        "denied" -> {:tripwire, nil}
        _ -> :ok
      end)

    agent =
      ExAgent.new(
        model: %Test{script: ["candidate", "denied"]},
        capabilities: [guard],
        output_validators: [
          fn
            "candidate", _ -> {:ok, "published"}
            text, _ -> {:ok, text}
          end
        ]
      )

    opts = [agent: agent, store: :ets, agent_id: "history-page-guard"]
    {:ok, server} = Server.start_link(opts)
    {:ok, _} = Server.chat(server, "first")
    assert {:error, _} = Server.chat(server, "second", stream_text: true)

    assert {:ok, %{items: items, output_guarded?: true, head: old_head}} =
             Server.history_page(server, projection: :visible_text)

    assert "published" in items
    refute "denied" in items or "candidate" in items
    GenServer.stop(server)
    {:ok, restored} = Server.start_link(opts)

    assert {:error, :cursor_expired} =
             Server.history_page(restored, since: old_head, projection: :chat)

    for projection <- [:chat, :visible_text] do
      assert {:ok, %{items: ["first", "published"], output_guarded?: true}} =
               Server.history_page(restored, projection: projection)
    end
  end

  test "local history pages release the backing binary of raw and visible rows" do
    server = sliced_response_server()
    {:ok, %{items: [message] = raw}} = Server.history_page(server, limit: 1, max_bytes: 4096)
    [part] = message.parts
    assert :binary.referenced_byte_size(part.content) == 96
    assert :erlang.external_size(raw) <= 4096

    {:ok, %{items: [text] = visible}} =
      Server.history_page(server, limit: 1, max_bytes: 128, projection: :visible_text)

    assert text == part.content
    assert :binary.referenced_byte_size(text) == 96
    assert :erlang.external_size(visible) <= 128
  end

  test "a Session participant shows the validator's accepted turn and hides failed and imported candidates" do
    validator = fn
      "retry", _ -> {:retry, "Try again"}
      "denied", _ -> {:error, :denied}
      "candidate", _ -> {:ok, "published"}
    end

    agent =
      ExAgent.new(
        model: %Test{script: ["retry", "candidate", "denied"]},
        output_validators: [validator]
      )

    opts = [agent: agent, store: :ets, agent_id: "visible-validator"]
    {:ok, server} = Server.start_link(opts)
    member = Session.Participant.new(id: "bot", kind: :agent, ref: server)
    {:ok, session} = Session.start_link(participants: [member], shared_state: %{})
    {:ok, "bot"} = Session.start(session)
    {:ok, [participant]} = Session.participants(session)
    history = [Message.new_response([%Message.Part.Text{content: "legacy"}])]

    assert {:ok, %{"answer" => "published"}, "bot"} =
             Session.take_turn(session, "bot", fn _ ->
               with {:ok, result} <-
                      Server.chat(participant.ref, "first", message_history: history),
                    do: {:ok, %{"answer" => result.output}}
             end)

    assert {:error, %ExAgent.RunError{reason: {:output_validation_failed, :denied}}} =
             Server.chat(server, "second", stream_text: true)

    assert {:ok, %{items: items, output_guarded?: true}} =
             Server.history_page(server, projection: :visible_text)

    assert Enum.reject(items, &is_nil/1) == ["first", "published", "second"]
    assert {:ok, raw} = Server.history(server)

    assert for(%Message.Response{} = r <- raw, do: Message.Response.text(r)) ==
             ["legacy", "retry", "candidate", "denied"]

    GenServer.stop(server)
    {:ok, restored} = Server.start_link(opts)
    assert {:ok, ^raw} = Server.history(restored)

    assert {:ok, %{items: restored_items}} =
             Server.history_page(restored, projection: :visible_text)

    assert Enum.reject(restored_items, &is_nil/1) == ["first", "published", "second"]
  end

  test "non-displayable validator results do not fall back to the candidate" do
    for value <- [<<255>>, {:private, :term}] do
      agent =
        ExAgent.new(
          model: %Test{label: "candidate"},
          output_validators: [fn _, _ -> {:ok, value} end]
        )

      {:ok, server} = Server.start_link(agent: agent)
      assert {:ok, %{output: ^value}} = Server.chat(server, "test")

      assert {:ok, %{items: ["test", nil]}} =
               Server.history_page(server, projection: :visible_text)
    end
  end

  test "a prompted schema retry displays only the accepted value in both public projections" do
    rejected = ~s({"count":"candidate-only"})
    accepted = ~s({"count":1})

    agent =
      ExAgent.new(
        model: %Test{script: [rejected, accepted]},
        output: @count_schema,
        output_mode: :prompted
      )

    server = start_supervised!({Server, agent: agent})
    assert {:ok, %{output: %{"count" => 1}}} = Server.chat(server, "count", stream_text: true)
    assert {:ok, history} = Server.history(server)

    assert Enum.any?(
             history,
             &match?(%Message.Response{parts: [%Part.Text{content: ^rejected}]}, &1)
           )

    for projection <- [:visible_text, :chat] do
      assert {:ok, %{items: items, output_guarded?: true}} =
               Server.history_page(server, projection: projection)

      assert Enum.reject(items, &is_nil/1) == ["count", accepted]
    end
  end

  test "a schema output tool displays the accepted map and hides side text" do
    count = %{"count" => 7}

    response =
      Message.new_response(
        [
          %Part.Text{content: "candidate aside"},
          %Part.ToolCall{tool_name: "final_result", tool_call_id: "output", args: count}
        ],
        finish_reason: :tool_calls
      )

    agent = ExAgent.new(model: %Test{script: [response]}, output: @count_schema)
    server = start_supervised!({Server, agent: agent})
    assert {:ok, %{output: ^count}} = Server.chat(server, "count")

    for projection <- [:visible_text, :chat] do
      assert {:ok, %{items: items, output_guarded?: true}} =
               Server.history_page(server, projection: projection)

      assert Enum.reject(items, &is_nil/1) == ["count", Jason.encode!(count)]
    end
  end

  test "a restored policy protects prior candidates after the validator is removed" do
    id = "history-page-definition-change"
    opts = [agent_id: id, store: :ets]

    guarded =
      ExAgent.new(
        model: %Test{label: "old candidate"},
        output_validators: [fn _, _ -> {:ok, "accepted"} end]
      )

    {:ok, server} = Server.start_link([agent: guarded] ++ opts)
    assert {:ok, %{output: "accepted"}} = Server.chat(server, "first")
    assert {:ok, %{items: ["first", "accepted"]}} = Server.history_page(server, projection: :chat)
    assert {:ok, %Snapshot{output_guarded: true}} = Store.load_agent_snapshot(@snapshot_store, id)
    assert :ok = GenServer.stop(server)

    plain = ExAgent.new(model: %Test{label: "new answer"})
    {:ok, restored} = Server.start_link([agent: plain] ++ opts)

    assert {:ok, %{items: ["first", "accepted"], output_guarded?: true}} =
             Server.history_page(restored, projection: :chat)

    assert {:ok, %{output: "new answer"}} = Server.chat(restored, "second")

    assert {:ok, %{items: ["first", "accepted", "second", "new answer"], output_guarded?: true}} =
             Server.history_page(restored, projection: :chat)

    assert :ok = Server.reset(restored)
    assert {:ok, %{output: "new answer"}} = Server.chat(restored, "after reset")

    assert {:ok, %Snapshot{output_guarded: false}} =
             Store.load_agent_snapshot(@snapshot_store, id)

    assert :ok = GenServer.stop(restored)

    {:ok, restarted} = Server.start_link([agent: plain] ++ opts)

    assert {:ok, %{items: ["after reset", "new answer"], output_guarded?: false}} =
             Server.history_page(restarted, projection: :chat)
  end

  test "the published 2.3.0 codec restores its transcript privately and can accept new turns" do
    bytes = File.read!(@published_chat)
    id = "published-chat"
    key = {:agent, id}
    assert :ets.insert(Store.ETS, {key, bytes})
    on_exit(fn -> :ets.delete(Store.ETS, key) end)

    agent = ExAgent.new(model: %Test{label: "Next answer"})
    opts = [agent: agent, agent_id: id, store: :ets]
    {:ok, server} = Server.start_link(opts)

    assert {:ok, history} = Server.history(server)

    assert for(%Message.Response{} = response <- history, do: Message.Response.text(response)) ==
             ["Order desk ready", "Order desk ready"]

    prior = ["Legacy chat", nil, "Legacy asynchronous turn", nil]

    assert {:ok, %{items: ^prior, output_guarded?: true}} =
             Server.history_page(server, projection: :chat)

    assert {:ok, %{output: "Next answer"}} = Server.chat(server, "Next question")
    assert :ok = GenServer.stop(server)
    {:ok, reopened} = Server.start_link(opts)
    assert {:ok, %{items: rows}} = Server.history_page(reopened, projection: :chat)
    assert rows == prior ++ ["Next question", "Next answer"]
  end

  test "a candidate snapshot with an explicit policy and no accepted rows uses that policy" do
    history = [
      Message.new_request([%Part.User{content: "previous question"}]),
      Message.new_response([%Part.Text{content: "previous answer"}])
    ]

    for {guarded, answer} <- [{true, nil}, {false, "previous answer"}] do
      id = "history-page-previous-policy-#{guarded}"
      snapshot = Snapshot.new(agent_id: id, history: history, output_guarded: guarded)
      refute Map.has_key?(Jason.decode!(Snapshot.serialize(snapshot)), "accepted_rows")
      assert :ok = Store.save_agent_snapshot(@snapshot_store, snapshot)

      {:ok, server} =
        Server.start_link(agent: ExAgent.new(model: %Test{}), agent_id: id, store: :ets)

      assert {:ok, %{items: ["previous question", ^answer], output_guarded?: ^guarded}} =
               Server.history_page(server, projection: :chat)
    end
  end

  test "accepted text evicts oldest first and expires a cursor that covered an evicted row" do
    first = String.duplicate("é", 1900)
    second = String.duplicate("ö", 1900)

    agent =
      ExAgent.new(
        model: %Test{script: ["one", "two"]},
        output_validators: [
          fn
            "one", _ -> {:ok, first}
            "two", _ -> {:ok, second}
          end
        ]
      )

    opts = [
      agent: agent,
      agent_id: "history-page-retention",
      store: :ets,
      max_history_bytes: 4096
    ]

    {:ok, server} = Server.start_link(opts)
    assert {:ok, %{output: ^first}} = Server.chat(server, "first")

    assert {:ok, %{items: ["first", ^first], head: old_head}} =
             Server.history_page(server, projection: :chat)

    assert {:ok, %{output: ^second}} = Server.chat(server, "second")
    assert {:error, :cursor_expired} = Server.history_page(server, since: old_head)
    assert {:ok, history} = Server.history(server)

    assert {:ok, %Snapshot{accepted_rows: [[3, ^second]]}} =
             Store.load_agent_snapshot(@snapshot_store, opts[:agent_id])

    :ok = GenServer.stop(server)
    {:ok, reopened} = Server.start_link(opts)

    assert {:ok, %{items: ["second", ^second], before: before}} =
             Server.history_page(reopened, projection: :chat, limit: 2)

    assert {:ok, %{items: ["first", nil]}} =
             Server.history_page(reopened, projection: :chat, before: before)

    :ok = GenServer.stop(reopened)
    limit = :erlang.external_size(history)
    assert limit < byte_size(second)
    {:ok, limited} = Server.start_link(Keyword.put(opts, :max_history_bytes, limit))
    assert {:ok, ^history} = Server.history(limited)

    assert {:ok, %{items: ["first", nil, "second", nil]}} =
             Server.history_page(limited, projection: :chat)
  end

  test "the replay buffer retains only the delta slice it charges" do
    server = sliced_response_server()
    {:ok, %{items: events}} = Server.events_since(server, nil)
    [delta] = for %{type: :text_delta, payload: %{text: text}} <- events, do: text
    assert byte_size(delta) == 96
    assert :binary.referenced_byte_size(delta) == byte_size(delta)
    :erlang.garbage_collect(server)
    {:binary, retained} = Process.info(server, :binary)
    refute Enum.any?(retained, fn {_, size, _} -> size == 16_384 end)
  end

  defp sliced_response_server do
    model = %Test{
      script: [
        fn ->
          slice = binary_part(:binary.copy("a", 16_384), 800, 96)
          assert :binary.referenced_byte_size(slice) == 16_384
          Message.new_response([%Message.Part.Text{content: slice}], finish_reason: :stop)
        end
      ]
    }

    {:ok, server} =
      Server.start_link(
        agent: ExAgent.new(model: model),
        event_buffer: [max_bytes: 8192],
        max_history_bytes: 8192
      )

    {:ok, _} = Server.chat(server, "sample", stream_text: true)
    server
  end

  test "guarded pages and events project the accepted Ecto output" do
    alias ExAgent.Test.DefaultOutput
    guard = Guardrail.output("accept", fn _ -> :ok end)
    final = %DefaultOutput{name: String.duplicate("accepted", 20), count: 1}

    agent =
      ExAgent.new(
        model: %Test{script: [~s({"name":"candidate","count":1})]},
        output: DefaultOutput,
        output_mode: :prompted,
        capabilities: [guard],
        output_validators: [fn _, _ -> {:ok, final} end]
      )

    {:ok, server} = Server.start_link(agent: agent)
    assert {:ok, %{output: ^final}} = Server.chat(server, "prompt")

    assert {:ok, %{items: ["prompt", text]}} =
             Server.history_page(server, projection: :visible_text)

    assert is_binary(text)
    projected = %{"name" => final.name, "count" => 1}
    assert Jason.decode!(text) == projected

    assert {:ok, %{items: events}} = Server.events_since(server, nil)
    assert [finished] = Enum.filter(events, &(&1.type == :run_finished))

    assert %{output: ^projected, output_kind: :structured, output_text: nil} = finished.payload

    assert %{"type" => "run_finished", "payload" => %{"output" => ^projected}} =
             finished |> Jason.encode!() |> Jason.decode!()

    assert %{"payload" => %{"output" => nil}} =
             finished |> Event.strip_content() |> Jason.encode!() |> Jason.decode!()

    assert {:ok, %{items: [:omitted]}} =
             Server.history_page(server, projection: :visible_text, max_bytes: 64)

    # The validated value can be much larger than the model response in history.
    large = %{final | name: String.duplicate("x", 8192)}

    {:ok, small_cache} =
      Server.start_link(
        agent: %{agent | output_validators: [fn _, _ -> {:ok, large} end]},
        max_history_bytes: 4096
      )

    assert {:ok, %{output: ^large}} = Server.chat(small_cache, "prompt")

    assert {:ok, %{items: ["prompt", nil]}} =
             Server.history_page(small_cache, projection: :visible_text)
  end

  defp seed(n, prefix \\ "row"),
    do: for(i <- 1..n, do: Message.new_request([%Message.Part.User{content: "#{prefix} #{i}"}]))
end
