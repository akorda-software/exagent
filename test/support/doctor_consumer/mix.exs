defmodule DoctorConsumer.MixProject do
  use Mix.Project

  def project do
    [
      app: :doctor_consumer,
      version: "0.1.0",
      deps: [{:exagent, path: System.fetch_env!("EXAGENT_DOCTOR_TEST_PROJECT")}]
    ]
  end

  def application, do: [mod: {DoctorConsumer, []}]
end
