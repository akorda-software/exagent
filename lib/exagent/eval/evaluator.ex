defmodule ExAgent.Eval.Evaluator do
  @moduledoc stability: :candidate
  @moduledoc """
  A named scoring function; build one with `ExAgent.Eval.evaluator/3`.

  **Stability — Candidate.**
  """

  defstruct [:name, :fun, :model, :version, threshold: 1.0]

  @type t :: %__MODULE__{
          name: String.t(),
          fun: (ExAgent.Eval.outcome() -> ExAgent.Eval.score()),
          threshold: number(),
          version: String.t() | nil,
          model: ExAgent.Model.model() | nil
        }
end
