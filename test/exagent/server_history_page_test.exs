defmodule ExAgent.ServerHistoryPageTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Guardrail, Message, Models.Test, Server, Session}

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

    assert {:ok, %{items: items, output_guarded?: true}} =
             Server.history_page(server, projection: :visible_text)

    assert "published" in items
    refute "denied" in items or "candidate" in items
    GenServer.stop(server)
    {:ok, restored} = Server.start_link(opts)
    assert {:ok, %{items: items}} = Server.history_page(restored, projection: :visible_text)
    refute "candidate" in items
    assert "first" in items
  end

  defp seed(n, prefix \\ "row"),
    do: for(i <- 1..n, do: Message.new_request([%Message.Part.User{content: "#{prefix} #{i}"}]))
end
