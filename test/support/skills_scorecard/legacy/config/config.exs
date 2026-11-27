import Config

config :order_desk, ecto_repos: [OrderDesk.Repo]

config :order_desk, OrderDesk.Repo,
  socket_dir: System.get_env("EXAGENT_SCORECARD_SOCKET", "../pg"),
  port: String.to_integer(System.get_env("PGPORT", "55803")),
  username: System.get_env("PGUSER", "postgres"),
  database: "order_desk_trial",
  pool_size: 4

config :req_llm, load_dotenv: false
config :logger, level: :warning
