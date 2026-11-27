if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.ExagentAsh.Install do
    use Igniter.Mix.Task

    @shortdoc "Install ExAgentAsh and prepare durable approval on AshPostgres"
    @moduledoc stability: :candidate
    @moduledoc """
    Install ExAgentAsh into an existing Ash app.

        mix igniter.install exagent_ash --yes

    With an AshPostgres Repo, compose `mix exagent.upgrade` to generate the
    pinned ExAgent Store migration. Apply it with the host's Ecto migrations.
    Pass `--repo MODULE` if the host has several AshPostgres Repos, and
    `--table NAME` and `--memory-table NAME` for a custom layout.

    The host chooses the actions to offer and supplies the actor and tenant
    when starting and resuming runs.
    """

    @impl Mix.Task
    def run(argv) do
      case super(argv) do
        result when result in [:issues, :changes_aborted] -> exit({:shutdown, 1})
        result -> result
      end
    end

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    @impl true
    def info(_, _) do
      %Igniter.Mix.Task.Info{
        group: :exagent,
        composes: ["exagent.upgrade"],
        schema: [repo: [:string, :keep]]
      }
    end

    @impl true
    def igniter(igniter) do
      keys = [:repo, :table, :memory_table]

      opts =
        ExAgent.Options.validate!(Keyword.take(igniter.args.options, keys), igniter.task, keys)

      {igniter, repos} = ash_repos(igniter)

      case {opts[:repo], repos} do
        {nil, []} ->
          Igniter.add_notice(igniter, "Configure an AshPostgres Repo for durable approval.")

        {nil, [repo]} ->
          store_migration(igniter, repo, opts)

        {nil, _} ->
          Igniter.add_issue(igniter, "Select an AshPostgres Repo with --repo")

        {name, repos} ->
          name = String.replace_prefix(name, "Elixir.", "")

          case Enum.find(repos, &(inspect(&1) == name)) do
            nil -> Igniter.add_issue(igniter, "Unknown AshPostgres Repo: #{name}")
            repo -> store_migration(igniter, repo, opts)
          end
      end
    end

    defp ash_repos(igniter) do
      postgres = AshPostgres.Igniter

      if Code.ensure_loaded?(postgres) and function_exported?(postgres, :list_repos, 1),
        do: apply(postgres, :list_repos, [igniter]),
        else: {igniter, []}
    end

    defp store_migration(igniter, repo, opts) do
      argv =
        ["--repo", inspect(repo)] ++
          for {key, flag} <- [table: "--table", memory_table: "--memory-table"],
              value = opts[key],
              arg <- [flag, value],
              do: arg

      Igniter.compose_task(igniter, "exagent.upgrade", argv, fn igniter ->
        Igniter.add_issue(igniter, "Could not load the ExAgent PostgreSQL installer.")
      end)
    end
  end
else
  defmodule Mix.Tasks.ExagentAsh.Install do
    use Mix.Task

    @moduledoc stability: :candidate
    @moduledoc "Install ExAgentAsh with optional Igniter."

    @impl true
    def run(_), do: Mix.raise(~s(Add {:igniter, "~> 0.8", only: [:dev]} and retry.))

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
