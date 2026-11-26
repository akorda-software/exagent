defmodule ExAgent.Test.ClusterChaos do
  @moduledoc false

  alias ExAgent.{Continuation.Recovery, Conversations, Jobs.Durable, Store, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.Models.Test

  @manager __MODULE__.Conversations
  @oban __MODULE__.Oban
  @prefix "exagent_chaos"
  @queue :cluster_chaos
  @port 55428
  @lease 60_000
  @ref %{"id" => "chaos", "version" => "1"}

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

  def private_database! do
    bin =
      System.get_env("EXAGENT_CHAOS_PG_BIN") ||
        case System.find_executable("initdb") do
          nil -> raise "set EXAGENT_CHAOS_PG_BIN to the native PostgreSQL bin directory"
          path -> Path.dirname(path)
        end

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
    :ok = Store.Postgres.migrate(Repo)
    Repo.query!(Durable.migration_sql())

    Repo.query!("""
    CREATE TABLE chaos_observations (
      seq bigint GENERATED ALWAYS AS IDENTITY,
      namespace text NOT NULL, stage text NOT NULL, item_key text, peer text NOT NULL
    )
    """)

    # Capture committed root writes, including revisions passed through
    # between samples when the rescued delivery recovers and resumes.
    Repo.query!("""
    CREATE TABLE chaos_revisions (
      seq bigint GENERATED ALWAYS AS IDENTITY, record_id text, revision bigint
    )
    """)

    Repo.query!("""
    CREATE FUNCTION record_chaos_revision() RETURNS trigger LANGUAGE plpgsql AS $$
    DECLARE body jsonb := NEW.data::jsonb;
    BEGIN
      IF body ? 'record_version' THEN
        INSERT INTO chaos_revisions (record_id, revision)
        VALUES (body->>'record_id', (body->>'revision')::bigint);
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER record_chaos_revision AFTER INSERT OR UPDATE OF data ON exagent_snapshots
    FOR EACH ROW WHEN (NEW.key LIKE 'agent:%') EXECUTE FUNCTION record_chaos_revision()
    """)
  end

  def revision_trail(record_id) do
    Repo.query!(
      "SELECT revision FROM chaos_revisions WHERE record_id = $1 ORDER BY seq",
      [record_id]
    ).rows
    |> List.flatten()
  end

  def clock_jump do
    Repo.query!("UPDATE chaos_clock SET skew = skew + interval '2 minutes'")

    :ok
  end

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
    {:ok, ^id} = Durable.start(handle, id, @ref, "job", lease_ms: @lease)
    {handle, id}
  end

  def deliveries(job_id) do
    Repo.query!(
      "SELECT id, state, attempt FROM #{@prefix}.oban_jobs WHERE args->>'job_id' = $1",
      [job_id]
    ).rows
  end

  def store(namespace), do: Store.scoped({Store.Postgres, Repo}, namespace)
  def owner(key), do: Conversations.whereis(@manager, key)
  def registered_owner(key), do: :global.whereis_name({Conversations, @manager, key})
  def activate(key), do: Conversations.ensure(@manager, key, timeout: 15_000)
  def writer(server), do: :sys.get_state(server).current.writer

  def resume(key, reference) do
    Conversations.call(@manager, key, &ExAgent.Server.resume(&1, reference), timeout: 15_000)
  end

  def server_options({namespace, id}) do
    [
      agent: agent(namespace, :server),
      namespace: namespace,
      agent_id: id,
      store: store(namespace),
      continuation:
        Map.merge(definition_binding(@ref), %{
          durability: :durable,
          lease_ms: @lease,
          expires_at: nil
        })
    ]
  end

  def start_recovery(namespace) do
    policy = Recovery.Policy.default(resolve_tool: fn _ -> write_tool(namespace) end)

    {:ok, pid} =
      Recovery.start_link(
        [store: store(namespace), policy: policy, interval_ms: 3_600_000] ++ authorization()
      )

    Process.unlink(pid)
    pid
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

  def agent(namespace, kind) do
    call = %ToolCall{tool_name: "write", tool_call_id: "write-once", args: %{}}

    script =
      case kind do
        :server ->
          ["baseline", {:tool_calls, [call]}, fn -> hold(namespace, "finish", nil) end]

        :job ->
          [{:tool_calls, [call]}, "job finished"]
      end

    ExAgent.new(model: %Test{script: script, usage: :unknown}, tools: [write_tool(namespace)])
  end

  defp write_tool(namespace) do
    Tool.new(
      name: "write",
      effect: :write,
      call: fn ctx, _ -> hold(namespace, "write", ctx.idempotency_key) end,
      reconcile: fn key ->
        observe(namespace, "lookup", key)

        if Enum.any?(observations(namespace), &match?(["write", ^key, _], &1)) do
          {:confirmed, %{"status" => "succeeded", "data" => "confirmed by lookup"}}
        else
          :unknown
        end
      end
    )
  end

  defp hold(namespace, stage, key) do
    :persistent_term.put({__MODULE__, namespace, stage}, self())
    observe(namespace, stage, key)
    receive do: (:release -> stage <> " accepted")
  end

  def release(namespace, stage) do
    pid = :persistent_term.get({__MODULE__, namespace, stage})
    send(pid, :release)
    :ok
  end

  def observations(namespace) do
    Repo.query!(
      "SELECT stage, item_key, peer FROM chaos_observations WHERE namespace = $1 ORDER BY seq",
      [namespace]
    ).rows
  end

  defp observe(namespace, stage, key) do
    Repo.query!(
      "INSERT INTO chaos_observations (namespace, stage, item_key, peer) VALUES ($1, $2, $3, $4)",
      [namespace, stage, key, to_string(node())]
    )
  end
end
