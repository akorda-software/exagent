defmodule ExAgent.Eval.Case do
  @moduledoc stability: :candidate
  @moduledoc """
  One evaluation case: a name, the input and what to expect.

  **Stability — Candidate.**
  """

  defstruct [:name, :input, :expected, :version, metadata: %{}, run_opts: []]

  @type t :: %__MODULE__{
          name: String.t(),
          input: term(),
          expected: term(),
          version: String.t() | nil,
          metadata: map(),
          run_opts: keyword()
        }

  @doc """
  Build a case. Options: `:expected` (what evaluators compare against),
  `:metadata` (any map, for custom evaluators) and `:run_opts` (merged into the
  run options for this case, for example `deps:`). Unknown or duplicate
  options raise `ArgumentError`. An agent target takes an `ExAgent` prompt.
  Pass an `ExAgent.Eval.Scenario` for a scripted conversation.
  A function target defines its own input type.

  Supply a non-secret `:version` when case data or configuration contains
  opaque values such as callbacks or process references. Change the version
  whenever those values' behavior changes. Without it, the case can still run
  and score, but its provenance is incomplete for baseline comparisons.
  """
  @spec new(String.t(), term(), keyword()) :: t()
  def new(name, input, opts \\ []) when is_binary(name) do
    ExAgent.Options.validate!(opts, "Eval.Case", [:expected, :metadata, :run_opts, :version])

    %__MODULE__{
      name: name,
      input: input,
      expected: Keyword.get(opts, :expected),
      version: Keyword.get(opts, :version),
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

    ExAgent.Options.check!(
      is_nil(entry.version) or ExAgent.Continuation.Record.text?(entry.version),
      "Eval.Case",
      :version,
      "nil or a bounded identifier"
    )

    entry
  end
end
