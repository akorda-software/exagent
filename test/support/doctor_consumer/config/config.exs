import Config

config :doctor_consumer, :exagent_doctor,
  model: "openai:doctor-dated-alias",
  store: {ExAgent.Store.Postgres, DoctorConsumer.Repo}

config :llm_db,
  custom: %{
    openai: [
      models: %{
        "doctor-dated-model" => %{
          aliases: ["doctor-dated-alias"],
          lifecycle: %{status: "active", retires_at: "2999-01-01", replacement: "gpt-4o"}
        },
        "doctor-invalid-retirement" => %{
          lifecycle: %{status: "active", retires_at: "2999-02-30"}
        },
        "doctor-deprecated" => %{lifecycle: %{status: "deprecated"}}
      }
    ]
  }
