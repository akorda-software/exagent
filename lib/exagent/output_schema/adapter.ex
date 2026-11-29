defmodule ExAgent.OutputSchema.Adapter do
  @moduledoc false
  alias ExAgent.OutputSchema.{EctoAdapter, Size}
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
    with {:ok, normal} <- normalize_json_schema(schema), do: Validator.prepare(normal)
  end

  def normalize_json_schema(schema) do
    with :ok <- Size.check(schema),
         {:ok, %{"type" => "object"} = normal} <- JSON.normalize(schema) do
      {:ok, normal}
    else
      {:error, _} = error ->
        error

      _ ->
        JSON.error("", "schema", "Expected a JSON Schema with type object")
    end
  end

  def ecto_json_schema!(mod) do
    adapter = implementation!()
    schema = adapter.json_schema(mod)
    if adapter.field_descriptions?(mod), do: described_size!(schema)
    schema
  end

  # Described definitions need reflection at admission, even in output-tool
  # mode. Legacy definitions derive their schema when building the request.
  def validate_field_descriptions!(mod) do
    adapter = implementation!()
    if adapter.field_descriptions?(mod), do: described_size!(adapter.json_schema(mod))
    :ok
  end

  def validate_field_aliases!(mod) when is_atom(mod) do
    adapter = implementation!()
    if adapter.field_aliases?(mod), do: field_aliases!(mod, ecto_json_schema!(mod))
    :ok
  end

  def validate_field_aliases!(_schema), do: :ok

  def field_aliases!(mod, %{properties: properties}) when is_atom(mod),
    do: implementation!().field_aliases!(mod, properties)

  def field_aliases!(_schema, _json), do: %{}

  defp described_size!(schema) do
    case Size.check(schema) do
      :ok -> :ok
      {:error, [%{message: message}]} -> raise ArgumentError, message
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

  @spec invalid_module!() :: no_return()
  defp invalid_module!,
    do: ExAgent.Options.invalid!("ExAgent.new", :output, ":text or an Ecto schema module")

  @doc false
  def dump(output) do
    case ecto_dump_adapter(output) do
      nil -> output
      adapter -> adapter.dump(output)
    end
  end

  def ecto_dump_adapter(%mod{} = output) do
    with true <- function_exported?(mod, :__schema__, 1),
         Jason.Encoder.Any <- Jason.Encoder.impl_for(output),
         {:module, adapter} <- Code.ensure_loaded(EctoAdapter) do
      adapter
    else
      _ -> nil
    end
  end

  def ecto_dump_adapter(_), do: nil

  @doc false
  # Partial-output events also publish changed virtual fields offered to the model.
  def preview_dump(output) do
    case ecto_dump_adapter(output) do
      nil -> output
      adapter -> adapter.preview_dump(output)
    end
  end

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
