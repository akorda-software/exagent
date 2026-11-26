# Compare the former journal scan with the header page, using one private
# PostgreSQL connection pool and the same physical page for both reads.
defmodule ExAgent.ContinuationHeaderProbe do
  alias ExAgent.{Continuation, RuntimeIdentity, Store, TestRepo}
  alias ExAgent.Continuation.RunHeader
  alias ExAgent.Store.Postgres
  alias ExAgent.Test.ContinuationFixtures, as: Fixture

  @scope "page-benchmark"
  @records 48
  @payload_bytes 128 * 1024
  @limit 16
  @warmups 6
  @samples 40

  defmodule MeasuredRepo do
    def query(sql, params, opts) do
      with {:ok, result} <- TestRepo.query(sql, params, opts) do
        bytes =
          Enum.sum_by(result.rows, fn row ->
            row |> Enum.filter(&is_binary/1) |> Enum.sum_by(&byte_size/1)
          end)

        Process.put(__MODULE__, {bytes, sql, params})
        {:ok, result}
      end
    end
  end

  def run do
    "1" = System.fetch_env!("EXAGENT_OFFLINE")
    port = String.to_integer(System.fetch_env!("EXAGENT_PG_PORT"))
    true = port in 1024..65_535 and port not in [5432, 55433]
    {:ok, _} = Application.ensure_all_started(:postgrex)

    {:ok, observer} =
      Postgrex.start_link(
        hostname: "127.0.0.1",
        port: port,
        username: "postgres",
        database: "exagent_test"
      )

    schema = RuntimeIdentity.generate_id("exagent_c7_headers_")
    Postgrex.query!(observer, "CREATE SCHEMA #{schema}", [])

    try do
      {:ok, repo} =
        TestRepo.start_link(
          hostname: "127.0.0.1",
          port: port,
          log: false,
          pool_size: 1,
          parameters: [search_path: schema]
        )

      try do
        [[version, block_size]] =
          TestRepo.query!("SELECT version(), current_setting('block_size')").rows

        print(%{
          postgres: version,
          block_bytes: String.to_integer(block_size),
          records_per_layout: @records,
          payload_bytes_per_record: @payload_bytes,
          page_limit: @limit,
          warmup_pages_per_path: @warmups,
          measured_pages_per_path: @samples
        })

        compare("runs_inline", false)
        compare("runs_segments", true)
      after
        Supervisor.stop(repo)
      end
    after
      Postgrex.query!(observer, "DROP SCHEMA #{schema} CASCADE", [])
      GenServer.stop(observer)
    end
  end

  defp compare(table, segments?) do
    :ok = Postgres.migrate(TestRepo, table)

    if segments? do
      for sql <- Postgres.migration_sql(:up, version: 3, table: table), do: TestRepo.query!(sql)
    end

    opts = [table: table, segments: segments?]
    writer = Store.scoped({Postgres, {TestRepo, opts}}, @scope)
    reader = Store.scoped({Postgres, {MeasuredRepo, opts}}, @scope)

    for n <- 1..@records do
      id = "run-" <> String.pad_leading(Integer.to_string(n), 3, "0")
      payload = :crypto.strong_rand_bytes(div(@payload_bytes, 4) * 3) |> Base.encode64()

      create =
        put_in(Fixture.create(id), ["payload", "snapshot", "metadata"], %{"body" => payload})

      {:ok, _} = Store.transition(writer, :agent, id, :absent, create)
    end

    TestRepo.query!("ANALYZE #{table}")

    samples =
      for sample <- 1..(@warmups + @samples) do
        {before, after_scan} =
          if rem(sample, 2) == 0 do
            after_scan = measure(fn -> Continuation.list_runs(reader, limit: @limit) end)
            {measure(fn -> full_page(reader) end), after_scan}
          else
            {measure(fn -> full_page(reader) end),
             measure(fn -> Continuation.list_runs(reader, limit: @limit) end)}
          end

        true = before.page == after_scan.page and not is_nil(before.page.cursor)
        {Map.delete(before, :page), Map.delete(after_scan, :page)}
      end
      |> Enum.drop(@warmups)

    {old, headers} = Enum.unzip(samples)
    print(%{layout: table, full_journal: stats(old), run_headers: stats(headers)})
  end

  defp full_page(store) do
    {:ok, page} =
      Store.scan_records(store, [limit: @limit, after: nil], {:continuation_runs_v1, nil})

    {:ok, %{page | items: Enum.map(page.items, &RunHeader.summary/1)}}
  end

  defp measure(read) do
    {elapsed, {:ok, page}} = :timer.tc(read)
    {bytes, sql, params} = Process.delete(MeasuredRepo)
    %{elapsed: elapsed, page: page, bytes: bytes, sql: sql, params: params}
  end

  defp stats([first | _] = samples) do
    times = samples |> Enum.map(& &1.elapsed) |> Enum.sort()
    p95 = Enum.at(times, ceil(0.95 * length(times)) - 1)
    [bytes] = Enum.uniq_by(samples, & &1.bytes) |> Enum.map(& &1.bytes)

    [[[explain]]] =
      TestRepo.query!(
        "EXPLAIN (ANALYZE, BUFFERS, SERIALIZE BINARY, FORMAT JSON) " <> first.sql,
        first.params
      ).rows

    plan = explain["Plan"]
    serialize = explain["Serialization"]

    %{
      returned_field_bytes: bytes,
      p95_ms: p95 / 1000,
      explain_shared_hit_blocks: plan["Shared Hit Blocks"] + serialize["Shared Hit Blocks"],
      explain_shared_read_blocks: plan["Shared Read Blocks"] + serialize["Shared Read Blocks"]
    }
  end

  defp print(row), do: IO.puts(Jason.encode!(row))
end

ExAgent.ContinuationHeaderProbe.run()
