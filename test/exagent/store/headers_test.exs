defmodule ExAgent.Store.HeadersTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Message, RuntimeIdentity, Store, TestRepo}
  alias ExAgent.Server.Snapshot
  alias ExAgent.Test.{ContinuationFixtures, DocumentationSnippet}

  defmodule HeaderRepo do
    # Count actual field payloads returned by PostgreSQL. The timestamptz binary
    # field is eight bytes. Transport framing and client allocations are separate.
    def query(sql, params, opts) do
      if Process.get(:explain_header) do
        %{rows: [[[%{"Plan" => plan}]]]} =
          TestRepo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " <> sql, params, opts)

        Process.put(:header_plan, plan)
      end

      with {:ok, result} <- TestRepo.query(sql, params, opts) do
        bytes =
          for row <- result.rows, field <- row, reduce: 0 do
            acc -> acc + if(is_binary(field), do: byte_size(field), else: 8)
          end

        Process.put(:field_bytes, bytes)
        {:ok, result}
      end
    end
  end

  defmodule HeaderAdapter do
    def list_agent_headers(reply, _, _, _), do: reply
  end

  defmodule ExplainingRepo do
    def query(sql, params, opts) do
      %{rows: [[[plan]]]} =
        TestRepo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " <> sql, params, opts)

      send(self(), {:header_plan, plan["Plan"]})
      TestRepo.query(sql, params, opts)
    end
  end

  defp store(:ets) do
    start_supervised!({Store.ETS, name: __MODULE__.Snapshots})
    {Store.ETS, __MODULE__.Snapshots}
  end

  defp store(:postgres) do
    table = "headers_test_#{System.unique_integer([:positive])}"
    :ok = Store.Postgres.migrate(TestRepo, table)

    on_exit(fn ->
      for v <- [2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: v, table: table),
          do: TestRepo.query!(sql, [])
    end)

    {Store.Postgres, {TestRepo, table: table}}
  end

  for adapter <- [:ets, :postgres] do
    @adapter adapter
    if adapter == :postgres, do: @tag(:postgres)

    test "#{adapter} pages confirmed headers across mutations, excludes C7, sessions and neighbors" do
      store = store(@adapter)
      own = Store.scoped(store, "%_Ŀ")
      other = Store.scoped(store, "%_ľ")

      for target <- [own, other, store] do
        assert {:ok, %{items: [], cursor: nil}} = Store.list_agent_headers(target)

        for id <- ["", "same", "é", "page"] do
          assert :ok = Store.save_agent_snapshot(target, Snapshot.new(agent_id: id, revision: 7))
        end
      end

      assert {:ok, _} =
               Store.transition(
                 own,
                 :agent,
                 "record",
                 :absent,
                 ContinuationFixtures.create("record")
               )

      session = %ExAgent.Session.Snapshot{
        session_id: "session",
        status: :created,
        participants: [],
        policy_mod: "ExamplePolicy",
        policy_state: %{}
      }

      assert :ok = Store.save_session_snapshot(own, session)

      for target <- [own, store] do
        assert {:ok, %{items: [first, second], cursor: cursor}} =
                 Store.list_agent_headers(target, limit: 2)

        assert is_binary(cursor)

        assert {:error, :invalid_scan} =
                 Store.list_agent_headers(Store.scoped({HeaderAdapter, {:ok, []}}, "%_Ŀ"),
                   after: cursor
                 )

        assert Map.keys(first) |> Enum.sort() == [:agent_id, :revision, :updated_at]
        assert %DateTime{} = first.updated_at
        assert first.revision == 7
        assert {:error, :invalid_scan} = Store.list_agent_headers(other, after: cursor)
        assert {:error, :invalid_scan} = Store.list_agent_headers(target, after: cursor <> "!")

        # Deleting the exact cursor row still permits the next keyset seek.
        assert :ok = Store.delete_agent_snapshot(target, second.agent_id)

        assert {:ok, %{items: [third, fourth], cursor: nil}} =
                 Store.list_agent_headers(target, after: cursor, limit: 2)

        assert Enum.sort([first.agent_id, second.agent_id, third.agent_id, fourth.agent_id]) ==
                 Enum.sort(["", "same", "é", "page"])

        advance = Snapshot.new(agent_id: first.agent_id, revision: 8)
        assert :ok = Store.save_agent_snapshot(target, advance)

        assert {:error, :superseded} =
                 Store.save_agent_snapshot(target, %{advance | revision: 10})

        assert {:ok, %{items: [latest | rest], cursor: nil}} = Store.list_agent_headers(target)
        assert latest.agent_id == first.agent_id
        assert latest.revision == 8
        assert Enum.all?(rest, &(&1.revision == 7))
      end
    end

    if adapter == :postgres, do: @tag(:postgres)

    test "#{adapter} image inventory retains a bounded header page in the reader" do
      store = store(@adapter)
      writer = Store.scoped(store, "load")
      image = png()

      part = %Message.Part.User{
        content: [%{"type" => "image", "media_type" => "image/png", "data" => image}]
      }

      for n <- 1..8 do
        snap = Snapshot.new(agent_id: "image-#{n}", history: [Message.new_request([part])])
        assert :ok = Store.save_agent_snapshot(writer, snap)
      end

      reader = Store.scoped(probe_store(store), "load")

      page = measure(fn -> Store.list_agent_headers(reader, limit: 2) end)
      full = measure(fn -> Store.list_agent_snapshots(reader) end)
      assert page.result_bytes < 2_048
      assert full.result_bytes > 8 * 256 * 1024
      assert page.memory < full.memory

      if @adapter == :postgres do
        assert page.field_bytes < 512
        assert full.field_bytes > 8 * 256 * 1024
      end

      if System.get_env("EXAGENT_HEADER_PROBE") == "1",
        do: IO.puts("header probe #{@adapter} page=#{inspect(page)} full=#{inspect(full)}")
    end
  end

  defp probe_store({Store.Postgres, {TestRepo, opts}}), do: {Store.Postgres, {HeaderRepo, opts}}
  defp probe_store(store), do: store

  @tag :postgres
  test "an unscoped header page skips the reserved range even when it has no rows" do
    {Store.Postgres, {TestRepo, table: table}} = writer = store(:postgres)

    {keys, bodies} =
      for n <- 1..12_000 do
        {:ok, key} = RuntimeIdentity.key("populated", :agent, Integer.to_string(n))
        {"agent:" <> key, Jason.encode!(%{"agent_id" => key, "revision" => 0})}
      end
      |> Enum.unzip()

    TestRepo.query!(
      "INSERT INTO #{table} (key, data) SELECT * FROM unnest($1::text[], $2::text[])",
      [keys, bodies],
      log: false,
      telemetry_event: nil
    )

    TestRepo.query!("ANALYZE #{table}")
    reader = {Store.Postgres, {ExplainingRepo, table: table}}
    scoped = Store.scoped(reader, "populated")
    assert {:ok, %{items: [_]}} = Store.list_agent_headers(scoped, limit: 1)
    assert_received {:header_plan, scoped_plan}
    assert {:ok, %{items: [], cursor: nil}} = Store.list_agent_headers(reader, limit: 1)
    assert_received {:header_plan, empty_plan}

    left = "exagent.scope.v1"
    right = "exagent.scope.v1;"

    for id <- [left, right] do
      assert :ok = Store.save_agent_snapshot(writer, Snapshot.new(agent_id: id))
    end

    assert {:ok, %{items: [%{agent_id: ^left}], cursor: cursor}} =
             Store.list_agent_headers(reader, limit: 1)

    assert_received {:header_plan, first_plan}

    assert {:ok, %{items: [%{agent_id: ^right}], cursor: nil}} =
             Store.list_agent_headers(reader, limit: 1, after: cursor)

    assert_received {:header_plan, second_plan}

    plans = [scoped: scoped_plan, empty: empty_plan, first: first_plan, next: second_plan]
    buffers = fn plan -> plan["Shared Hit Blocks"] + plan["Shared Read Blocks"] end

    if System.get_env("EXAGENT_HEADER_PROBE") == "1",
      do:
        IO.inspect(Enum.map(plans, fn {label, plan} -> {label, buffers.(plan)} end),
          label: "header page shared blocks"
        )

    for {_, plan} <- plans, do: assert(buffers.(plan) < 64)
  end

  defp png do
    # One real 512 x 512 grayscale PNG with incompressible pixel data.
    pixels = for _ <- 1..512, into: <<>>, do: <<0, :crypto.strong_rand_bytes(512)::binary>>

    chunk = fn type, bytes ->
      <<byte_size(bytes)::32, type::binary, bytes::binary, :erlang.crc32(type <> bytes)::32>>
    end

    Base.encode64(
      <<137, "PNG\r\n", 26, 10>> <>
        chunk.("IHDR", <<512::32, 512::32, 8, 0, 0, 0, 0>>) <>
        chunk.("IDAT", :zlib.compress(pixels)) <> chunk.("IEND", "")
    )
  end

  defp measure(fun) do
    Task.async(fn ->
      {:ok, result} = fun.()
      :erlang.garbage_collect()
      [memory: memory, binary: binaries] = Process.info(self(), [:memory, :binary])
      referenced = binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      %{
        memory: memory + referenced,
        result_bytes: :erlang.external_size(result),
        field_bytes: Process.get(:field_bytes)
      }
    end)
    |> Task.await()
  end

  test "ETS pages the header index independently of body integrity" do
    {Store.ETS, table} = store = store(:ets)

    for n <- 1..101 do
      assert :ok = Store.save_agent_snapshot(store, Snapshot.new(agent_id: Integer.to_string(n)))
    end

    :ets.insert(table, {{:agent, "1"}, "corrupt bytes"})
    assert {:error, :invalid_snapshot} = Store.list_agent_snapshots(store)
    assert {:ok, %{items: [%{agent_id: "1"} | _] = normal}} = Store.list_agent_headers(store)
    assert length(normal) == 50

    assert {:ok, %{items: largest, cursor: cursor}} =
             Store.list_agent_headers(store, limit: 100)

    assert length(largest) == 100
    assert {:ok, %{items: [_], cursor: nil}} = Store.list_agent_headers(store, after: cursor)
  end

  test "invalid scans and unavailable or unsupported reads never return an empty success" do
    for opts <- [
          %{limit: 10},
          nil,
          [limit: 0],
          [limit: 101],
          [limit: 1.0],
          [after: false],
          [other: true],
          [limit: 1, limit: 2]
        ] do
      assert_raise ArgumentError, fn -> Store.list_agent_headers({__MODULE__, nil}, opts) end
    end

    assert {:error, :unsupported_store_capability} = Store.list_agent_headers({__MODULE__, nil})
    raw = :ets.new(:legacy, [:set])
    assert {:error, :unsupported_store_capability} = Store.list_agent_headers({Store.ETS, raw})
    :ets.delete(raw)
    assert {:error, :unavailable} = Store.list_agent_headers({Store.ETS, raw})

    header = %{agent_id: "a", revision: 1, updated_at: DateTime.utc_now()}

    assert {:error, :invalid_store_return} =
             Store.list_agent_headers(Store.scoped({HeaderAdapter, {:ok, [header]}}, "team"))

    for rows <- [
          nil,
          [:bad],
          [header | :improper],
          [header, header],
          [%{header | revision: -1}],
          [%{header | updated_at: nil}]
        ] do
      assert {:error, :invalid_store_return} =
               Store.list_agent_headers({HeaderAdapter, {:ok, rows}})
    end

    assert {:error, :unavailable} =
             Store.list_agent_headers({HeaderAdapter, {:error, :unavailable}})
  end

  @tag :postgres
  test "migration guide reads SQL headers before and after applying its v2 DDL" do
    guide = "docs/guides/migration.md"
    heading = "### PostgreSQL snapshot headers"
    ddl = DocumentationSnippet.block(guide, heading)
    query = DocumentationSnippet.block(guide, heading, 2)
    table = "my_snapshots"
    repo_config = {TestRepo, table: table}
    workspace = "order-desk"
    scope = Store.scoped({Store.Postgres, repo_config}, workspace)
    bindings = [repo_config: repo_config, workspace: workspace]

    [create] = Store.Postgres.migration_sql(:up, version: 1, table: table)
    TestRepo.query!(create)

    on_exit(fn ->
      for version <- [2, 1],
          sql <- Store.Postgres.migration_sql(:down, version: version, table: table),
          do: TestRepo.query!(sql)
    end)

    assert :ok = Store.save_agent_snapshot(scope, Snapshot.new(agent_id: "orders", revision: 7))
    assert {:ok, %{agent_id: "orders", revision: 7}} = Store.load_agent_snapshot(scope, "orders")

    assert {{:error, %Postgrex.Error{postgres: %{code: :undefined_column, message: message}}}, _} =
             DocumentationSnippet.eval(query, bindings)

    assert message =~ "snapshot_revision"

    prolog = """
    defmodule #{inspect(__MODULE__.GuideMigration)} do
      defp execute(sql), do: ExAgent.TestRepo.query!(sql)
    """

    {{:module, migration, _, _}, _} =
      DocumentationSnippet.eval(%{ddl | code: ddl.code <> "end\n"}, [], prolog)

    assert {:ok, :ok} = TestRepo.transaction(&migration.up/0)

    assert {{:ok,
             %{items: [%{agent_id: "orders", revision: 7, updated_at: %DateTime{}}], cursor: nil}},
            _} = DocumentationSnippet.eval(query, bindings)

    assert {:ok, :ok} = TestRepo.transaction(&migration.down/0)

    assert {{:error, %Postgrex.Error{postgres: %{code: :undefined_column}}}, _} =
             DocumentationSnippet.eval(query, bindings)

    assert {:ok, %{agent_id: "orders", revision: 7}} = Store.load_agent_snapshot(scope, "orders")
  end

  @tag :postgres
  test "an unscoped cursor crosses the reserved key range with bounded database reads" do
    {Store.Postgres, {TestRepo, table: table}} = writer = store(:postgres)
    before = "exagent.scope.v1"
    after_gap = before <> ";"

    for id <- [before, after_gap, "z", "zz"] do
      assert :ok = Store.save_agent_snapshot(writer, Snapshot.new(agent_id: id, revision: 7))
    end

    hidden =
      for i <- 1..4096 do
        {:ok, key} = RuntimeIdentity.key("crowded", :agent, Integer.to_string(i))
        key
      end

    TestRepo.query!(
      """
      INSERT INTO #{table} (key, data)
      SELECT 'agent:' || key, json_build_object('agent_id', key, 'revision', 7)::text
      FROM unnest($1::text[]) AS keys(key)
      """,
      [hidden],
      log: false
    )

    TestRepo.query!("ANALYZE #{table}")
    reader = probe_store(writer)

    assert {:ok, %{items: [%{agent_id: ^before}], cursor: cursor}} =
             Store.list_agent_headers(reader, limit: 1)

    Process.put(:explain_header, true)

    assert {:ok, %{items: [%{agent_id: ^after_gap}, %{agent_id: "z"}], cursor: next}} =
             Store.list_agent_headers(reader, after: cursor, limit: 2)

    Process.delete(:explain_header)
    plan = Process.delete(:header_plan)
    assert plan["Shared Hit Blocks"] + plan["Shared Read Blocks"] <= 32

    assert {:ok, %{items: [%{agent_id: "zz"}], cursor: nil}} =
             Store.list_agent_headers(reader, after: next)
  end

  @tag :postgres
  test "v2 projects existing v1 rows, preserves source bytes and timestamps, tracks old SQL writers" do
    table = "old_snapshot_headers"
    store = {Store.Postgres, {TestRepo, table: table}}
    scope = Store.scoped(store, "older")

    assert {:ok, :done} =
             TestRepo.transaction(fn ->
               [create] = Store.Postgres.migration_sql(:up, version: 1, table: table)
               TestRepo.query!(create)
               {:ok, key} = RuntimeIdentity.key("older", :agent, "legacy")

               old =
                 Jason.encode!(%{
                   "agent_id" => key,
                   "version" => 1,
                   "metadata" => %{"sample" => <<0>>}
                 })

               insert =
                 "INSERT INTO #{table} (key,data,updated_at) VALUES ($1,$2,'2004-01-02T03:04:05Z')"

               TestRepo.query!(insert, ["agent:" <> key, old])

               record_key = {"older", :agent, "record"}

               {:ok, %{record: record}} =
                 ExAgent.Continuation.Transition.apply(
                   nil,
                   record_key,
                   :absent,
                   ContinuationFixtures.create("record"),
                   1_000
                 )

               {:ok, {:agent, physical_id}} = ExAgent.Continuation.Record.key(record_key)
               {:ok, bytes} = ExAgent.Continuation.Record.encode(record, record_key)
               TestRepo.query!(insert, ["agent:" <> physical_id, bytes])

               assert :ok = Store.Postgres.migrate(TestRepo, table)
               assert :ok = Store.Postgres.migrate(TestRepo, table)
               assert {:ok, %{items: [head], cursor: nil}} = Store.list_agent_headers(scope)
               assert head.agent_id == "legacy"
               assert head.revision == 0
               assert DateTime.compare(head.updated_at, ~U[2004-01-02 03:04:05Z]) == :eq

               assert %{rows: [[^old]]} =
                        TestRepo.query!("SELECT data FROM #{table} WHERE key=$1", [
                          "agent:" <> key
                        ])

               literal = ~S(literal-\u0000)

               TestRepo.query!(insert, [
                 "agent:" <> literal,
                 Jason.encode!(%{"agent_id" => literal, "metadata" => %{"s" => <<0>>}})
               ])

               assert {:ok, %{items: [%{agent_id: ^literal}]}} = Store.list_agent_headers(store)

               # A valid header with a corrupt history is still browseable. Integrity
               # reads decode the body; malformed header data itself fails the page.
               bad =
                 Jason.encode!(%{"agent_id" => key, "revision" => 8, "message_history" => "[3]"})

               TestRepo.query!("UPDATE #{table} SET data=$1 WHERE key=$2", [bad, "agent:" <> key])
               assert {:ok, %{items: [%{revision: 8}]}} = Store.list_agent_headers(scope)
               assert {:error, :invalid_history} = Store.list_agent_snapshots(scope)
               TestRepo.query!("UPDATE #{table} SET data='{' WHERE key=$1", ["agent:" <> key])
               assert {:error, :invalid_snapshot} = Store.list_agent_headers(scope)

               for sql <- Store.Postgres.migration_sql(:down, version: 2, table: table),
                   do: TestRepo.query!(sql)

               assert %{rows: [["{"]]} =
                        TestRepo.query!("SELECT data FROM #{table} WHERE key=$1", [
                          "agent:" <> key
                        ])

               assert {:ok, _} = Store.load_record(scope, :agent, "record")
               [drop] = Store.Postgres.migration_sql(:down, version: 1, table: table)
               TestRepo.query!(drop)

               :done
             end)

    assert {:error, %Postgrex.Error{}} = Store.list_agent_headers(scope)
  end
end
