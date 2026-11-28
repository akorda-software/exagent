if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Exagent.Install do
    use Igniter.Mix.Task
    @shortdoc "Install ExAgent conversation infrastructure"
    @moduledoc stability: :stable
    @moduledoc """
    Install ExAgent conversation infrastructure in a Phoenix application.

    **Stability — Stable.**

        mix exagent.install --yes
        mix igniter.install exagent --chat --yes

    Pass `--yes` when applying changes from a shell without a TTY.
    Pass `--dry-run` to preview the changes.

    With a PostgreSQL Repo, the installer writes a pinned `ExAgent.Migration`.
    Apply it with the host's Ecto migrations. Use `mix exagent.upgrade` for
    an existing PostgreSQL schema.

    - `--repo MODULE` selects the PostgreSQL Ecto Repo.
    - `--pubsub MODULE` selects the Phoenix PubSub server.
    - `--table NAME` sets the snapshot table. The default is `exagent_snapshots`.
    - `--result-store` is accepted for existing scripts. The unified PostgreSQL migration includes tool results.

    `--chat` also installs Oban when needed, generates `/chat`,
    supervises continuation recovery and records the initial catalogue lock.
    It uses the offline `test` model unless you pass `--model MODEL`. It uses
    the host's Accounts scope when present. Use `--auth` to require that scope
    or `--no-auth` to generate local routes. Use `--scope MODULE` for a
    custom host scope. Apply the Ecto migrations before starting the chat.
    """

    @switches [
      repo: [:string, :keep],
      pubsub: [:string, :keep],
      table: [:string, :keep],
      result_store: [:boolean, :keep],
      chat: [:boolean, :keep],
      model: [:string, :keep],
      scope: [:string, :keep],
      auth: [:boolean, :keep]
    ]
    @moduledoc mix_switches: @switches

    @impl Mix.Task
    def run(argv), do: ExAgent.Install.check_task_result(super(argv))

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    @impl true
    def info(_, _),
      do: %Igniter.Mix.Task.Info{
        group: :exagent,
        positional: [],
        composes: ["exagent.gen.live"],
        schema: @switches
      }

    @impl true
    def igniter(igniter), do: ExAgent.Install.install(igniter)
  end
else
  defmodule Mix.Tasks.Exagent.Install do
    use Mix.Task

    @moduledoc stability: :stable
    @moduledoc """
    Add the optional Igniter dependency to run `mix exagent.install`.

    **Stability — Stable.**

    The installer accepts `--yes`, `--dry-run`, `--repo MODULE`,
    `--pubsub MODULE`, `--table NAME` and `--result-store`.
    `--chat` also accepts `--model MODEL`, `--auth`, `--no-auth` and `--scope MODULE`.
    """

    @impl true
    def run(_), do: Mix.raise(~s(Add {:igniter, "~> 0.8", only: [:dev]} and retry.))

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
