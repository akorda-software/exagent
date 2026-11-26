defmodule ExAgent.Eval.Suite do
  @moduledoc stability: :candidate
  @moduledoc """
  Callbacks for a named suite discovered by mix exagent.eval.

  **Stability — Candidate.**
  """
  @callback target(keyword()) :: ExAgent.t() | function()
  @callback cases() :: [ExAgent.Eval.Case.t()]
  @callback evaluators() :: [ExAgent.Eval.Evaluator.t()]
  @callback options() :: keyword()
  @callback labels() :: map()
  @optional_callbacks options: 0, labels: 0
  defmacro __using__(opts) do
    quote do
      @behaviour ExAgent.Eval.Suite
      def __eval_suite__, do: unquote(Keyword.fetch!(opts, :name))
    end
  end
end
