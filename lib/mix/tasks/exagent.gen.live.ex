if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Exagent.Gen.Live do
    use Igniter.Mix.Task
    @shortdoc "Generate a host-owned Phoenix chat"
    @moduledoc stability: :stable
    @moduledoc """
    Generate the host-owned Phoenix chat after running `mix exagent.install`.
    The LiveView reads conversation events in bounded batches from its Server.

    **Stability — Stable.**

        mix exagent.gen.live Chat

    The required positional argument is the literal `Chat`. Use `--model` to
    select the agent model (`test` for offline runs), `--scope` to select the
    host scope module, or `--no-auth` to generate unauthenticated routes.
    """
    @impl Mix.Task
    def run(argv),
      do: ExAgent.Install.check_task_result(super(ExAgent.Mix.IgniterBootstrap.args(argv)))

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    @impl true
    def info(_, _),
      do: %Igniter.Mix.Task.Info{
        group: :exagent,
        positional: [:Chat],
        schema: [model: [:string, :keep], scope: [:string, :keep], auth: [:boolean, :keep]]
      }

    @impl true
    def parse_argv(argv) do
      args = super(argv)
      # Igniter retains all flags but only the first declared positional value.
      grouped = Igniter.Util.Info.args_for_group(argv, :exagent)

      if length(grouped) - length(args.argv_flags) != 1,
        do:
          raise(
            ArgumentError,
            "Expected exactly one positional argument: mix exagent.gen.live Chat"
          )

      args
    end

    @impl true
    def igniter(igniter), do: ExAgent.Install.generate(igniter)
  end
else
  defmodule Mix.Tasks.Exagent.Gen.Live do
    use Mix.Task
    @moduledoc stability: :stable
    @moduledoc """
    Run `mix exagent.gen.live Chat` using the Igniter archive or dependency.

    **Stability — Stable.**
    """
    @impl true
    def run(argv), do: ExAgent.Mix.IgniterBootstrap.run(__MODULE__, argv)

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
