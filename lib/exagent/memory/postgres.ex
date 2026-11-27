defmodule ExAgent.Memory.Postgres do
  @moduledoc stability: :stable
  @moduledoc """
  A durable `ExAgent.Memory` backend on PostgreSQL, through the host's
  `Ecto.Repo` (add `ecto_sql` and `postgrex` to your app, as for
  `ExAgent.Store.Postgres`).

  **Stability — Stable.**

      ExAgent.Memory.tool({ExAgent.Memory.Postgres, MyApp.Repo}, scope: "user:42")

  Install the table with a pinned `ExAgent.Migration` in the host.

  Each scope is one row: `scope` (primary key), `version`, `data` (the files as
  JSON text) and `updated_at`. Versions come from a sequence, so they are never
  reused, and every write is a single conditional statement. The table is
  `exagent_memory` by default; choose another with
  `{ExAgent.Memory.Postgres, {MyApp.Repo, table: "agent_memory"}}` (at most 48
  characters, letters, digits and underscores) and pass
  `memory_table: "agent_memory"` to the unified migration.

  Reads and writes disable Ecto query logging and query telemetry because
  parameters and results can contain the scope and its files. Count tool
  operations with `[:exagent, :memory, :command]`.
  """

  @behaviour ExAgent.Memory

  @default_table "exagent_memory"
  @max_bigint 9_223_372_036_854_775_807

  @doc deprecated: "Use ExAgent.Migration for new migrations. Removal in 4.0."
  @doc """
  Create the memory table and its version sequence for existing host migrations.
  Kept through 3.x so existing 2.x host migrations can be replayed.

  Call this from a versioned Ecto migration with migration locking enabled, or
  from a single release task before starting the replicas. If several nodes
  first create the same objects concurrently, PostgreSQL can return
  `unique_violation`. Once creation has committed, repeating the call is safe.
  """
  @spec migrate(module(), String.t()) :: :ok | {:error, term()}
  def migrate(repo, table \\ @default_table) do
    Enum.reduce_while(schema_sql(table), :ok, fn sql, :ok ->
      case repo.query(sql, []) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  @doc false
  def schema_sql(name) do
    {table, sequence} = names!(name)

    [
      "CREATE SEQUENCE IF NOT EXISTS #{sequence}",
      "CREATE TABLE IF NOT EXISTS #{table} (scope text PRIMARY KEY, " <>
        "version bigint NOT NULL, data text NOT NULL, " <>
        "updated_at timestamptz NOT NULL DEFAULT now())"
    ]
  end

  @impl true
  def validate(config) do
    conf(config)
    :ok
  rescue
    error in [ArgumentError, FunctionClauseError] -> {:error, Exception.message(error)}
  end

  @impl true
  def load(config, scope) do
    {repo, table, _} = conf(config)

    case private_query(repo, "SELECT version, data FROM #{table} WHERE scope = $1", [scope]) do
      {:ok, %{rows: []}} -> {:ok, 0, %{}}
      {:ok, %{rows: [[version, data]]}} -> decode(version, data)
      {:error, _} = error -> error
    end
  end

  defp decode(version, data) do
    # A caller can keep one note after dropping the rest of the scope.
    case Jason.decode(data, strings: :copy) do
      {:ok, files} when is_map(files) -> {:ok, version, files}
      _ -> {:error, :invalid_memory_record}
    end
  end

  @impl true
  def store(config, scope, expected, files),
    do: compare_and_swap(conf(config), scope, expected, files)

  @impl true
  @doc false
  def erase_scope(config, scope) do
    {repo, table, _} = conf(config)

    if repo.in_transaction?() do
      {:error, :transactional_erasure}
    else
      with {:ok, _} <- private_query(repo, "DELETE FROM #{table} WHERE scope = $1", [scope]),
           do: :deleted
    end
  end

  defp compare_and_swap(_config, _scope, expected, _files)
       when is_integer(expected) and expected > @max_bigint,
       do: {:error, :conflict}

  defp compare_and_swap({repo, table, sequence}, scope, expected, files) do
    next = "nextval('#{sequence}')"

    {sql, params} =
      cond do
        files == %{} and expected == 0 ->
          {"SELECT 0 WHERE NOT EXISTS (SELECT 1 FROM #{table} WHERE scope = $1)", [scope]}

        files == %{} ->
          {"DELETE FROM #{table} WHERE scope = $1 AND version = $2 RETURNING 0",
           [scope, expected]}

        expected == 0 ->
          {"INSERT INTO #{table} (scope, version, data) VALUES ($1, #{next}, $2) " <>
             "ON CONFLICT (scope) DO NOTHING RETURNING version", [scope, Jason.encode!(files)]}

        true ->
          {"UPDATE #{table} SET version = #{next}, data = $3, updated_at = now() " <>
             "WHERE scope = $1 AND version = $2 RETURNING version",
           [scope, expected, Jason.encode!(files)]}
      end

    case private_query(repo, sql, params) do
      {:ok, %{rows: [[version]]}} -> {:ok, version}
      {:ok, %{rows: []}} -> {:error, :conflict}
      {:error, _} = error -> error
    end
  end

  defp private_query(repo, sql, params),
    do: repo.query(sql, params, log: false, telemetry_event: nil)

  defp conf(repo) when is_atom(repo), do: Tuple.insert_at(names!(@default_table), 0, repo)

  defp conf({repo, []}) when is_atom(repo), do: conf(repo)

  defp conf({repo, [table: name]}) when is_atom(repo) and is_binary(name),
    do: Tuple.insert_at(names!(name), 0, repo)

  defp conf(_),
    do: raise(ArgumentError, "expected Repo or {Repo, table: name} for Memory.Postgres")

  defp names!(name) when is_binary(name) do
    if Regex.match?(~r/\A[a-zA-Z_][a-zA-Z0-9_]{0,47}\z/, name),
      do: {~s("#{name}"), ~s("#{name}_version_seq")},
      else: raise(ArgumentError, "invalid memory table identifier")
  end
end
