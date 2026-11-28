if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Exagent.Gen.Agent do
    use Igniter.Mix.Task
    @shortdoc "Generate a background agent with tests and an offline Eval"
    @moduledoc stability: :stable
    @moduledoc """
    Generate a host-owned agent, tools, tests and a replayable Eval.

    **Stability — Stable.**

        mix exagent.gen.agent Billing.Refunds --yes

    By default this configures an Oban worker, PostgreSQL migrations and a
    catalogue lock. Apply the migrations before submitting jobs. Use `--repo`
    to select a configured PostgreSQL Repo when the host has more than one.
    Use `--no-durable` to generate the agent, unit test and Eval alone.
    """

    @switches [durable: [:boolean, :keep], repo: [:string, :keep]]
    @moduledoc mix_switches: @switches

    @impl Mix.Task
    def run(argv),
      do: ExAgent.Install.check_task_result(super(ExAgent.Mix.IgniterBootstrap.args(argv)))

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    @impl true
    def info(_, _) do
      %Igniter.Mix.Task.Info{
        group: :exagent,
        positional: [:name],
        example: "mix exagent.gen.agent Billing.Refunds",
        schema: @switches
      }
    end

    @impl true
    def parse_argv(argv) do
      args = super(argv)
      grouped = Igniter.Util.Info.args_for_group(argv, :exagent)

      if length(grouped) - length(args.argv_flags) != 1 do
        raise ArgumentError, "Expected one agent name: mix exagent.gen.agent Billing.Refunds"
      end

      args
    end

    @impl true
    def igniter(igniter), do: ExAgent.Mix.GenAgent.generate(igniter)
  end
else
  defmodule Mix.Tasks.Exagent.Gen.Agent do
    use Mix.Task
    @moduledoc stability: :stable
    @moduledoc """
    Generate a background agent using the Igniter archive or dependency.

    **Stability — Stable.**
    """

    @impl true
    def run(argv), do: ExAgent.Mix.IgniterBootstrap.run(__MODULE__, argv)

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
