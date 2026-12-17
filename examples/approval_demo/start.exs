# Launch via run.sh, which prepares a private PostgreSQL instance.
root = Path.expand("../..", __DIR__)

Mix.install(
  [
    {:exagent, path: root},
    {:ecto_sql, "~> 3.14"},
    {:postgrex, "~> 0.23.1"},
    {:phoenix, "~> 1.8.19"},
    {:phoenix_live_view, "~> 1.2.17"},
    {:bandit, "~> 1.12"},
    {:oban, "~> 2.24.3"}
  ],
  lockfile: if(File.exists?(Path.join(root, "mix.lock")), do: Path.join(root, "mix.lock")),
  config: [req_llm: [load_dotenv: false]]
)

Code.require_file("demo.exs", __DIR__)

case System.get_env("EXAGENT_DEMO_SELFTEST") do
  nil ->
    ApprovalDemo.start()
    Process.sleep(:infinity)

  phase ->
    Logger.configure(level: :warning)
    Code.require_file("selftest.exs", __DIR__)
    ApprovalDemo.start()
    System.halt(ApprovalDemo.SelfTest.run(phase))
end
