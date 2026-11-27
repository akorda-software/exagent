defmodule ExAgent.Output do
  @moduledoc stability: :stable
  @moduledoc """
  Describes a structured output in an agent's output contract.

  **Stability — Stable.**

  `tool/2` names a schema's output tool. `function/4` adds an output function:
  the model calls the tool with the schema's arguments, and the run's output
  is the value the function returns for the validated map or Ecto struct.
  """
  alias ExAgent.Options
  @enforce_keys [:module]
  defstruct [:module, :name, :description, :function]

  @typedoc """
  The result of an output function. `{:ok, value}` makes `value` the run's
  output; `{:retry, message}` sends `message` back to the model and counts
  toward `:output_retries`; `{:error, reason}` fails the run with
  `{:output_function_failed, name, reason}`.
  """
  @type function_result :: {:ok, term()} | {:retry, String.t()} | {:error, term()}

  @type schema :: module() | map()
  @type spec :: %__MODULE__{
          module: schema(),
          name: String.t() | nil,
          description: String.t() | nil,
          function: (map(), ExAgent.RunContext.t() -> function_result()) | nil
        }

  @doc "Configures a schema's tool description and optional branch name in a union."
  @spec tool(schema(), keyword()) :: spec()
  def tool(module, opts \\ []) do
    opts = Options.validate!(opts, "Output.tool", [:name, :description], [])
    %__MODULE__{module: module, name: opts[:name], description: opts[:description]}
  end

  @doc """
  An output function under the output tool `name`.

  The model calls `name` with the arguments of the JSON Schema or Ecto module. Once they pass
  the schema and the agent's `:output_validators`, the run calls
  `fun.(output, ctx)` once and its `{:ok, value}` becomes `Result.output`, with
  `Result.output_name` set to `name`. The name is any valid tool name, also for
  a single output, and must differ from the agent's tools.

  `{:retry, message}` or `raise ExAgent.ModelRetry` sends `message` back to
  the model and counts toward `:output_retries`. `{:error, reason}`, an
  exception or any other return fails the run with
  `{:output_function_failed, name, reason}`, where an exception's reason is
  `{:raised, message}` and an unexpected return's is
  `{:invalid_result, inspected}`.

  A crash before the run persists its result calls the function again, so it
  must be pure or idempotent: effects belong in tools with approval. In a run
  with a continuation, or in a durable composition or delegation, the value
  must be exact JSON (string keys, no structs or atoms other than `true`,
  `false` and `nil`), or the run fails with `{:output_not_persistable, name}`.
  Output functions need `output_mode: :tool`. The continuation records each
  branch as a function, so resuming with a plain output where a function was,
  or the reverse, fails with `:continuation_output_changed`.

  Options: `:description`, the tool description the model sees.
  """
  @spec function(
          String.t(),
          schema(),
          (map(), ExAgent.RunContext.t() -> function_result()),
          keyword()
        ) :: spec()
  def function(name, schema_module, fun, opts \\ []) do
    opts = Options.validate!(opts, "Output.function", [:description], [])

    unless is_binary(name), do: Options.invalid!("Output.function", :name, "a string")

    unless is_function(fun, 2),
      do: Options.invalid!("Output.function", :function, "a function of arity 2")

    %__MODULE__{
      module: schema_module,
      name: name,
      description: opts[:description],
      function: fun
    }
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

        unless is_map(spec.module) and not is_struct(spec.module),
          do: ExAgent.OutputSchema.Adapter.validate_module!(spec.module)

        unless is_nil(spec.description) or is_binary(spec.description),
          do: invalid!("a string tool description")

        unless is_nil(spec.function) or (is_function(spec.function, 2) and is_binary(spec.name)),
          do: invalid!("an output function of arity 2 with a name")

        # A single plain output keeps the 2.x name; an output function names
        # its own tool.
        if !union? and is_nil(spec.function) and spec.name not in [nil, "final_result"],
          do: invalid!("final_result for a single output")

        name =
          cond do
            spec.name != nil ->
              spec.name

            union? and is_map(spec.module) ->
              "final_result_json"

            union? ->
              "final_result_" <>
                (spec.module |> Module.split() |> List.last() |> Macro.underscore())

            true ->
              "final_result"
          end

        unless tool_name?(name), do: invalid!("a valid output tool name")

        %{spec | name: name}
      end

    names = Enum.map(branches, & &1.name)
    if names != Enum.uniq(names), do: invalid!("distinct output tool names")
    branches
  end

  @doc false
  # The names of the branches that end in an output function.
  def functions!(output) do
    for %{function: fun, name: name} <- branches!(output), fun != nil, do: name
  end

  @doc false
  def reserved?(name), do: is_binary(name) and String.starts_with?(name, "final_result")

  @doc false
  def tool_name?(name), do: is_binary(name) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,64}\z/, name)

  @spec invalid!(String.t()) :: no_return()
  defp invalid!(expected), do: Options.invalid!("ExAgent.new", :output, expected)
end
