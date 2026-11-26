# Finite load probe for a private, disposable PostgreSQL on loopback. See the
# observability guide for setup and commands. The model and payloads are synthetic.
defmodule ExAgent.PostgresLoadProbe do
  alias ExAgent.{Conversations, Event, Jobs.Durable, Memory, Permissions, PubSub, Server, Store}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test
  alias ExAgent.Store.Postgres.Segments
  alias ExAgent.Tool.ResultStore.Postgres, as: Results
  alias ExAgent.{RuntimeIdentity, TestRepo}

  @timeout 120_000
  @ref %{"id" => "pg-load", "version" => "1"}
  @conversations __MODULE__.Conversations
  @notice_servers __MODULE__.NoticeServers
  @oban __MODULE__.Oban
  @queue :pg_load
  @scenarios ~w(conversations jobs results memory headers)

  defmodule MeasuredStore do
    alias ExAgent.Store.Postgres

    def capabilities({_, config}), do: Postgres.capabilities(config)
    def load_record({_, config}, key), do: Postgres.load_record(config, key)

    def scan_records({_, config}, namespace, query),
      do: Postgres.scan_records(config, namespace, query)

    def transition({samples, config}, key, revision, command) do
      measure(samples, :checkpoint, fn ->
        Postgres.transition(config, key, revision, command)
      end)
    end

    def turn_admission({samples, config}, scope, key, action) do
      measure(samples, :turn_admission, fn ->
        Postgres.turn_admission(config, scope, key, action)
      end)
    end

    defp measure(samples, kind, fun) do
      {us, result} = :timer.tc(fun)
      :ets.insert(samples, {kind, us})
      result
    end
  end

  defmodule Worker do
    use ExAgent.Jobs.Durable, queue: :pg_load, max_attempts: 1

    @impl ExAgent.Jobs.Durable
    def resolve(_namespace, ref),
      do:
        {:ok, ExAgent.new(model: %Test{label: "job complete"}),
         ExAgent.PostgresLoadProbe.continuation_binding(ref), []}

    @impl ExAgent.Jobs.Durable
    def server(namespace, id), do: ExAgent.PostgresLoadProbe.notice_server(namespace, id)
  end

  defmodule ObanMigration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: prefix(), create_schema: false)
  end

  defmodule ExplainRepo do
    defdelegate transact(fun, opts), to: TestRepo

    def query(sql, params, opts) do
      case Process.get({__MODULE__, :explain}) do
        :headers ->
          capture(sql, params, opts)
          TestRepo.query(sql, params, opts)

        :trim ->
          # ANALYZE executes the mutation. The result store only requires a
          # successful trim, so do not delete the same rows a second time.
          if String.contains?(sql, "DELETE FROM exagent_tool_results"),
            do: {:ok, capture(sql, params, opts)},
            else: TestRepo.query(sql, params, opts)

        nil ->
          TestRepo.query(sql, params, opts)
      end
    end

    defp capture(sql, params, opts) do
      result = TestRepo.query!("EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) " <> sql, params, opts)
      [[[plan]]] = result.rows
      Process.put({__MODULE__, :plan}, plan)
      result
    end

    def explain(kind, fun) do
      Process.put({__MODULE__, :explain}, kind)
      {fun.(), Process.delete({__MODULE__, :plan})}
    after
      Process.delete({__MODULE__, :explain})
    end
  end

  def run(args) do
    "1" = System.fetch_env!("EXAGENT_OFFLINE")
    port = String.to_integer(System.fetch_env!("EXAGENT_PG_PORT"))
    true = port in 1024..65_535 and port not in [5432, 55433]

    {opts, names} =
      OptionParser.parse!(args,
        strict: [
          size: :integer,
          pool: :integer,
          concurrency: :integer,
          turns: :integer,
          headers: :integer,
          segments: :boolean
        ]
      )

    if names -- @scenarios != [], do: raise(ArgumentError, "unknown PostgreSQL load scenario")

    cfg = %{
      size: bounded(opts, :size, 100, 1..1000),
      pool: bounded(opts, :pool, 8, 2..48),
      concurrency: bounded(opts, :concurrency, 16, 1..128),
      turns: bounded(opts, :turns, 3, 1..20),
      headers: bounded(opts, :headers, 40_000, 1000..100_000),
      segments: Keyword.get(opts, :segments, false)
    }

    {:ok, observer} =
      Postgrex.start_link(
        hostname: "127.0.0.1",
        port: port,
        username: "postgres",
        database: "exagent_test"
      )

    schema = RuntimeIdentity.generate_id("exagent_pg_load_")
    Postgrex.query!(observer, "CREATE SCHEMA #{schema}", [])

    try do
      {:ok, repo} =
        TestRepo.start_link(
          hostname: "127.0.0.1",
          port: port,
          pool_size: cfg.pool,
          log: false,
          queue_target: 100,
          queue_interval: 1_000,
          parameters: [search_path: schema, application_name: schema]
        )

      try do
        [[version, buffers, fsync]] =
          query!(
            "SELECT current_setting('server_version'), current_setting('shared_buffers'), current_setting('fsync')"
          )

        row(
          "host",
          Map.merge(cfg, %{
            postgres: version,
            shared_buffers: buffers,
            fsync: fsync,
            elixir: System.version(),
            otp: System.otp_release(),
            schedulers: System.schedulers_online()
          })
        )

        :ok = Store.Postgres.migrate(TestRepo)

        if cfg.segments do
          for sql <- Store.Postgres.migration_sql(:up, version: 3), do: TestRepo.query!(sql)
        end

        for {name, scenario} <- [
              {"conversations", &conversations/1},
              {"jobs", &jobs/1},
              {"results", &results/1},
              {"memory", &memory/1},
              {"headers", &headers/1}
            ],
            names == [] or name in names do
          scenario.(Map.merge(cfg, %{observer: observer, schema: schema}))
        end
      after
        Supervisor.stop(repo)
      end
    after
      Postgrex.query!(observer, "DROP SCHEMA #{schema} CASCADE", [])
      GenServer.stop(observer)
    end
  end

  defp bounded(opts, key, default, range) do
    value = Keyword.get(opts, key, default)
    if value not in range, do: raise(ArgumentError, "#{key} out of range")
    value
  end

  def continuation_binding(ref) do
    %{
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }
  end

  defp server_options(agent, store) do
    config =
      Map.merge(continuation_binding(@ref), %{
        durability: :durable,
        expires_at: nil,
        lease_ms: @timeout
      })

    [agent: agent, store: store, continuation: config, pubsub: :local]
  end

  defp conversations(cfg) do
    samples = :ets.new(:pg_load_checkpoints, [:duplicate_bag, :public, write_concurrency: true])
    script = for turn <- 1..cfg.turns, item <- [tool_call(turn), "confirmed"], do: item
    tool = ExAgent.Tool.new(name: "load", takes_ctx: false, call: fn _ -> "ok" end)
    agent = ExAgent.new(model: %Test{script: script}, tools: [tool])
    names = Enum.map(1..cfg.size, &"chat-#{&1}")
    store_config = if cfg.segments, do: {TestRepo, segments: true}, else: TestRepo
    options = server_options(agent, {MeasuredStore, {samples, store_config}})
    namespace = "conversation-load"

    {:ok, owner} =
      Conversations.start_link(name: @conversations, server: fn _ -> options end)

    try do
      measured(cfg, "conversation_activate", names, fn id ->
        {:ok, _pid} = Conversations.ensure(@conversations, {namespace, id}, timeout: @timeout)
      end)

      for wave <- 1..cfg.turns do
        body = payload(3_072)
        wal_start = wal_position(cfg.observer)

        measured(cfg, "conversation_turn_#{wave}", names, fn id ->
          :ok = PubSub.subscribe({PubSub.Local, []}, Event.agent_topic(id, namespace))

          {:ok, receipt} =
            Conversations.call(@conversations, {namespace, id}, fn server ->
              prompt = "#{id}/#{wave}/#{body}"
              key = Server.new_admission_key(600_000)

              opts = [
                idempotency_key: key,
                queue: false,
                permissions: Permissions.new!(default: :ask)
              ]

              {:ok, %{status: :admitted, run_id: run_id}} =
                receipt = Server.send_message(server, prompt, opts)

              ^receipt = Server.send_message(server, prompt, opts)
              ^receipt = Server.receipt(server, key)

              wait_for_pause(run_id)
              {:ok, [approval]} = Server.pending(server)

              {:ok, %{continuation: reference}} =
                Server.decide(server, approval, :approve,
                  actor: :probe,
                  authorize: fn :probe, :approve, _ -> {:ok, "load"} end
                )

              {:ok, %{status: :succeeded, run_id: ^run_id, output: "confirmed"}} =
                Server.resume(server, reference, permissions: opts[:permissions])

              receipt
            end)

          true = is_binary(receipt.run_id)
        end)

        row("conversation_wal_#{wave}", %{inserted_bytes: wal_bytes(cfg.observer, wal_start)})

        for kind <- [:checkpoint, :turn_admission] do
          times = :ets.take(samples, kind) |> Enum.map(&elem(&1, 1))
          row("#{kind}_#{wave}", timings(times))
        end

        row("conversation_rows_#{wave}", snapshot_sizes(cfg.segments))
      end

      owners = Enum.map(names, &Conversations.whereis(@conversations, {namespace, &1}))
      row("conversation_owner_memory", process_memory(owners))

      # Observe expiry of a previously unseen key. This advances the floor,
      # leaving all still-live logical receipts in the journal.
      :expired =
        Conversations.call(@conversations, {namespace, hd(names)}, fn server ->
          {:error, :idempotency_expired} = Server.receipt(server, {1, "expired"})
          :expired
        end)
    after
      Supervisor.stop(owner)
    end
  end

  defp tool_call(turn) do
    call = %Part.ToolCall{tool_name: "load", tool_call_id: "turn-#{turn}", args: %{}}
    {:tool_calls, [call]}
  end

  defp wait_for_pause(run_id) do
    receive do
      {:exagent_event, %Event{type: :run_paused, run_id: ^run_id}} ->
        :ok

      {:exagent_event, %Event{type: :run_failed, run_id: ^run_id, payload: payload}} ->
        raise "unexpected failed conversation: #{inspect(payload.reason)}"
    after
      @timeout -> raise "checkpoint did not confirm a pause"
    end
  end

  defp wal_position(observer) do
    %{rows: [[position]]} =
      Postgrex.query!(observer, "SELECT pg_current_wal_insert_lsn()::text", [])

    position
  end

  defp wal_bytes(observer, position) do
    %{rows: [[bytes]]} =
      Postgrex.query!(
        observer,
        "SELECT pg_wal_lsn_diff(pg_current_wal_insert_lsn(), $1::text::pg_lsn)::bigint",
        [position]
      )

    bytes
  end

  defp snapshot_sizes(segments?) do
    data = if segments?, do: Segments.projection("exagent_snapshots", "root"), else: "root.data"

    rows =
      query!("""
      SELECT split_part(key, ':', 1), count(*), sum(octet_length(#{data}))::bigint,
             max(octet_length(#{data})), sum(pg_column_size(root.data))::bigint
      FROM exagent_snapshots AS root GROUP BY 1 ORDER BY 1
      """)

    [[entries]] =
      query!("""
      SELECT coalesce(sum((SELECT count(*) FROM jsonb_object_keys(data::jsonb->'entries'))), 0)::bigint
      FROM exagent_snapshots WHERE key LIKE 'admission:%'
      """)

    groups =
      for [kind, n, bytes, max, stored] <- rows, into: %{} do
        {kind, %{rows: n, json_bytes: bytes, max_json_bytes: max, stored_data_bytes: stored}}
      end

    Map.merge(relation_size("exagent_snapshots"), %{groups: groups, admission_entries: entries})
  end

  defp process_memory(pids) do
    samples =
      for pid <- pids do
        :erlang.garbage_collect(pid)
        [memory: heap, binary: binaries] = Process.info(pid, [:memory, :binary])

        referenced =
          binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()

        {heap, referenced}
      end

    {heaps, binaries} = Enum.unzip(samples)

    %{
      owners: length(pids),
      owner_memory_bytes: distribution(heaps),
      owner_referenced_binary_bytes: distribution(binaries)
    }
  end

  def notice_server(namespace, id) do
    buckets = String.to_integer(namespace)
    key = {"job-notices", Integer.to_string(:erlang.phash2(id, buckets))}
    Conversations.via(@notice_servers, key)
  end

  defp jobs(cfg) do
    TestRepo.query!(Durable.migration_sql())
    :ok = Ecto.Migrator.up(TestRepo, 1, ObanMigration, prefix: cfg.schema, log: false)
    buckets = min(cfg.size, 32)

    options =
      server_options(
        ExAgent.new(model: %Test{label: "notice received"}),
        {Store.Postgres, TestRepo}
      )

    {:ok, owner} =
      Conversations.start_link(
        name: @notice_servers,
        server: fn _ -> Keyword.put(options, :max_pending, cfg.size) end
      )

    {:ok, oban} =
      Oban.start_link(
        name: @oban,
        repo: TestRepo,
        prefix: cfg.schema,
        plugins: false,
        queues: [{@queue, [limit: cfg.concurrency, paused: true]}]
      )

    try do
      notice_servers =
        for i <- 0..(buckets - 1) do
          {:ok, pid} =
            Conversations.ensure(@notice_servers, {"job-notices", Integer.to_string(i)})

          pid
        end

      handle = Durable.new(Worker, Integer.to_string(buckets), oban: @oban)
      ids = for _ <- 1..cfg.size, do: Durable.new_id(600_000)
      prompt = payload(3_072)

      for name <- ["job_admit", "job_admit_replay"] do
        measured(cfg, name, ids, fn id -> {:ok, ^id} = Durable.start(handle, id, @ref, prompt) end)
      end

      [[n]] = query!("SELECT count(*) FROM oban_jobs")
      true = n == cfg.size

      observe(cfg, "job_delivery", n, fn ->
        :ok = Oban.resume_queue(@oban, queue: @queue)
        await(fn -> delivered(n, n) end)
      end)

      await(fn -> drained?(notice_servers) end)

      # Reproduce one lost initial claimant, then exercise the public retirement
      # and wake path. Only the private receipt's lease is artificially aged.
      :ok = Oban.pause_queue(@oban, queue: @queue, local_only: true)
      await(fn -> match?(%{paused: true}, Oban.check_queue(@oban, queue: @queue)) end)
      retired = Durable.new_id(600_000)
      {:ok, ^retired} = Durable.start(handle, retired, @ref, prompt)
      {:ok, receipt} = Durable.Storage.read(handle, retired)
      {:ok, 1} = Durable.Storage.start(handle, receipt, @timeout)
      TestRepo.query!("UPDATE exagent_jobs SET starting_until = 0 WHERE id = $1", [retired])
      :ok = Durable.retire_start(handle, retired)
      {:ok, ^retired} = Durable.wake(handle, retired)
      :ok = Oban.resume_queue(@oban, queue: @queue)
      await(fn -> delivered(n + 1, n + 2) end)
      await(fn -> drained?(notice_servers) end)
      {:ok, %{status: :cancelled, notification: "admitted"}} = Durable.status(handle, retired)
      row("job_rows_before_prune", job_sizes(handle))

      # Age disposable rows instead of sleeping through two retention periods.
      TestRepo.query!("UPDATE exagent_jobs SET expires_at = 0")
      TestRepo.query!("UPDATE oban_jobs SET scheduled_at = scheduled_at - interval '1 hour'")

      measured(cfg, "job_receipt_prune", [retired | ids], fn id ->
        {:ok, 1} = Durable.prune(handle, id)
      end)

      {us, {:ok, oban_rows}} =
        :timer.tc(fn ->
          Oban.Engine.prune_jobs(Oban.config(@oban), Oban.Job, max_age: 60, limit: n + 2)
        end)

      true = length(oban_rows) == n + 2
      row("job_oban_prune", %{rows: length(oban_rows), us: us})
      {:error, :not_found} = Durable.status(handle, retired)
      {:error, :expired} = Durable.start(handle, retired, @ref, prompt)
      row("job_rows_after_prune", job_sizes(handle))
    after
      Supervisor.stop(oban)
      Supervisor.stop(owner)
    end
  end

  defp delivered(notices, jobs) do
    [[admitted, disabled]] =
      query!(
        "SELECT count(*) FILTER (WHERE notice = 'admitted'), count(*) FILTER (WHERE notice IN ('disabled', 'unconfirmed')) FROM exagent_jobs"
      )

    [[done, failed]] =
      query!(
        "SELECT count(*) FILTER (WHERE state = 'completed'), count(*) FILTER (WHERE state IN ('cancelled', 'discarded')) FROM oban_jobs"
      )

    if failed + disabled > 0,
      do: raise("job or notice failed (#{failed} jobs, #{disabled} notices)")

    admitted == notices and done == jobs
  end

  defp drained?(servers),
    do: Enum.all?(servers, &match?({:ok, %{status: :idle, pending: 0}}, Server.health(&1)))

  defp job_sizes(handle) do
    rows =
      query!("""
      SELECT phase, count(*), sum(octet_length(spec))::bigint,
             sum(pg_column_size(j))::bigint FROM exagent_jobs j GROUP BY phase
      """)

    [[jobs]] = query!("SELECT count(*) FROM oban_jobs")
    prefix = "agent:" <> RuntimeIdentity.namespace_prefix(Durable.store(handle).namespace)

    [[c7]] =
      TestRepo.query!("SELECT count(*) FROM exagent_snapshots WHERE left(key, length($1)) = $1", [
        prefix
      ]).rows

    %{oban_rows: jobs, c7_rows: c7, receipts: rows, relation: relation_size("exagent_jobs")}
  end

  defp results(cfg) do
    for sql <- Results.migration_sql(:up, version: 1), do: TestRepo.query!(sql)
    body = payload(3_072)
    refs = Enum.map(1..cfg.size, &Integer.to_string/1)

    shared =
      Results.new(TestRepo, scope: "shared", max_entries: 64, max_bytes: 64 * byte_size(body))

    measured(cfg, "results_independent", refs, fn ref ->
      handle = Results.new(TestRepo, scope: "scope-#{ref}")
      :ok = Results.put(handle, "run", ref, body)
      {:ok, ^body} = Results.fetch(handle, "run", ref)
    end)

    measured(cfg, "results_shared", refs, fn ref ->
      :ok = Results.put(shared, "run", ref, body)
    end)

    TestRepo.query!("ANALYZE exagent_tool_results")

    shared_probe =
      Results.new(ExplainRepo, scope: "shared", max_entries: 64, max_bytes: 64 * byte_size(body))

    {:ok, plan} =
      ExplainRepo.explain(:trim, fn -> Results.put(shared_probe, "run", "probe", body) end)

    row("results_trim_plan", %{plan: plan})

    [[n, bytes]] =
      query!("SELECT count(*), sum(octet_length(body))::bigint FROM exagent_tool_results")

    true = n == cfg.size + min(cfg.size + 1, 64)
    TestRepo.query!("UPDATE exagent_tool_results SET expires_at = now() - interval '1 second'")

    {us, deleted} =
      :timer.tc(fn ->
        Stream.repeatedly(fn ->
          {:ok, removed} = Results.cleanup_expired(TestRepo, 37)
          removed
        end)
        |> Enum.take_while(&(&1 > 0))
        |> Enum.sum()
      end)

    ^n = deleted
    row("results_cleanup", %{rows: n, bytes: bytes, deleted: deleted, batch: 37, us: us})
  end

  defp memory(cfg) do
    :ok = Memory.Postgres.migrate(TestRepo)
    store = {Memory.Postgres, TestRepo}
    short = payload(96)
    seed = %{"/memories/note" => short, "/memories/archive" => payload(73_728)}
    scopes = Enum.map(1..cfg.size, &"memory-#{&1}")

    measured(cfg, "memory_seed", scopes, fn scope ->
      {:ok, ^seed} = Memory.update(store, scope, fn _ -> {:ok, seed} end)
    end)

    measured(cfg, "memory_independent", scopes, fn scope ->
      {:ok, _} = Memory.update(store, scope, &{:ok, Map.put(&1, "/memories/note", short)})
      {:ok, %{"/memories/note" => ^short}} = Memory.files(store, scope)
    end)

    {:ok, %{"/memories/note" => note}} = Memory.files(store, hd(scopes))
    [[n, bytes]] = query!("SELECT count(*), sum(octet_length(data))::bigint FROM exagent_memory")

    row("memory_rows", %{
      rows: n,
      json_bytes: bytes,
      note_bytes: byte_size(note),
      note_backing_bytes: :binary.referenced_byte_size(note)
    })

    scope = "shared"

    {:ok, _} =
      Memory.update(store, scope, fn _ -> {:ok, Map.put(seed, "/memories/count", "0")} end)

    outcomes =
      measured(cfg, "memory_shared", scopes, fn _ ->
        case Memory.update(store, scope, fn files ->
               n = String.to_integer(files["/memories/count"])
               {:ok, Map.put(files, "/memories/count", Integer.to_string(n + 1))}
             end) do
          {:ok, _} -> :ok
          {:error, :conflict} -> :conflict
        end
      end)

    counts = Enum.frequencies(outcomes)
    {:ok, %{"/memories/count" => counter}} = Memory.files(store, scope)
    true = String.to_integer(counter) == Map.get(counts, :ok, 0)
    row("memory_shared_outcomes", counts)
  end

  defp headers(cfg) do
    table = "pg_load_headers"
    :ok = Store.Postgres.migrate(TestRepo, table)
    store = {Store.Postgres, {ExplainRepo, table: table}}
    scoped = Store.scoped(store, "browse")
    body = payload(768)

    ids =
      for i <- 1..cfg.headers do
        ns = if rem(i, 4) == 0, do: "neighbor", else: "browse"
        {:ok, key} = RuntimeIdentity.key(ns, :agent, "chat-#{i}")
        key
      end

    visible = ["aa" | Enum.map(1..64, &"zz-#{&1}")]

    for chunk <- Enum.chunk_every(ids ++ visible, 5_000) do
      TestRepo.query!(
        """
        INSERT INTO pg_load_headers (key, data)
        SELECT 'agent:' || key, json_build_object('agent_id', key, 'revision', 7, 'fixture', $2::text)::text
        FROM unnest($1::text[]) AS keys(key)
        """,
        [chunk, body]
      )
    end

    TestRepo.query!("ANALYZE pg_load_headers")
    explain_page("headers_unscoped", store, [limit: 50], 50)
    explain_page("headers_scoped", scoped, [limit: 50], 50)

    deep = div(cfg.headers * 3, 8 * 100)

    cursor =
      Enum.reduce(1..max(1, deep), nil, fn _, cursor ->
        {:ok, %{items: [_ | _], cursor: next}} =
          Store.list_agent_headers(scoped, after: cursor, limit: 100)

        true = is_binary(next)
        next
      end)

    explain_page("headers_scoped_deep", scoped, [after: cursor, limit: 50], 50)
  end

  defp explain_page(name, store, opts, count) do
    {{:ok, %{items: items}}, plan} =
      ExplainRepo.explain(:headers, fn -> Store.list_agent_headers(store, opts) end)

    ^count = length(items)
    row(name, %{items: count, plan: plan})
  end

  defp query!(sql), do: TestRepo.query!(sql).rows

  defp relation_size(table) do
    [[heap, total]] =
      TestRepo.query!(
        "SELECT pg_relation_size($1::text::regclass), pg_total_relation_size($1::text::regclass)",
        [table]
      ).rows

    %{heap_bytes: heap, total_relation_bytes: total}
  end

  defp payload(n), do: n |> :crypto.strong_rand_bytes() |> Base.encode64()

  defp measured(cfg, name, inputs, fun) do
    samples =
      observe(cfg, name, length(inputs), fn ->
        inputs
        |> Task.async_stream(fn input -> :timer.tc(fn -> fun.(input) end) end,
          max_concurrency: cfg.concurrency,
          timeout: @timeout,
          ordered: false
        )
        |> Enum.map(fn {:ok, sample} -> sample end)
      end)

    {times, values} = Enum.unzip(samples)
    row("#{name}_latency", timings(times))
    values
  end

  defp observe(cfg, name, count, fun) do
    parent = self()
    sampler = Task.async(fn -> sample_connections(cfg, parent, %{}) end)

    {us, result} =
      try do
        :timer.tc(fun)
      after
        send(sampler.pid, {parent, :stop})
      end

    row(name, %{
      count: count,
      us: us,
      per_s: count * 1_000_000 / max(us, 1),
      connections: Task.await(sampler, @timeout)
    })

    result
  end

  defp sample_connections(cfg, parent, peaks) do
    sql = """
    WITH activity AS MATERIALIZED (
      SELECT pid, state, wait_event_type, xact_start FROM pg_stat_activity
      WHERE application_name = $1
    )
    SELECT (SELECT count(*) FROM activity),
           (SELECT count(*) FROM activity WHERE state = 'active'),
           (SELECT count(*) FROM activity WHERE wait_event_type = 'Lock'),
           (SELECT count(*) FROM pg_locks JOIN activity USING (pid) WHERE NOT granted),
           (SELECT count(*) FROM pg_locks JOIN activity USING (pid) WHERE NOT granted AND locktype = 'advisory'),
           (SELECT coalesce(max(extract(epoch FROM clock_timestamp() - xact_start) * 1000), 0)::float8 FROM activity)
    """

    [[connections, active, waiting, locks, advisory, oldest_ms]] =
      Postgrex.query!(cfg.observer, sql, [cfg.schema]).rows

    %{pid: pool} = Ecto.Adapter.lookup_meta(TestRepo)

    queue =
      DBConnection.get_connection_metrics(pool)
      |> Enum.map(& &1.checkout_queue_length)
      |> Enum.sum()

    current = %{
      connections: connections,
      active: active,
      lock_waiters: waiting,
      ungranted_locks: locks,
      advisory_waiters: advisory,
      oldest_transaction_ms: oldest_ms,
      pool_queue: queue
    }

    peaks = Map.merge(peaks, current, fn _, left, right -> max(left, right) end)
    peaks = Map.update(peaks, :samples, 1, &(&1 + 1))

    receive do
      {^parent, :stop} -> peaks
    after
      10 -> sample_connections(cfg, parent, peaks)
    end
  end

  defp await(fun), do: await(fun, System.monotonic_time(:millisecond) + @timeout)

  defp await(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        raise "timed out waiting for load probe"

      true ->
        Process.sleep(10)
        await(fun, deadline)
    end
  end

  defp timings(values), do: %{count: length(values), us: distribution(values)}

  defp distribution(values) do
    sorted = Enum.sort(values)
    n = length(sorted)

    Map.new([{50, :p50}, {95, :p95}, {99, :p99}], fn {p, label} ->
      {label, Enum.at(sorted, div(p * n + 99, 100) - 1)}
    end)
  end

  defp row(sample, data), do: IO.puts(Jason.encode!(Map.put(data, :sample, sample)))
end

ExAgent.PostgresLoadProbe.run(System.argv())
