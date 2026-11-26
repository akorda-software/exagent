if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Exagent.Install do
    use Igniter.Mix.Task
    @shortdoc "Install ExAgent conversation infrastructure"

    @impl Mix.Task
    def run(argv), do: ExAgent.Install.check_task_result(super(argv))

    @impl true
    def info(_, _),
      do: %Igniter.Mix.Task.Info{
        group: :exagent,
        positional: [],
        schema: [
          repo: [:string, :keep],
          pubsub: [:string, :keep],
          table: [:string, :keep],
          result_store: [:boolean, :keep]
        ]
      }

    @impl true
    def igniter(igniter), do: ExAgent.Install.install(igniter)
  end
else
  defmodule Mix.Tasks.Exagent.Install do
    use Mix.Task
    @impl true
    def run(_), do: Mix.raise(~s(Add {:igniter, "~> 0.8", only: [:dev]} and retry.))
  end
end
