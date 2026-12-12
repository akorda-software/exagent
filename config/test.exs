import Config

# Tests use synthetic per-request credentials, never a developer's .env file.
config :req_llm, load_dotenv: false

# Test repo for ExAgent.Store.Postgres tests. Skipped automatically when the
# database is unreachable (see test/exagent/store/postgres_test.exs).
endpoint =
  case System.get_env("EXAGENT_PG_HOST", "127.0.0.1") do
    "/" <> _ = directory -> [socket_dir: directory]
    host -> [hostname: host]
  end

config :exagent,
       ExAgent.TestRepo,
       [
         username: "postgres",
         password: "postgres",
         database: "exagent_test",
         port: String.to_integer(System.get_env("EXAGENT_PG_PORT", "5432")),
         pool_size: 10
       ] ++ endpoint

config :exagent, :ecto_repos, [ExAgent.TestRepo]
