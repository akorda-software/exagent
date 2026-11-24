if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Exagent.Gen.Live do
    use Igniter.Mix.Task
    @shortdoc "Generate a host-owned Phoenix chat"
    @impl true
    def info(_, _),
      do: %Igniter.Mix.Task.Info{
        group: :exagent,
        positional: [:name],
        schema: [model: :string, scope: :string, auth: :boolean]
      }

    @impl true
    def igniter(igniter), do: ExAgent.Install.generate(igniter)
  end
else
  defmodule Mix.Tasks.Exagent.Gen.Live do
    use Mix.Task
    @impl true
    def run(_), do: Mix.raise(~s(Add {:igniter, "~> 0.8", only: [:dev]} and retry.))
  end
end
