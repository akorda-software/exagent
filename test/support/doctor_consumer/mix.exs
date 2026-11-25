defmodule DoctorConsumer.MixProject do
  use Mix.Project

  def project do
    [app: :doctor_consumer, version: "0.1.0", deps: [{:exagent, path: "../../.."}]]
  end
end
