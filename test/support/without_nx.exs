# Run from the checkout with plain `elixir test/support/without_nx.exs`
# after compiling the locked test dependencies. Mix run loads Nx beforehand.
import ExUnit.Assertions

Mix.start()

nx_requirement =
  Mix.Project.in_project(:exagent, ".", fn _ ->
    assert {:nx, requirement, opts} = List.keyfind(Mix.Project.config()[:deps], :nx, 0)
    assert opts[:optional]
    requirement
  end)

build = System.get_env("MIX_BUILD_PATH", "_build/test")

for ebin <- Path.wildcard(Path.join(build, "lib/*/ebin")),
    Path.basename(Path.dirname(ebin)) not in ~w(exagent nx complex) do
  Code.prepend_path(Path.expand(ebin))
end

refute Code.ensure_loaded?(Nx)
refute Code.ensure_loaded?(Nx.Serving)
refute Code.ensure_loaded?(ExAgent)

assert {:ok, _, %{compile_warnings: [], runtime_warnings: []}} =
         Kernel.ParallelCompiler.compile(Path.wildcard("lib/**/*.ex"), return_diagnostics: true)

assert Code.ensure_loaded?(ExAgent.Classifier.NxServing)
refute Code.ensure_loaded?(Nx.Serving)

error =
  assert_raise ArgumentError, fn ->
    ExAgent.Classifier.NxServing.new({:local, WithoutNxProbe.Serving})
  end

assert Exception.message(error) =~
         "requires the optional dependency #{inspect({:nx, nx_requirement})}"

IO.puts("Compiled ExAgent without Nx and verified the adapter's dependency error.")
