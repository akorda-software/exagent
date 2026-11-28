defmodule ExAgent.Store.Postgres.Maintenance do
  @moduledoc false
  use GenServer

  alias ExAgent.Jobs.Durable.Storage, as: Jobs
  alias ExAgent.Store
  alias ExAgent.Store.Postgres

  @compile {:no_warn_undefined, Jobs}
  @interval_ms 5_000
  @page_size 100
  @default_table "exagent_snapshots"

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    repo = Keyword.fetch!(opts, :repo)
    tables = Enum.uniq([Keyword.get(opts, :table, @default_table), @default_table])
    stores = Enum.map(tables, &{repo, table: &1})
    Enum.each(stores, &Postgres.validate_config!/1)
    schedule()
    {:ok, {repo, stores}}
  end

  @impl true
  def handle_info(:purge, {repo, stores} = state) do
    Enum.each(stores, fn store ->
      Store.protect(fn -> Postgres.purge_expired_retention(store, @page_size) end, :load)
    end)

    if Code.ensure_loaded?(Jobs) do
      Store.protect(fn -> Jobs.purge_retired(repo, @page_size) end, :load)
    end

    schedule()
    {:noreply, state}
  end

  defp schedule, do: Process.send_after(self(), :purge, @interval_ms)
end
