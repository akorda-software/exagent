# Offline bootstrap-boundary and diagnostic regressions, using the system temp directory:
#   elixir test/support/package_acceptance_isolation.exs /absolute/package.tar
# No install/download/build command is executed by these controls.

defmodule PackageAcceptance.Isolation do
  import ExUnit.Assertions

  def main(tar) do
    base =
      Path.join(System.tmp_dir!(), "exagent-package-isolation-#{System.os_time(:nanosecond)}")

    File.mkdir!(base)
    check_optional_tasks!(tar, base)
    host = Path.join(base, "fake-host")
    File.mkdir!(host)
    sentinel = Path.join(host, "sentinel")
    File.write!(sentinel, "must not change")
    foreign = Path.join(host, "foreign.exs")
    File.write!(foreign, ~s[IO.puts("FOREIGN_PROJECT_EXECUTED"); System.halt(77)\n])
    original_host = inventory(host)
    runner = Path.expand("package_acceptance.exs", __DIR__)

    original =
      File.read!(runner)
      |> replace!(
        ~s[Code.require_file("testing_audit_harness.exs", __DIR__)],
        ~s[Code.require_file(#{inspect(Path.expand("testing_audit_harness.exs", __DIR__))})]
      )

    env = [
      {"MIX_HOME", Path.join(host, "mix")},
      {"MIX_ARCHIVES", Path.join(host, "archives")},
      {"MIX_ESCRIPTS", Path.join(host, "escripts")},
      {"MIX_REBAR3", Path.join(host, "rebar3")},
      {"MIX_EXS", foreign},
      {"MIX_INSTALL_RESTORE_PROJECT_DIR", host},
      {"MIX_INSTALL_DIR", Path.join(host, "install")},
      {"MIX_TARGET", "external_target"},
      {"MIX_ENV", "prod"},
      {"MIX_PATH", Path.join(host, "code")},
      {"MIX_QUIET", "1"},
      {"HEX_HOME", Path.join(host, "hex")},
      {"XDG_CACHE_HOME", Path.join(host, "cache")},
      {"XDG_CONFIG_HOME", Path.join(host, "config")},
      {"XDG_DATA_HOME", Path.join(host, "data")},
      {"REBAR_CACHE_DIR", Path.join(host, "rebar-cache")},
      {"REBAR_GLOBAL_CONFIG_DIR", Path.join(host, "rebar-config")}
    ]

    # Exercise the CLI with help in the positive; the second bootstrap halts.
    # Even an accidentally removed guard cannot install anything in this copy.
    safe =
      original
      |> replace!(
        ~s|command!(base, "tooling-hex", ["local.hex", "--force"], env)|,
        ~s|command!(base, "tooling-hex", ["help"], env)|
      )
      |> replace!(
        ~s|command!(base, "tooling-rebar", ["local.rebar", "--force"], env)|,
        "System.halt(0)"
      )

    for {label, needle, reason} <- [
          {"archives", ~s|{"MIX_ARCHIVES", Path.join(base, "mix-home/archives")},|,
           "non-isolated destination: archives"},
          {"project", ~s|{"MIX_EXS", nil},|, "non-isolated selector: MIX_EXS"},
          {"restore", ~s|{"MIX_INSTALL_RESTORE_PROJECT_DIR", nil},|,
           "non-isolated selector: MIX_INSTALL_RESTORE_PROJECT_DIR"},
          {"target", ~s|{"MIX_TARGET", "host"},|, "non-isolated selector: MIX_TARGET"}
        ] do
      copy = write_copy(base, "without-#{label}", replace!(safe, needle, ""))
      work = base <> "-negative-#{label}"
      assert run(base, label, copy, tar, work, env, []) == 1
      assert File.read!(Path.join(work, "tooling-preflight.log")) =~ reason
      refute File.exists?(Path.join(work, "tooling-hex.log"))
      refute File.read!(Path.join(work, "tooling-preflight.log")) =~ "FOREIGN_PROJECT_EXECUTED"
    end

    work = base <> "-positive"
    assert run(base, "positive", runner, tar, work, env, ["--prepare-only"]) == 0

    assert File.read!(Path.join(work, "tooling-preflight.log")) =~
             "verified effective CLI project: none"

    refute File.exists?(Path.join(work, "tooling-hex.log"))

    # A fresh directory below an arbitrary real parent is valid on CI too; no
    # /tmp/opencode installation or host-specific naming convention is needed.
    portable_parent = Path.join(base, "runner-temp")
    File.mkdir!(portable_parent)
    portable_work = Path.join(portable_parent, "package-consumers")
    assert run(base, "portable", runner, tar, portable_work, env, ["--prepare-only"]) == 0

    assert File.read!(Path.join(portable_work, "tooling-preflight.log")) =~
             "verified temporary tooling destinations"

    refute File.exists?(Path.join(portable_work, "tooling-hex.log"))

    warning =
      replace!(
        original,
        ~s|Mix.CLI.main(["help"])|,
        ~s|IO.warn("preflight diagnostic control"); Mix.CLI.main(["help"])|
      )

    copy = write_copy(base, "preflight-warning", warning)
    work = base <> "-preflight-warning"
    assert run(base, "preflight-warning", copy, tar, work, env, ["--prepare-only"]) == 1

    assert File.read!(Path.join(work, "phase-tooling-preflight.term")) =~
             "preflight diagnostic control"

    refute File.exists?(Path.join(work, "tooling-hex.log"))

    copy = write_copy(base, "help", safe)
    work = base <> "-help"
    assert run(base, "help", copy, tar, work, env, []) == 0
    assert File.read!(Path.join(work, "tooling-hex.log")) =~ "mix help"
    refute File.read!(Path.join(work, "tooling-hex.log")) =~ "FOREIGN_PROJECT_EXECUTED"

    local_project = """
    IO.puts("SYNTHETIC_LOCAL_PROJECT_EXECUTED")
    defmodule SyntheticLocal.MixProject do
      use Mix.Project
      def project, do: [app: :synthetic_local, version: "0.0.0", deps: []]
    end
    """

    local =
      replace!(
        safe,
        ~s|command!(base, "tooling-hex", ["help"], env)|,
        ~s|File.write!(Path.join(base, "mix.exs"), #{inspect(local_project)}); command!(base, "tooling-hex", ["help"], env)|
      )

    copy = write_copy(base, "local-project", local)
    work = base <> "-local-project"
    assert run(base, "local-project", copy, tar, work, env, []) == 0
    assert File.read!(Path.join(work, "tooling-hex.log")) =~ "SYNTHETIC_LOCAL_PROJECT_EXECUTED"
    refute File.read!(Path.join(work, "tooling-hex.log")) =~ "FOREIGN_PROJECT_EXECUTED"

    # The guard is also required at command time, not only during preflight.
    poisoned =
      replace!(
        safe,
        ~s|command!(base, "tooling-hex", ["help"], env)|,
        ~s|command!(base, "tooling-hex", ["help"], env ++ [{"MIX_EXS", #{inspect(foreign)}}])|
      )

    copy = write_copy(base, "late-selector", poisoned)
    work = base <> "-late-selector"
    assert run(base, "late-selector", copy, tar, work, env, []) == 1
    assert File.read!(Path.join(work, "tooling-hex.log")) =~ "non-isolated selector: MIX_EXS"
    refute File.read!(Path.join(work, "tooling-hex.log")) =~ "FOREIGN_PROJECT_EXECUTED"

    outside = Path.join(base, "fake-external-target")
    File.mkdir!(outside)
    File.write!(Path.join(outside, "sentinel"), "unchanged")
    link = base <> "-linked-parent"
    dangling = base <> "-dangling"
    File.ln_s!(outside, link)
    File.ln_s!(Path.join(base, "missing-target"), dangling)
    existing_file = Path.join(base, "existing-file")
    File.write!(existing_file, "unchanged")

    for {label, work} <- [
          {"ancestor", Path.join(link, "new-work")},
          {"symlink", link},
          {"dangling", dangling},
          {"existing", base},
          {"existing-file", existing_file},
          {"missing-parent", Path.join(base, "missing-parent/new-work")}
        ] do
      assert run(base, label, runner, tar, work, env, ["--prepare-only"]) == 1
      assert File.read!(Path.join(base, label <> ".log")) =~ "work-dir"
    end

    assert File.read_link!(link) == outside
    assert File.read_link!(dangling) == Path.join(base, "missing-target")
    assert inventory(outside) == %{"sentinel" => "unchanged"}
    assert File.read!(existing_file) == "unchanged"
    refute File.exists?(Path.join(base, "missing-target"))
    assert inventory(host) == original_host

    # Substitute only child task output, preserving the runner's real phase
    # recording and strict decision. This is diagnostic classification evidence,
    # not a package compile/runtime pass. Preflight still uses the real CLI.
    replay =
      original
      |> replace!(
        ~s[Path.expand("../fixtures/package_acceptance", __DIR__)],
        inspect(Path.expand("../fixtures/package_acceptance", __DIR__))
      )
      |> replace!(~s|script = project_guard() <> "Mix.CLI.main(System.argv())\\n"|, """
        warning = if System.get_env("ISOLATION_WARNING_PHASE") == name, do: "synthetic.erl:1: Warning: diagnostic control\\n", else: ""
        artifact = cond do
          name == "graph" -> ~s[File.write!("graph.term", "synthetic graph evidence"); ]
          name == "smoke" ->
            # Deliberately synthetic diagnostic replay, not executed contracts.
            data = %{tests: ExAgent.TestingAuditHarness.package_manifest("none")}
            stats = %{total: 8, failures: 0, excluded: 0, skipped: 0}
            ~s|File.write!("runtime-results.etf", | <> inspect(:erlang.term_to_binary(data), limit: :infinity) <> "); " <>
              ~s|File.write!("runtime-stats.etf", | <> inspect(:erlang.term_to_binary(stats), limit: :infinity) <> "); "
          true -> ""
        end
        script = artifact <> "IO.write(" <> inspect(warning) <> ")"
      """)

    copy = write_copy(base, "diagnostics", replay)

    for phase <- [
          "clean",
          "tooling-hex",
          "tooling-rebar",
          "deps-get",
          "compile-edge",
          "compile",
          "graph",
          "smoke"
        ] do
      work = base <> "-diagnostic-#{phase}"
      expected = if phase == "clean", do: 0, else: 1

      assert run(
               base,
               "diagnostic-#{phase}",
               copy,
               tar,
               work,
               env ++ [{"ISOLATION_WARNING_PHASE", phase}],
               ["--mode", "none"]
             ) == expected

      summary = File.read!(Path.join(work, "summary.term"))
      assert summary =~ "runtime_contracts: :passed"
      assert File.read!(Path.join([work, "none", "graph.term"])) == "synthetic graph evidence"
      assert File.read!(Path.join([work, "none", "phase-graph.term"])) =~ ~s|phase: "graph"|

      if phase != "clean" do
        assert summary =~ ~s|warning_phases: "#{phase}"|
        assert summary =~ "Warning: diagnostic control"
      end
    end

    assert inventory(host) == original_host

    IO.puts(
      "PASS: guarded CLI, project/tooling selectors, symlinks, and strict diagnostics; fake-host unchanged"
    )

    IO.puts("Evidence: #{base}")
  end

  defp replace!(source, needle, replacement) do
    assert length(:binary.matches(source, needle)) == 1,
           "update fault injection after runner refactor: #{needle}"

    String.replace(source, needle, replacement)
  end

  defp write_copy(base, name, source) do
    path = Path.join(base, name <> ".exs")
    File.write!(path, source)
    path
  end

  defp run(base, name, script, tar, work, env, args) do
    {output, status} =
      System.cmd(
        "elixir",
        [script, "--tar", Path.expand(tar), "--work-dir", work] ++ args,
        env: env,
        stderr_to_stdout: true
      )

    File.write!(Path.join(base, name <> ".log"), output)
    status
  end

  # A consumer resolves the published requirements independently of mix.lock.
  # Inspect Hex's actual metadata, including optional edges absent in this host.
  defp check_requirements!(outer, base) do
    metadata = Path.join(base, "metadata.config")
    File.write!(metadata, Map.fetch!(outer, ~c"metadata.config"))
    {:ok, terms} = :file.consult(metadata)

    requirements =
      Map.new(Map.fetch!(Map.new(terms), "requirements"), fn entry ->
        dep = Map.new(entry)
        {dep["name"], dep}
      end)

    for {app, optional, supported, rejected} <- [
          {"req_llm", false, ~w(1.33.0), ~w(1.32.0)},
          {"mint", false, ~w(1.12.1), ~w(1.11.0 1.12.0)},
          {"decimal", false, ~w(3.1.2 3.2.1), ~w(2.4.1 3.1.1 3.2.0)},
          {"hpax", false, ~w(1.1.1), ~w(1.1.0)},
          {"plug", true, ~w(1.20.6), ~w(1.20.4 1.20.5)},
          {"igniter", true, ~w(0.8.0 0.8.4 0.9.0), ~w(0.8.1 0.8.2 0.8.3)}
        ] do
      assert %{"optional" => ^optional, "requirement" => range} = requirements[app]
      for version <- supported, do: assert(Version.match?(version, range))
      for version <- rejected, do: refute(Version.match?(version, range))
    end
  end

  defp check_optional_tasks!(tar, base) do
    {:ok, outer} = :erl_tar.extract(String.to_charlist(tar), [:memory])
    outer = Map.new(outer)
    check_requirements!(outer, base)
    packed = Map.fetch!(outer, ~c"contents.tar.gz")
    {:ok, contents} = :erl_tar.extract({:binary, packed}, [:compressed, :memory])
    files = Map.new(contents, fn {path, bytes} -> {to_string(path), bytes} end)

    for name <- ~w(agents agent chat conversation worker index show chat_test worker_test) do
      assert Map.has_key?(files, "priv/templates/exagent.gen.live/#{name}.eex")
    end

    for name <- ~w(agent tools agent_test eval cassette worker worker_test) do
      assert Map.has_key?(files, "priv/templates/exagent.gen.agent/#{name}.eex")
    end

    consumer = Path.join(base, "without-igniter")
    File.mkdir!(consumer)

    bootstrap = Path.join(base, "exagent_igniter_bootstrap.ex")
    File.write!(bootstrap, Map.fetch!(files, "lib/mix/exagent_igniter_bootstrap.ex"))

    for task <- ~w(exagent.install exagent.gen.live exagent.gen.agent exagent.gen.approvals) do
      file = Path.join(base, task <> ".ex")
      File.write!(file, Map.fetch!(files, "lib/mix/tasks/#{task}.ex"))

      {output, status} =
        System.cmd("elixir", ["-r", bootstrap, "-r", file, "-S", "mix", task],
          cd: consumer,
          stderr_to_stdout: true,
          env: [
            {"MIX_HOME", base},
            {"MIX_ARCHIVES", Path.join(base, "empty-archives")},
            {"MIX_PATH", nil},
            {"MIX_EXS", nil}
          ]
        )

      assert status == 1
      assert output =~ ~s({:igniter, "~> 0.8", only: [:dev]})
      assert File.ls!(consumer) == []
    end
  end

  defp inventory(dir), do: Map.new(File.ls!(dir), &{&1, File.read!(Path.join(dir, &1))})
end

[tar] = System.argv()
PackageAcceptance.Isolation.main(tar)
