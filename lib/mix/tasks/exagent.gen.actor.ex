defmodule Mix.Tasks.Exagent.Gen.Actor do
  use Mix.Task

  @shortdoc "Generate a keyed actor and its process-free test"
  @moduledoc stability: :candidate
  @moduledoc """
  Generate an `ExAgent.Coordination.Actor` module and its unit test.

  **Stability — Candidate.**

      mix exagent.gen.actor MyApp.Orders.OrderActor

  The argument is the full module name. The task writes
  `lib/my_app/orders/order_actor.ex` and
  `test/my_app/orders/order_actor_test.exs` relative to the current directory.
  The actor arms a heartbeat on `:started` and on every `:recovered`, and stops
  after three `:directive_failed` signals. The test uses
  `ExAgent.Coordination.Testing.run_handler/3` and starts no process.

  The task never overwrites a file. If either target exists it writes
  nothing and raises a `Mix.Error` naming the existing paths. See
  [Test and generate actors](coordination-actors.md#test-and-generate-actors)
  and [Keyed actors and teams](actors.md).
  """

  @name ~r/\A[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*\z/
  @templates "templates/exagent.gen.actor"

  @impl Mix.Task
  def run([name]) do
    unless byte_size(name) <= 120 and Regex.match?(@name, name) do
      Mix.raise("Expected a module name, e.g. mix exagent.gen.actor MyApp.Orders.OrderActor")
    end

    path = Macro.underscore(name)

    files = [
      {"actor.eex", Path.join("lib", path <> ".ex")},
      {"actor_test.eex", Path.join("test", path <> "_test.exs")}
    ]

    case Enum.filter(files, fn {_, target} -> File.exists?(target) end) do
      [] ->
        for {template, target} <- files do
          source = Path.join([:code.priv_dir(:exagent), @templates, template])
          Mix.Generator.create_file(target, EEx.eval_file(source, assigns: [module: name]))
        end

        Mix.shell().info("""

        Start the actor under an ExAgent.Coordination.Actors runtime, then run:

            mix test #{elem(List.last(files), 1)}
        """)

      existing ->
        Mix.raise(
          "mix exagent.gen.actor does not overwrite files. Remove or rename: " <>
            Enum.map_join(existing, ", ", &elem(&1, 1))
        )
    end
  end

  def run(_argv),
    do: Mix.raise("Expected one module name: mix exagent.gen.actor MyApp.Orders.OrderActor")
end
