defmodule ExAgent.Eval.Suite do
  @moduledoc stability: :stable
  @moduledoc """
  Callbacks for a named suite discovered by mix exagent.eval.

  The suite provides its name, target, fixture directory and run options.

  **Stability — Stable.**
  """
  @callback target(keyword()) :: ExAgent.t() | function()
  @callback cases() :: [ExAgent.Eval.Case.t()]
  @callback evaluators() :: [ExAgent.Eval.Evaluator.t()]
  @callback options() :: keyword()

  @doc stability: :candidate
  @doc "Supply human labels to host-owned evaluation tooling."
  @callback labels() :: map()

  @doc stability: :candidate
  @doc """
  Resolve a source identifier passed to the candidate `mix exagent.eval.capture` task.
  Resolve it within the host's authorized Store scope and return that run's
  diagnostic continuation read with capture options such as the case name,
  redactor and expected answer.
  """
  @callback capture(String.t()) ::
              {:ok, ExAgent.Continuation.run_details(), keyword()} | {:error, term()}
  @optional_callbacks options: 0, labels: 0, capture: 1

  @doc "Declare the suite with a required `:name` for `mix exagent.eval` discovery."
  defmacro __using__(opts) do
    quote do
      @behaviour ExAgent.Eval.Suite
      def __eval_suite__, do: unquote(Keyword.fetch!(opts, :name))
    end
  end
end
