defmodule ExAgent.Eval.Suite do
  @moduledoc stability: :candidate
  @moduledoc """
  Callbacks for a named suite discovered by mix exagent.eval.

  To enable `mix exagent.eval.capture`, implement `c:capture/1`. Its argument
  is the source identifier passed by the operator. Resolve it within the
  host's authorized Store scope and return that run's diagnostic continuation read
  plus capture options such as the case name, redactor and expected answer.
  The suite provides its name, target, fixture directory and run options.

  **Stability — Candidate.**
  """
  @callback target(keyword()) :: ExAgent.t() | function()
  @callback cases() :: [ExAgent.Eval.Case.t()]
  @callback evaluators() :: [ExAgent.Eval.Evaluator.t()]
  @callback options() :: keyword()
  @callback labels() :: map()
  @callback capture(String.t()) ::
              {:ok, ExAgent.Continuation.run_details(), keyword()} | {:error, term()}
  @optional_callbacks options: 0, labels: 0, capture: 1
  defmacro __using__(opts) do
    quote do
      @behaviour ExAgent.Eval.Suite
      def __eval_suite__, do: unquote(Keyword.fetch!(opts, :name))
    end
  end
end
