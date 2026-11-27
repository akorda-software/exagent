if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Exagent.Upgrade do
    use Igniter.Mix.Task
    @shortdoc "Generate the next ExAgent PostgreSQL migration"
    @moduledoc stability: :candidate
    @moduledoc """
    Generate the pinned `ExAgent.Migration` for this ExAgent release.

    **Stability — Candidate.**

        mix exagent.upgrade --dry-run
        mix exagent.upgrade --yes

    Use `--repo MODULE` to select among multiple Repos. Pass the Store's
    `--table NAME` and Memory's `--memory-table NAME` for custom layouts.
    Keep existing migrations so they can be replayed. The rollback targets
    the highest literal `:version` passed to `ExAgent.Migration.up/1` in the
    `up/0` functions of this Repo's earlier migrations. A 2.x schema rolls
    back to 0. If your host computes the version dynamically, confirm the
    generated pin before applying the migration.
    Repeat the command safely when the migration file is already present.
    Apply the generated file with the host's ordinary Ecto migration command.
    Backfill and verify run headers on each enrolled Store table with 2.x C7
    journals before starting writers and Recovery. See `ExAgent.Migration`.
    """

    @impl Mix.Task
    def run(argv), do: ExAgent.Install.check_task_result(super(argv))

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    @impl true
    def info(_, _),
      do: %Igniter.Mix.Task.Info{
        group: :exagent,
        positional: [],
        schema: [repo: [:string, :keep], table: [:string, :keep], memory_table: [:string, :keep]]
      }

    @impl true
    def igniter(igniter), do: ExAgent.Install.upgrade(igniter)
  end
else
  defmodule Mix.Tasks.Exagent.Upgrade do
    use Mix.Task
    @moduledoc stability: :candidate
    @moduledoc """
    Generate the next ExAgent PostgreSQL migration with optional Igniter.

    **Stability — Candidate.**
    """

    @impl true
    def run(_), do: Mix.raise(~s(Add {:igniter, "~> 0.8", only: [:dev]} and retry.))

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
