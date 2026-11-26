defmodule ExAgent.Test.NamedModel do
  @moduledoc false
  @behaviour ExAgent.Model

  alias ExAgent.Models.Test
  alias ExAgent.RequestError

  defstruct provider: "test", name: "test", script: [], index: 0, profile: nil

  @impl true
  def system(model), do: model.provider

  @impl true
  def model_name(model), do: model.name

  @impl true
  def profile(model), do: Test.profile(%Test{profile: model.profile})

  @impl true
  def validate_resume(_model, _messages, _settings, _params), do: :ok

  @impl true
  def request(model, messages, settings, params) do
    model |> test_model() |> Test.request(messages, settings, params) |> update_model(model)
  end

  @impl true
  def request_stream(model, messages, settings, params) do
    model
    |> test_model()
    |> Test.request_stream(messages, settings, params)
    |> Stream.map(&update_model(&1, model))
  end

  defp test_model(model), do: %Test{script: model.script, index: model.index}

  defp update_model({tag, response, %Test{index: index}}, model) when tag in [:ok, :response],
    do: {tag, response, %{model | index: index}}

  defp update_model({:error, %RequestError{model: %Test{index: index}} = error}, model),
    do: {:error, %{error | model: %{model | index: index}}}

  defp update_model(event, _model), do: event
end
