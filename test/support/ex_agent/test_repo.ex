defmodule ExAgent.TestRepo do
  @moduledoc false
  use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres

  # The load probes create and drop a schema on a disposable database.
  # Keep both the observer and the Ecto pool on the same local endpoint.
  def load_probe_endpoint! do
    "1" = System.fetch_env!("EXAGENT_OFFLINE")
    port = String.to_integer(System.fetch_env!("EXAGENT_PG_PORT"))
    true = port in 1024..65_535 and port not in [5432, 55433]

    case System.get_env("EXAGENT_PG_HOST", "127.0.0.1") do
      "/" <> _ = directory -> [socket_dir: directory, port: port]
      "127.0.0.1" -> [hostname: "127.0.0.1", port: port]
      _ -> raise ArgumentError, "load probes require a local PostgreSQL socket or loopback"
    end
  end
end
