defmodule ExAgent.OutputSchema.Adapter do
  @moduledoc false
  alias ExAgent.OutputSchema.EctoAdapter
  alias ExAgent.Tool.{JSON, Validator}

  @doc false
  def validate_json_definition!(schema) do
    case prepare_json_schema(schema) do
      {:ok, _} ->
        :ok

      {:error, [%{path: path, message: message} | _]} ->
        ExAgent.Options.invalid!(
          "ExAgent.new",
          :output,
          "a valid JSON Schema (#{path}: #{message})"
        )
    end
  end

  def prepare_json_schema(schema) do
    limit = ExAgent.Retention.control_bytes()

    with {:ok, %{"type" => "object"} = normal} <- JSON.normalize(schema),
         true <- IO.iodata_length(Jason.encode_to_iodata!(normal)) <= limit do
      Validator.prepare(normal)
    else
      {:error, _} = error ->
        error

      _ ->
        JSON.error(
          "",
          "schema",
          "Expected a JSON Schema with type object within #{limit} encoded bytes"
        )
    end
  end

  @doc false
  def validate_module!(mod) when is_atom(mod) and mod not in [nil, true, false] do
    implementation!()

    if Code.ensure_loaded?(mod) and function_exported?(mod, :__schema__, 1),
      do: :ok,
      else: invalid_module!()
  end

  def validate_module!(_mod), do: invalid_module!()

  defp invalid_module!,
    do: ExAgent.Options.invalid!("ExAgent.new", :output, ":text or an Ecto schema module")

  @doc false
  def dump(%mod{} = output) do
    # Preserve custom encoders for MCP results and partial-output events.
    with true <- function_exported?(mod, :__schema__, 1),
         Jason.Encoder.Any <- Jason.Encoder.impl_for(output),
         {:module, adapter} <- Code.ensure_loaded(EctoAdapter) do
      adapter.dump(output)
    else
      _ -> output
    end
  end

  def dump(output), do: output

  @doc false
  # Partial-output events also publish changed virtual fields offered to the model.
  def preview_dump(%mod{} = output) do
    with true <- function_exported?(mod, :__schema__, 1),
         Jason.Encoder.Any <- Jason.Encoder.impl_for(output),
         {:module, adapter} <- Code.ensure_loaded(EctoAdapter) do
      adapter.preview_dump(output)
    else
      _ -> output
    end
  end

  def preview_dump(output), do: output

  def implementation! do
    case Code.ensure_loaded(EctoAdapter) do
      {:module, adapter} ->
        adapter

      {:error, :nofile} ->
        raise ArgumentError,
              ~s(Ecto schema output requires the optional dependency {:ecto, "~> 3.14 and >= 3.14.3"}. Add it to your application's deps and recompile ExAgent.)

      {:error, reason} ->
        raise "could not load the Ecto output adapter: #{inspect(reason)}"
    end
  end
end
