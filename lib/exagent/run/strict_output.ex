defmodule ExAgent.Run.StrictOutput do
  @moduledoc false

  alias ExAgent.{Model, ModelProfile}
  alias ExAgent.Models.{Fallback, ReqLLM, Test}
  alias ExAgent.Models.ReqLLM.StrictSchema

  def projection(%ReqLLM{} = model, %{output_strict: true} = params),
    do: ReqLLM.strict_output_projection(model, params)

  def projection(model, %{output_strict: true} = params) do
    with :ok <- ModelProfile.check_strict_output(Model.profile(model), params),
         do: project_model(model, params)
  end

  def projection(_, _), do: {:ok, nil}

  def check_request(model, params) do
    case projection(model, params) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, {:unsupported, :strict_output}}
    end
  end

  defp project_model(%Test{}, params), do: StrictSchema.openai(params)

  defp project_model(%Fallback{} = model, params) do
    model
    |> leaves()
    |> Enum.reduce_while({:ok, []}, fn leaf, {:ok, schemas} ->
      case projection(leaf, params) do
        {:ok, schema} -> {:cont, {:ok, [schema | schemas]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, schemas} -> {:ok, Enum.reverse(schemas)}
      error -> error
    end
  end

  # A custom adapter owns its wire projection under its declared profile.
  defp project_model(_, _), do: {:ok, nil}

  defp leaves(%Fallback{models: models}), do: Stream.flat_map(models, &leaves/1)
  defp leaves(model), do: [model]
end
