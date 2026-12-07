# Run from the checkout with plain `elixir test/support/without_crontab.exs`
# after compiling the locked test dependencies. Mix run loads Crontab beforehand.
import ExUnit.Assertions

Mix.start()

requirement =
  Mix.Project.in_project(:exagent, ".", fn _ ->
    assert {:crontab, requirement, opts} =
             List.keyfind(Mix.Project.config()[:deps], :crontab, 0)

    assert opts[:optional]
    requirement
  end)

build = System.get_env("MIX_BUILD_PATH", "_build/test")

for ebin <- Path.wildcard(Path.join(build, "lib/*/ebin")),
    Path.basename(Path.dirname(ebin)) not in ~w(exagent crontab) do
  Code.prepend_path(Path.expand(ebin))
end

refute Code.ensure_loaded?(Crontab.CronExpression.Parser)
refute Code.ensure_loaded?(ExAgent)

assert {:ok, _, %{compile_warnings: [], runtime_warnings: []}} =
         Kernel.ParallelCompiler.compile(Path.wildcard("lib/**/*.ex"), return_diagnostics: true)

alias ExAgent.Coordination.Actors.Calendar

assert Code.ensure_loaded?(Calendar)
refute Code.ensure_loaded?(Crontab.Scheduler)

for configure <- [&Calendar.new/1, &Calendar.scheduler/1] do
  error =
    assert_raise ArgumentError, fn ->
      configure.(fold: :first, time_zone_database: Tz.TimeZoneDatabase)
    end

  assert Exception.message(error) =~
           "requires the optional dependency #{inspect({:crontab, requirement})}"
end

IO.puts("Compiled ExAgent without Crontab and verified the calendar's configuration error.")
