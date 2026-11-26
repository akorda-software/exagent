defmodule ExAgent.ContinuationBindingModel do
  @moduledoc false
  @behaviour ExAgent.Model
  defstruct [
    :binding,
    :observer,
    script: [],
    index: 0,
    usage: :unknown,
    profile: %ExAgent.ModelProfile{supports_tools: true}
  ]

  def model_name(_), do: "test"
  def system(_), do: "test"
  def profile(model), do: model.profile
  def validate_resume(_, _, _, _), do: :ok

  def continuation_binding(model) do
    if model.observer, do: send(model.observer, :binding_called)
    {:ok, model.binding}
  end

  def request(model, messages, settings, params) do
    {:ok, response, next} =
      ExAgent.Models.Test.request(
        %ExAgent.Models.Test{script: model.script, index: model.index, usage: model.usage},
        messages,
        settings,
        params
      )

    {:ok, response, %{model | index: next.index}}
  end
end
