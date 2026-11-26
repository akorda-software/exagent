defmodule ExAgent.MemoryPostgresTest do
  use ExUnit.Case, async: false

  # Skipped with the rest of :postgres when no database is available.
  @moduletag :postgres

  alias ExAgent.{Continuation, Memory, Message, Permissions, RunError, Store}
  alias ExAgent.Memory.Postgres
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test, as: TestModel

  @repo ExAgent.TestRepo
  @memory {Postgres, @repo}

  setup_all do
    :ok = Postgres.migrate(@repo)
    # Idempotent.
    :ok = Postgres.migrate(@repo)
    :ok
  end

  setup do
    scope = "pg-#{System.unique_integer([:positive])}"
    on_exit(fn -> Memory.clear(@memory, scope) end)
    {:ok, scope: scope}
  end

  test "tool reads and writes are private to Ecto observers while commands remain countable", %{
    scope: scope
  } do
    query = @repo.config()[:telemetry_prefix] ++ [:query]
    command = [:exagent, :memory, :command]
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(handler, [query, command], &__MODULE__.observe/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    path = "/memories/private"
    note = "private-note-sentinel"
    tool = Memory.tool(@memory, scope: scope)
    ctx = %ExAgent.RunContext{}

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        @repo.query!("SELECT 'memory-observer-control'")

        assert {:ok, _} =
                 tool.call.(ctx, %{"command" => "create", "path" => path, "file_text" => note})

        assert {:ok, contents} = tool.call.(ctx, %{"command" => "view", "path" => path})
        assert contents =~ note

        assert {:ok, _} =
                 tool.call.(ctx, %{"command" => "create", "path" => path, "file_text" => note})

        assert {:ok, _} = tool.call.(ctx, %{"command" => "delete", "path" => path})
        assert {:ok, 0} = Postgres.store(@repo, scope, 0, %{})
      end)

    assert log =~ "memory-observer-control"
    refute log =~ note
    refute log =~ scope
    refute log =~ "exagent_memory"
    assert_received {^query, _, %{result: {:ok, %{rows: [["memory-observer-control"]]}}}}
    refute_received {^query, _, _}

    for name <- [:create, :view, :create, :delete] do
      assert_received {^command, measurements, metadata}
      assert measurements == %{count: 1}
      assert metadata == %{command: name, status: :ok}
    end
  end

  def observe(event, measurements, metadata, owner),
    do: send(owner, {event, measurements, metadata})

  test "C7 restores a bounded data projection after a PostgreSQL approval", %{scope: scope} do
    store = Store.scoped({Store.Postgres, @repo}, "memory-preload")
    ref = %{"id" => "memory", "version" => "1"}

    config = %{
      id: scope,
      store: store,
      durability: :durable,
      expires_at: nil,
      lease_ms: 60_000,
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: ExAgent.PublishedContinuationFixture.codec()
    }

    path = "/memories/note"
    owner = self()

    call = %Part.ToolCall{
      tool_name: "memory",
      tool_call_id: "view",
      args: %{"command" => "view", "path" => path}
    }

    model = %TestModel{
      script: [
        {:tool_calls, [call]},
        fn messages, _ ->
          send(owner, {:sent, Message.parts(messages)})
          "restored"
        end
      ]
    }

    build = fn preload ->
      capability = Memory.capability(@memory, scope: scope, read_only: true, preload: preload)
      ExAgent.new(model: model, capabilities: [capability])
    end

    opts = [continuation: config, permissions: Permissions.new!(default: :ask)]

    assert {:ok, _} = Memory.update(@memory, scope, fn _ -> {:ok, %{path => "old"}} end)
    assert {:ok, %{status: :paused}} = ExAgent.run(build.(true), "read", opts)
    assert {:ok, record} = Store.load_record(store, :agent, scope)
    frame = record["execution"]["progress"]["runtime"]
    assert %{"version" => 1, "hash" => hash} = frame["memory_preload"]
    assert byte_size(hash) == 64

    assert {:ok, [request]} = Continuation.pending(store, scope)

    assert {:ok, %{continuation: resume}} =
             Continuation.decide(store, request, :approve,
               actor: "host",
               authorize: fn a, _, _ -> {:ok, a} end
             )

    assert {:error, %RunError{reason: :continuation_definition_changed}} =
             ExAgent.resume(build.(false), resume, opts)

    refute_received {:sent, _}
    assert {:ok, _} = Memory.update(@memory, scope, fn _ -> {:ok, %{path => "new"}} end)

    assert {:ok, %{output: "restored", request_count: 2, tool_calls: 1}} =
             ExAgent.resume(build.(mode: :data, max_bytes: 8_000), resume, opts)

    assert_received {:sent,
                     [
                       %Part.User{content: notes},
                       %Part.User{content: "read"},
                       ^call,
                       %Part.ToolReturn{status: :succeeded, content: viewed}
                     ]}

    assert notes =~ "<memory source=\"exagent.memory\" origin=\"persistent-notes\">"
    assert notes =~ "\nnew\n"
    assert viewed =~ "new"
  end

  test "reading one note does not retain the entire scope's JSON buffer", %{scope: scope} do
    note = String.duplicate("n", 128)
    files = %{"/memories/note" => note, "/memories/archive" => String.duplicate("a", 96 * 1024)}
    assert {:ok, ^files} = Memory.update(@memory, scope, fn _ -> {:ok, files} end)

    assert {:ok, %{"/memories/note" => retained}} = Memory.files(@memory, scope)
    assert retained == note
    assert :binary.referenced_byte_size(retained) == byte_size(note)
  end

  test "compare-and-swap, delete and versions that are never reused", %{scope: scope} do
    assert {:ok, 0, %{}} = Postgres.load(@repo, scope)
    assert {:ok, 0} = Postgres.store(@repo, scope, 0, %{})
    assert {:ok, v1} = Postgres.store(@repo, scope, 0, %{"/memories/a" => "1"})
    assert {:error, :conflict} = Postgres.store(@repo, scope, 0, %{"/memories/a" => "x"})
    assert {:error, :conflict} = Postgres.store(@repo, scope, 0, %{})
    assert {:ok, v2} = Postgres.store(@repo, scope, v1, %{"/memories/a" => "2"})
    assert {:error, :conflict} = Postgres.store(@repo, scope, v1, %{"/memories/a" => "stale"})
    assert {:ok, 0} = Postgres.store(@repo, scope, v2, %{})
    assert {:ok, v3} = Postgres.store(@repo, scope, 0, %{"/memories/a" => "3"})
    assert v3 not in [v1, v2]
    assert {:error, :conflict} = Postgres.store(@repo, scope, v1, %{"/memories/a" => "stale"})
    assert {:ok, ^v3, %{"/memories/a" => "3"}} = Postgres.load(@repo, scope)
  end

  test "unexpected versions preserve an existing row and leave an absent scope absent", %{
    scope: scope
  } do
    files = %{"/memories/a" => "original"}
    assert {:ok, version} = Postgres.store(@repo, scope, 0, files)
    {:ok, ets_version} = Memory.ETS.store(Memory.ETS, scope, 0, files)
    on_exit(fn -> Memory.ETS.store(Memory.ETS, scope, ets_version, %{}) end)
    max = 9_223_372_036_854_775_807
    absent = scope <> "-absent"

    for token <- [max, max + 1, ets_version],
        target <- [scope, absent],
        replacement <- [%{}, %{"/memories/a" => "new"}] do
      assert {:error, :conflict} = Postgres.store(@repo, target, token, replacement)
    end

    assert {:ok, ^version, ^files} = Postgres.load(@repo, scope)
    assert {:ok, 0, %{}} = Postgres.load(@repo, absent)
  end

  test "two exclusive creates preserve the winning writer's content", %{scope: scope} do
    tool = Memory.tool(@memory, scope: scope, overwrite_on_create: false)

    results =
      Task.async_stream(["first", "second"], fn text ->
        args = %{"command" => "create", "path" => "/memories/name", "file_text" => text}
        {text, tool.call.(%ExAgent.RunContext{}, args)}
      end)
      |> Enum.to_list()

    assert [winner] =
             for({:ok, {text, {:ok, "File created successfully" <> _}}} <- results, do: text)

    assert [_] =
             for(
               {:ok, {text, {:tool_error, "Error: /memories/name already exists." <> _}}} <-
                 results,
               do: text
             )

    assert {:ok, %{"/memories/name" => ^winner}} = Memory.files(@memory, scope)
  end

  test "the tool works end to end and keeps concurrent edits", %{scope: scope} do
    tool = Memory.tool(@memory, scope: scope)
    ctx = %ExAgent.RunContext{}

    assert {:ok, _} =
             tool.call.(ctx, %{
               "command" => "create",
               "path" => "/memories/notes.md",
               "file_text" => "ünïcode ✓\n"
             })

    results =
      1..10
      |> Task.async_stream(
        fn n ->
          tool.call.(ctx, %{
            "command" => "create",
            "path" => "/memories/n#{n}",
            "file_text" => "x"
          })
        end,
        max_concurrency: 10
      )
      |> Enum.map(fn {:ok, result} -> result end)

    {:ok, files} = Memory.files(@memory, scope)
    assert files["/memories/notes.md"] == "ünïcode ✓\n"
    assert map_size(files) - 1 == Enum.count(results, &match?({:ok, _}, &1))
  end

  test "custom table names are validated" do
    assert_raise ArgumentError, fn -> Postgres.migrate(@repo, "bad name") end

    assert_raise ArgumentError, fn ->
      Postgres.load({@repo, table: String.duplicate("a", 49)}, "s")
    end

    assert :ok = Postgres.migrate(@repo, "exagent_memory_custom")
    assert {:ok, 0, %{}} = Postgres.load({@repo, table: "exagent_memory_custom"}, "s")
  end
end
