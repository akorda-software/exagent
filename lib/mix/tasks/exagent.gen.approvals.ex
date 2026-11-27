if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Exagent.Gen.Approvals do
    use Igniter.Mix.Task
    @shortdoc "Generate a host-owned Phoenix inbox for durable reviews"
    @moduledoc stability: :candidate
    @moduledoc """
    Generate a reviewer inbox with an authenticated Phoenix chat installation.

    **Stability — Candidate.**

        mix exagent.gen.approvals --yes

    The host grants reviewers access to specific namespaces. The generated
    policy requires a reviewer other than the requester and sends decisions
    through the existing PostgreSQL Store and Oban workers.
    """

    @impl Mix.Task
    def run(argv),
      do: ExAgent.Install.check_task_result(super(ExAgent.Mix.IgniterBootstrap.args(argv)))

    @doc false
    def __mix_recompile__?, do: !Code.ensure_loaded?(Igniter)

    @impl true
    def info(_, _), do: %Igniter.Mix.Task.Info{group: :exagent}

    @impl true
    def parse_argv(argv) do
      args = super(argv)
      grouped = Igniter.Util.Info.args_for_group(argv, :exagent)

      if length(grouped) != length(args.argv_flags) do
        raise ArgumentError, "This task takes no positional arguments: mix exagent.gen.approvals"
      end

      args
    end

    @impl true
    def igniter(igniter), do: ExAgent.Mix.GenApprovals.generate(igniter)
  end
else
  defmodule Mix.Tasks.Exagent.Gen.Approvals do
    use Mix.Task
    @moduledoc stability: :candidate
    @moduledoc """
    Generate a Phoenix reviewer inbox using the Igniter archive or dependency.

    **Stability — Candidate.**
    """

    @impl true
    def run(argv), do: ExAgent.Mix.IgniterBootstrap.run(__MODULE__, argv)

    @doc false
    def __mix_recompile__?, do: Code.ensure_loaded?(Igniter)
  end
end
