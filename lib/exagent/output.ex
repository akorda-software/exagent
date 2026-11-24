defmodule ExAgent.Output do
  @moduledoc "Describes a structured output tool in an agent's output contract."
  alias ExAgent.Options
  @enforce_keys [:module]
  defstruct [:module, :name, :description]

  @type spec :: %__MODULE__{
          module: module(),
          name: String.t() | nil,
          description: String.t() | nil
        }

  @doc "Configures a schema's tool description and optional branch name in a union."
  @spec tool(module(), keyword()) :: spec()
  def tool(module, opts \\ []) do
    opts = Options.validate!(opts, "Output.tool", [:name, :description], [])
    %__MODULE__{module: module, name: opts[:name], description: opts[:description]}
  end

  @doc false
  def branches!(output) do
    items = if is_list(output), do: output, else: [output]

    if List.improper?(items) or items == [] or Enum.count(items, &(&1 == :text)) > 1,
      do: invalid!("a non-empty list with at most one :text branch")

    union? = length(items) > 1

    branches =
      for item <- items, item != :text do
        spec =
          case item do
            %__MODULE__{} = spec -> spec
            mod -> %__MODULE__{module: mod}
          end

        unless is_atom(spec.module) and Code.ensure_loaded?(spec.module) and
                 function_exported?(spec.module, :__schema__, 1),
               do: invalid!(":text or an Ecto schema module")

        unless is_nil(spec.description) or is_binary(spec.description),
          do: invalid!("a string tool description")

        if !union? and spec.name not in [nil, "final_result"],
          do: invalid!("final_result for a single output")

        name =
          cond do
            spec.name != nil ->
              spec.name

            union? ->
              "final_result_" <>
                (spec.module |> Module.split() |> List.last() |> Macro.underscore())

            true ->
              "final_result"
          end

        unless is_binary(name) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, name),
          do: invalid!("a valid output tool name")

        %{spec | name: name}
      end

    names = Enum.map(branches, & &1.name)
    if names != Enum.uniq(names), do: invalid!("distinct output tool names")
    branches
  end

  @doc false
  def reserved?(name), do: is_binary(name) and String.starts_with?(name, "final_result")

  defp invalid!(expected), do: Options.invalid!("ExAgent.new", :output, expected)
end
