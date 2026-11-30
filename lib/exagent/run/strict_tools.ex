defmodule ExAgent.Run.StrictTools do
  @moduledoc false

  alias ExAgent.{Model, ModelProfile}
  alias ExAgent.Models.ReqLLM.StrictSchema

  def projection(model, tools) do
    with :ok <- ModelProfile.check_strict_tools(Model.profile(model), %{strict_tools: true}),
         do: StrictSchema.function_tools(tools)
  end

  def check_request(model, %{strict_tools: true, function_tools: tools}) do
    case projection(model, tools) do
      {:ok, _} -> :ok
      {:error, {name, path, _reason}} -> unsupported(name, path)
      {:error, _} = error -> error
    end
  end

  def check_request(_, _), do: :ok

  def unsupported(name, path), do: {:error, {:unsupported, {:strict_tools, name, path}}}
end
