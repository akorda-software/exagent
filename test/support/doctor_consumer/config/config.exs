import Config

config :doctor_consumer, :exagent_doctor, store: {ExAgent.Store.Postgres, DoctorConsumer.Repo}
