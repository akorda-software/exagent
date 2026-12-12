defmodule ExAgent.Store.Postgres.Maintenance do
  @moduledoc stability: :stable
  @moduledoc """
  Supervised cleanup for a PostgreSQL Store.

  **Stability — Stable.**

  Run unified migration 1 and start the Repo before this child.

      {ExAgent.Store.Postgres.Maintenance, repo: MyApp.Repo, table: "my_snapshots"}

  Each pass reclaims a page of expired finite erasure tombstones and
  inspects a page of fork links, continuing from the previous link page.
  It also checks the default snapshots table used by Jobs and reclaims a
  page of eligible retired Jobs records when Oban is available.

  The first pass runs after five seconds. The delay doubles up to one
  minute when a pass confirms no deletions and returns to five seconds
  after a pass confirms a deletion. A failed target emits the PostgreSQL
  maintenance failure event described by `ExAgent.Telemetry`.
  """
  use GenServer

  alias ExAgent.{CallTimeout, ErrorProjection, Options, Store, Telemetry}
  alias ExAgent.Jobs.Durable.Storage, as: Jobs
  alias ExAgent.Store.Postgres
  require CallTimeout

  @compile {:no_warn_undefined, Jobs}
  @page_size 100
  @default_table "exagent_snapshots"
  @label "Store.Postgres.Maintenance"
  @required [:repo]
  @options @required ++ [table: @default_table, interval_ms: 5_000, max_interval_ms: 60_000]
  @doc validated_options: {@options, @required},
       candidate_options: [:interval_ms, :max_interval_ms]
  @doc """
  Start the maintenance child. Requires `:repo`, a PostgreSQL Ecto Repo.
  `:table` is the snapshots table name and defaults to `"exagent_snapshots"`.

  Candidate options `:interval_ms` and `:max_interval_ms` set the initial
  and maximum delays. Both are positive integer milliseconds up to
  4,294,967,295. The maximum must be at least the initial delay.
  Invalid options raise `ArgumentError` before the process starts.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = Options.validate!(opts, @label, @options, @required)

    %{repo: repo, table: table, interval_ms: interval, max_interval_ms: max_interval} =
      Map.new(opts)

    Options.check!(
      is_atom(repo) and Code.ensure_loaded?(repo) and function_exported?(repo, :query, 3) and
        function_exported?(repo, :transact, 1) and function_exported?(repo, :get_dynamic_repo, 0),
      @label,
      :repo,
      "a PostgreSQL Ecto Repo"
    )

    Postgres.validate_config!({repo, table: table})

    Options.check!(
      CallTimeout.is_finite_timeout(interval) and interval > 0,
      @label,
      :interval_ms,
      "a positive timer interval"
    )

    Options.check!(
      CallTimeout.is_finite_timeout(max_interval) and max_interval >= interval,
      @label,
      :max_interval_ms,
      "a supported timer interval at least :interval_ms"
    )

    stores = for name <- Enum.uniq([table, @default_table]), do: {name, ""}

    GenServer.start_link(__MODULE__, %{
      repo: repo,
      stores: stores,
      delay: interval,
      interval: interval,
      max_interval: max_interval
    })
  end

  @impl GenServer
  def format_status(status), do: ExAgent.Runtime.format_status(status, :redacted)

  @impl true
  @doc false
  def init(state) do
    schedule(state.delay)
    {:ok, state}
  end

  @impl true
  @doc false
  def handle_info(:purge, state) do
    {stores, deleted?} =
      Enum.map_reduce(state.stores, false, fn {table, cursor} = store, deleted? ->
        config = {state.repo, table: table}

        case purge(state.repo, table, fn ->
               Postgres.purge_expired_retention(config, @page_size, cursor)
             end) do
          {:ok, {count, next}} -> {{table, next}, deleted? or count > 0}
          {:error, _} -> {store, deleted?}
        end
      end)

    deleted? = purge_jobs(state.repo) or deleted?
    delay = if deleted?, do: state.interval, else: min(2 * state.delay, state.max_interval)
    schedule(delay)
    {:noreply, %{state | stores: stores, delay: delay}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp purge_jobs(repo) do
    with true <- Code.ensure_loaded?(Jobs),
         {:ok, count} <-
           purge(repo, "exagent_jobs", fn -> Jobs.purge_retired(repo, @page_size) end) do
      count > 0
    else
      _ -> false
    end
  end

  defp purge(repo, table, fun) do
    case Store.protect(fun, :load) do
      {:ok, _} = result ->
        result

      {:error, reason} = error ->
        Telemetry.execute([:store, :postgres, :maintenance_failed], %{count: 1}, %{
          repo: repo,
          table: table,
          error: ErrorProjection.diagnostic(reason)
        })

        error
    end
  end

  defp schedule(delay), do: Process.send_after(self(), :purge, delay)
end
