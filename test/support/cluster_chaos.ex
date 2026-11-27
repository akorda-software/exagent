defmodule ExAgent.Test.ClusterChaos do
  @moduledoc false

  alias ExAgent.{Catalog, Continuation, Conversations, Coordination, Jobs.Durable, Store, Tool}
  alias ExAgent.Continuation.Recovery
  alias ExAgent.Coordination.Flow
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test
  alias ExAgent.Test.ClusterChaos.History
  alias ExAgent.UsageLimits.Budget

  @manager __MODULE__.Conversations
  @oban __MODULE__.Oban
  @prefix "exagent_chaos"
  @queue :cluster_chaos
  @port 55428
  @timeout 30_000
  @lease 60_000
  @ref %{"id" => "chaos", "version" => "1"}
  @next_ref %{@ref | "version" => "2"}

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule Job do
    use ExAgent.Jobs.Durable, queue: :cluster_chaos

    @impl true
    def resolve(namespace, ref) do
      fixture = ExAgent.Test.ClusterChaos
      {:ok, fixture.agent(namespace, :job), fixture.definition_binding(ref), []}
    end

    @impl true
    def recovery(_namespace, _ref), do: ExAgent.Test.ClusterChaos.authorization()
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: "exagent_chaos")
  end

  defmodule ExAgentSchema do
    use Ecto.Migration
    def up, do: ExAgent.Migration.up()
  end

  def private_database! do
    bin = postgres_bin!()

    socket = System.tmp_dir!() |> Path.join("pg-chaos-" <> random_suffix())
    if byte_size(socket) > 90, do: raise("set TMPDIR to a short path for the PostgreSQL socket")
    File.mkdir!(socket)
    File.chmod!(socket, 0o700)
    data = Path.join(socket, "data")

    ExUnit.Callbacks.on_exit(fn ->
      if File.exists?(Path.join(data, "postmaster.pid")) do
        pg!(bin, "pg_ctl", ["-D", data, "-m", "immediate", "-w", "stop"])
      end

      File.rm_rf!(socket)
    end)

    pg!(bin, "initdb", [
      "-D",
      data,
      "--no-locale",
      "--encoding=UTF8",
      "--auth-local=trust",
      "--auth-host=reject",
      "--username=postgres"
    ])

    File.write!(
      Path.join(data, "postgresql.conf"),
      [
        "\nlisten_addresses = ''\n",
        "unix_socket_directories = '#{String.replace(socket, "'", "''")}'\n",
        "port = #{@port}\n",
        "timezone = 'UTC'\n",
        "statement_timeout = '15s'\n"
      ],
      [:append]
    )

    pg!(bin, "pg_ctl", ["-D", data, "-l", Path.join(socket, "postgres.log"), "-w", "start"])

    pg!(bin, "createdb", [
      "--host",
      socket,
      "--port",
      to_string(@port),
      "--username",
      "postgres",
      "--no-password",
      "--maintenance-db",
      "postgres",
      @prefix
    ])

    socket
  end

  defp postgres_bin! do
    System.get_env("EXAGENT_CHAOS_PG_BIN") || pg_config_bin() || initdb_bin() ||
      raise "put pg_config or initdb on PATH, or set EXAGENT_CHAOS_PG_BIN to the PostgreSQL bin directory"
  end

  defp pg_config_bin do
    with path when is_binary(path) <- System.find_executable("pg_config"),
         {output, 0} <- System.cmd(path, ["--bindir"]),
         bin <- String.trim(output),
         true <-
           Enum.all?(~w(initdb pg_ctl createdb), &System.find_executable(Path.join(bin, &1))) do
      bin
    else
      _ -> nil
    end
  end

  defp initdb_bin do
    case System.find_executable("initdb") do
      nil -> nil
      path -> Path.dirname(path)
    end
  end

  defp pg!(bin, executable, args) do
    opts = [stderr_to_stdout: true, env: [{"PGHOSTADDR", nil}, {"PGSERVICE", nil}]]

    case System.cmd(Path.join(bin, executable), args, opts) do
      {_output, 0} -> :ok
      {output, status} -> raise "#{executable} exited #{status}: #{output}"
    end
  end

  defp random_suffix, do: Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

  def repo_options(socket) do
    [
      socket_dir: socket,
      port: @port,
      database: @prefix,
      username: "postgres",
      pool_size: 4,
      log: false,
      parameters: [search_path: "public, pg_catalog"]
    ]
  end

  def migrate! do
    # All peers see the same controlled Store clock. The SQL sent by the library
    # and the transactions, recovery indexes and CAS are the real PostgreSQL paths.
    Repo.query!("CREATE TABLE chaos_clock (skew interval NOT NULL)")
    Repo.query!("INSERT INTO chaos_clock VALUES (interval '0')")

    Repo.query!("""
    CREATE FUNCTION public.clock_timestamp() RETURNS timestamptz
      LANGUAGE sql VOLATILE AS $$
        SELECT pg_catalog.clock_timestamp() + skew FROM public.chaos_clock
      $$
    """)

    Repo.query!("CREATE SCHEMA #{@prefix}")
    :ok = Ecto.Migrator.up(Repo, 1, Migration, prefix: @prefix, log: false)
    :ok = Ecto.Migrator.up(Repo, 2, ExAgentSchema, log: false)
    History.install!()
  end

  def clock_jump do
    Repo.query!("UPDATE chaos_clock SET skew = skew + interval '2 minutes'")

    :ok
  end

  def reset_clock!, do: Repo.query!("UPDATE chaos_clock SET skew = interval '0'")

  def skew_delivery(delivery, hours) do
    # Model timestamp skew at the Oban producer boundary. Lifeline reads the
    # real attempted_at column and uses its own VM's UTC clock as usual.
    %{num_rows: 1} =
      Repo.query!(
        """
        UPDATE #{@prefix}.oban_jobs
        SET attempted_at = pg_catalog.clock_timestamp() + ($2 * interval '1 hour')
        WHERE id = $1 AND state = 'executing'
        """,
        [delivery, hours * 1.0]
      )

    :ok
  end

  def boot(socket) do
    Application.put_env(:req_llm, :load_dotenv, false)
    Application.put_env(:exagent, Repo, repo_options(socket))
    {:ok, _} = Application.ensure_all_started(:exagent)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:oban)
    {:ok, repo} = Repo.start_link()
    Process.unlink(repo)

    {:ok, manager} =
      Conversations.start_link(
        name: @manager,
        registry: :global,
        partitions: 1,
        idle_timeout: :infinity,
        server: {__MODULE__, :server_options, []}
      )

    Process.unlink(manager)
    :ok
  end

  def start_oban(lifeline?) do
    opts = [
      name: @oban,
      prefix: @prefix,
      repo: Repo,
      queues: [{@queue, 1}],
      peer: Oban.Peers.Isolated,
      lifeline: if(lifeline?, do: [interval: {1, :hour}, rescue_after: {1, :hour}], else: false)
    ]

    {:ok, pid} = Oban.start_link(opts)
    Process.unlink(pid)
    :ok
  end

  def rescue_jobs do
    id = make_ref()
    :ok = :telemetry.attach(id, [:oban, :plugin, :stop], &__MODULE__.capture_rescue/4, self())

    try do
      plugin = Oban.Registry.whereis(@oban, {:plugin, Oban.Lifeline})
      send(plugin, :rescue)

      receive do
        {:lifeline, rescues} -> rescues
      after
        15_000 -> raise "Lifeline did not acknowledge its rescue cycle"
      end
    after
      :telemetry.detach(id)
    end
  end

  def capture_rescue(_, _, %{plugin: Oban.Lifeline, conf: %{name: @oban}} = meta, caller) do
    send(
      caller,
      {:lifeline, {Enum.map(meta.rescued_jobs, & &1.id), meta.discarded_jobs, meta[:error]}}
    )
  end

  def capture_rescue(_, _, _, _), do: :ok

  def submit_job(namespace) do
    handle = Durable.new(Job, namespace, oban: @oban)
    id = Durable.new_id(:timer.hours(1))

    History.record(:job_subject, %{
      namespace: namespace,
      subject: History.subject(Durable.store(handle).namespace, id)
    })

    {:ok, ^id} = Durable.start(handle, id, @ref, "job", lease_ms: @lease)
    {handle, id}
  end

  def deliveries(job_id) do
    Repo.query!(
      "SELECT id, state, attempt FROM #{@prefix}.oban_jobs WHERE args->>'job_id' = $1",
      [job_id]
    ).rows
  end

  def store(namespace, segmented? \\ false) do
    Store.scoped({Store.Postgres, {Repo, segments: segmented?}}, namespace)
  end

  def rpc(peer, module, function, args \\ []),
    do: :peer.call(peer.control, module, function, args, @timeout)

  def call(peer, module, function, args \\ [], details \\ %{}) do
    operation = "#{inspect(module)}.#{function}"
    details = Map.put(details, :arguments, History.describe(args))
    History.call(operation, peer.node, details, fn -> rpc(peer, module, function, args) end)
  end

  def owner(key), do: Conversations.whereis(@manager, key)
  def registered_owner(key), do: :global.whereis_name({Conversations, @manager, key})
  def activate(key), do: Conversations.ensure(@manager, key, timeout: 15_000)
  def writer(server), do: :sys.get_state(server).current.writer

  def resume(key, reference) do
    Conversations.call(@manager, key, &ExAgent.Server.resume(&1, reference), timeout: 15_000)
  end

  def server_options({namespace, id}) do
    kind =
      case id do
        "conversation" -> :server
        "timer" -> :timer
        "nested" -> :nested
        _ -> :review
      end

    [
      agent: agent(namespace, kind, id),
      namespace: namespace,
      agent_id: id,
      store: store(namespace, id in ["reviewed", "timer", "nested"]),
      continuation: Map.merge(definition_binding(@ref), durability())
    ]
  end

  def start_recovery(namespace) do
    subject = History.subject(namespace, "conversation")

    policy =
      Recovery.Policy.default(resolve_tool: fn _ -> write_tool(namespace, subject, true) end)

    {:ok, pid} =
      Recovery.start_link(
        [store: store(namespace), policy: policy, interval_ms: 3_600_000] ++ authorization()
      )

    Process.unlink(pid)
    pid
  end

  def sweep_timer(namespace) do
    on_ready = fn %{continuation: ref} ->
      History.record(:timer_delivery, %{
        subject: History.subject(namespace, ref.id),
        record_id: ref.record_id,
        revision: ref.revision,
        peer: node()
      })

      :ok
    end

    opts = [store: store(namespace, true), on_ready: on_ready, interval_ms: 3_600_000]
    {:ok, pid} = Recovery.start_link(opts ++ authorization())

    try do
      Recovery.sweep(pid, timeout: @timeout)
    after
      GenServer.stop(pid)
    end
  end

  def authorization do
    [actor: :chaos, authorize: fn :chaos, _, _ -> {:ok, "chaos-recovery"} end]
  end

  def definition_binding(ref) do
    %{
      definition: ref,
      policy: ref,
      model_ref: ref,
      model_codec: %{
        dump: fn model -> {:ok, %{"index" => model.index}} end,
        load: fn model, %{"index" => index} -> {:ok, %{model | index: index}} end
      }
    }
  end

  def agent(namespace, kind, id \\ nil)

  def agent(namespace, :timer, id) do
    subject = History.subject(namespace, id)
    call = %ToolCall{tool_name: "wait", tool_call_id: "timer-once", args: %{}}

    tool =
      Tool.new(
        name: "wait",
        requires_deferral: true,
        call: fn ctx, _ ->
          {:ok, now} = Store.recovery_clock(store(namespace, true))
          observe(namespace, subject, "timer", ctx.idempotency_key)
          {:defer, %{}, kind: :timer, wake_at: now + 60_000}
        end
      )

    ExAgent.new(
      model: %Test{script: [{:tool_calls, [call]}, "timer resumed"], usage: :unknown},
      tools: [tool]
    )
  end

  def agent(namespace, :nested, id) do
    subject = History.subject(namespace, id)
    root_effect = nested_tool(namespace, subject, "root_write", fn -> "recorded" end)
    child_effect = nested_tool(namespace, subject, "child_write", fn -> "recorded" end)

    defer =
      nested_tool(namespace, subject, "defer", fn -> {:defer, %{"job_id" => "external"}} end)

    defer = %{defer | requires_deferral: true}

    publish =
      Tool.new(
        name: "publish",
        call: fn ctx, _ -> hold(namespace, subject, "publish", ctx.idempotency_key) end
      )

    child =
      ExAgent.new(
        name: "nested-child",
        model: %Test{
          script: [nested_batch([child_effect, defer]), nested_batch([publish]), "child done"]
        },
        tools: [child_effect, defer, publish]
      )

    delegate =
      Coordination.delegation_tool(child,
        name: "delegate",
        continuation: definition_binding(%{"id" => "nested-child", "version" => "1"})
      )

    ExAgent.new(
      model: %Test{script: [nested_batch([root_effect, delegate]), "root done"]},
      tools: [root_effect, delegate]
    )
  end

  def agent(namespace, kind, id) do
    call = %ToolCall{tool_name: "write", tool_call_id: "write-once", args: %{}}

    {subject, script, hold?} =
      case {kind, id} do
        {:server, id} ->
          subject = History.subject(namespace, id)
          finish = fn -> hold(namespace, subject, "finish", nil) end
          {subject, ["baseline", {:tool_calls, [call]}, finish], true}

        {:job, _} ->
          %{rows: [[subject]]} =
            Repo.query!(
              """
              SELECT entry->>'subject' FROM chaos_history
              WHERE entry->>'kind' = 'job_subject' AND entry->>'namespace' = $1
              """,
              [namespace]
            )

          {subject, [{:tool_calls, [call]}, "job finished"], true}

        {_, id} ->
          {History.subject(namespace, id), [{:tool_calls, [call]}, "write confirmed"], false}
      end

    ExAgent.new(
      model: %Test{script: script, usage: :unknown},
      tools: [write_tool(namespace, subject, hold?)]
    )
  end

  def active_definition, do: @next_ref

  def hold_nested_pause(namespace) do
    :telemetry.attach(
      {__MODULE__, namespace, :nested},
      [:exagent, :run, :stop],
      &__MODULE__.nested_pause/4,
      namespace
    )
  end

  def nested_pause(_, _, %{agent: "nested-child", status: :paused}, namespace) do
    hold(namespace, History.subject(namespace, "nested"), "child_pause", nil)
  end

  def nested_pause(_, _, _, _), do: :ok

  def kill_nested_worker(namespace, stage) do
    pid = :persistent_term.get({__MODULE__, namespace, stage})
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^monitor, :process, ^pid, :killed} -> :ok)
  end

  def supply_nested(namespace, call) do
    result = fn -> {:defer, %{"job_id" => "external"}} end
    tool = nested_tool(namespace, History.subject(namespace, "nested"), "defer", result)
    tool = %{tool | requires_deferral: true}

    Continuation.supply_result(
      store(namespace, true),
      call,
      {:succeeded, "rendered"},
      [tool: tool] ++ authorization()
    )
  end

  defp nested_tool(namespace, subject, name, result) do
    Tool.new(
      name: name,
      concurrency: :exclusive,
      call: fn ctx, _ ->
        observe(namespace, subject, name, ctx.idempotency_key)
        result.()
      end
    )
  end

  defp nested_batch(tools) do
    calls =
      for tool <- tools do
        %ToolCall{
          tool_name: tool.name,
          tool_call_id: tool.name,
          args: if(tool.delegation, do: %{"prompt" => "go"}, else: %{})
        }
      end

    {:tool_calls, calls}
  end

  def adopt(namespace, record_id, revision, operation_id) do
    id = "reviewed"
    binding = definition_binding(@next_ref)
    catalog = Catalog.new([{@next_ref, agent(namespace, :review, id), binding}])

    Continuation.adopt(
      store(namespace, true),
      id,
      catalog,
      [
        definition: @next_ref,
        record_id: record_id,
        revision: revision,
        operation_id: operation_id
      ] ++ authorization()
    )
  end

  def flow(namespace) do
    id = "flow"

    branch =
      Map.merge(definition_binding(@ref), %{
        id: "step",
        agent: agent(namespace, :flow, id),
        output_ref: @ref
      })

    definition = Flow.new(id: id, version: "1", kind: :parallel, steps: [branch])
    config = Map.merge(durability(), %{id: id, policy: @ref, store: store(namespace, true)})
    Flow.run(definition, "flow input", continuation: config)
  end

  defp durability, do: %{durability: :durable, lease_ms: @lease, expires_at: nil}

  def budget_ledger(namespace),
    do: Budget.Postgres.new(Repo, scope: namespace, limit_cents: 1, window_ms: :timer.hours(24))

  def hold_unknown_cost(namespace) do
    budget =
      Budget.new(adapter: {Budget.Postgres, budget_ledger(namespace)}, reservation_cents: 0.8)

    with {:ok, permit} <- Budget.reserve(budget, "model-request", nil),
         :ok <- Budget.started(permit),
         :ok <- Budget.finish(permit, nil, true, nil) do
      {:ok, permit.id}
    end
  end

  def quota_request(id, estimated_tokens) do
    # Stay inside the actual permit horizon even after the recovery clock jump.
    %{
      id: id,
      key: "test",
      limits: %{tpm: 100},
      estimated_tokens: estimated_tokens,
      ttl_ms: 600_000
    }
  end

  def quota_receipt(id) do
    Repo.query!(
      """
      SELECT estimated_tokens::text, usage_tokens::text, usage_quality, settled
      FROM exagent_quota_attempts WHERE id = $1
      """,
      [id]
    ).rows
  end

  defp write_tool(namespace, subject, hold?) do
    Tool.new(
      name: "write",
      effect: :write,
      call: fn ctx, _ ->
        if hold? do
          hold(namespace, subject, "write", ctx.idempotency_key)
        else
          observe(namespace, subject, "write", ctx.idempotency_key)
          "write accepted"
        end
      end,
      reconcile: fn key ->
        observe(namespace, subject, "lookup", key)

        if Enum.any?(observations(namespace), &match?(["write", ^key, _], &1)) do
          {:confirmed, %{"status" => "succeeded", "data" => "confirmed by lookup"}}
        else
          :unknown
        end
      end
    )
  end

  defp hold(namespace, subject, stage, key) do
    :persistent_term.put({__MODULE__, namespace, stage}, self())
    observe(namespace, subject, stage, key)
    receive do: (:release -> stage <> " accepted")
  end

  def release(namespace, stage) do
    pid = :persistent_term.get({__MODULE__, namespace, stage})
    send(pid, :release)
    :ok
  end

  def observations(namespace) do
    Repo.query!(
      """
      SELECT entry->>'stage', entry->>'effect_key', entry->>'peer'
      FROM chaos_history
      WHERE entry->>'kind' = 'effect' AND entry->>'namespace' = $1 ORDER BY seq
      """,
      [namespace]
    ).rows
  end

  defp observe(namespace, subject, stage, key) do
    History.record(:effect, %{
      namespace: namespace,
      subject: subject,
      stage: stage,
      effect_key: key,
      peer: node()
    })
  end
end
