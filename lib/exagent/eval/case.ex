defmodule ExAgent.Eval.Case do
  @moduledoc "One evaluation case: a name, the input and what to expect."

  defstruct [:name, :input, :expected, metadata: %{}, run_opts: []]

  @type t :: %__MODULE__{
          name: String.t(),
          input: term(),
          expected: term(),
          metadata: map(),
          run_opts: keyword()
        }

  @doc """
  Build a case. Options: `:expected` (what evaluators compare against),
  `:metadata` (any map, for custom evaluators) and `:run_opts` (merged into the
  run options for this case, for example `deps:`). Unknown or duplicate
  options raise `ArgumentError`. An agent target takes an `ExAgent` prompt.
  A function target defines its own input type.
  """
  @spec new(String.t(), term(), keyword()) :: t()
  def new(name, input, opts \\ []) when is_binary(name) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "Eval.Case.new options must be a keyword list")

    case Keyword.validate(opts, [:expected, :metadata, :run_opts]) do
      {:ok, _} ->
        :ok

      {:error, keys} ->
        raise ArgumentError, "unknown or duplicate Eval.Case options: #{inspect(keys)}"
    end

    %__MODULE__{
      name: name,
      input: input,
      expected: Keyword.get(opts, :expected),
      metadata: Keyword.get(opts, :metadata, %{}),
      run_opts: Keyword.get(opts, :run_opts, [])
    }
    |> validate!()
  end

  @doc false
  def validate!(%__MODULE__{} = entry, position \\ 1) do
    unless is_binary(entry.name),
      do: raise(ArgumentError, "name of Eval case ##{position} must be a binary")

    unless Keyword.keyword?(entry.run_opts),
      do:
        raise(
          ArgumentError,
          "invalid run options for case #{inspect(entry.name)}: run_opts must be a keyword list"
        )

    unless is_map(entry.metadata),
      do: raise(ArgumentError, "metadata for case #{inspect(entry.name)} must be a map")

    entry
  end
end
