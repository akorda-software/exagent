defmodule ExAgent.DashboardCheckTest do
  use ExUnit.Case, async: true

  @tag :tmp_dir
  test "the dashboard gate fails if Mix exits zero before ExUnit runs", %{tmp_dir: root} do
    on_exit(fn -> File.rm_rf!(root) end)
    repo = Path.expand("../../..", __DIR__)
    script = Path.join(root, "bin/check-dashboard")
    mix_completion = "bin/lib/mix-completion.sh"
    fixture = Path.join(root, "dashboard")
    File.mkdir_p!(Path.join(root, "bin/lib"))
    File.mkdir_p!(Path.join(fixture, "test"))
    File.cp!(Path.join(repo, "bin/check-dashboard"), script)
    File.cp!(Path.join(repo, mix_completion), Path.join(root, mix_completion))

    File.write!(Path.join(fixture, "mix.exs"), """
    defmodule DashboardGateFixture.MixProject do
      use Mix.Project
      def project, do: [app: :dashboard_gate_fixture, version: "0.0.0"]
    end
    """)

    File.write!(Path.join(fixture, ".formatter.exs"), ~s([inputs: ["mix.exs", "test/*.exs"]]\n))
    File.write!(Path.join(fixture, "test/test_helper.exs"), "System.halt(0)\n")

    git = Path.join(root, "bin/git")
    File.write!(git, "#!/bin/sh\nprintf '%s\\n' fixture\n")
    File.chmod!(git, 0o700)

    assert {output, 70} =
             System.cmd("bash", [script, "--no-deps-get"],
               stderr_to_stdout: true,
               env: [{"PATH", Path.join(root, "bin") <> ":" <> System.fetch_env!("PATH")}]
             )

    assert output =~ "Mix test exited 0 before completing"
    assert [] == Path.wildcard(Path.join(root, ".exagent-local/checks/*/test.done"))
  end
end
