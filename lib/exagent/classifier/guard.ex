defmodule ExAgent.Classifier.Guard do
  @moduledoc false
  use ExAgent.Capability

  alias ExAgent.{Classifier, Verdict}
  alias ExAgent.Classifier.{Error, Result}
  alias ExAgent.Guardrail

  @enforce_keys [:classifier, :stage, :name, :input, :allow]
  defstruct @enforce_keys ++ [:window]

  @type t :: %__MODULE__{}

  @impl true
  def guardrails(guard), do: [guard]

  def valid?(%__MODULE__{classifier: %Classifier{} = classifier} = guard) do
    Guardrail.valid_window?(guard.stage, guard.window) and
      Guardrail.identifier?(guard.name) and is_function(guard.input, 1) and
      is_list(guard.allow) and guard.allow != [] and not List.improper?(guard.allow) and
      Enum.all?(guard.allow, &Map.has_key?(classifier.labels, &1))
  end

  def valid?(_), do: false

  def check(%__MODULE__{} = guard, value, scope) do
    with {:ok, input} <- project(guard.input, value) do
      case Classifier.classify_guard(guard.classifier, input, scope) do
        {:ok, %Result{} = result} ->
          result |> Verdict.classified(guard.allow) |> Verdict.guardrail()

        {:error, %Error{reason: reason}} ->
          {:error, reason}
      end
    end
  end

  def project(fun, value) do
    {:ok, fun.(value)}
  rescue
    _ -> {:error, :invalid_input}
  catch
    :throw, :exagent_stream_cancelled -> throw(:exagent_stream_cancelled)
    _, _ -> {:error, :invalid_input}
  end
end
