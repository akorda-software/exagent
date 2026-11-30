defmodule ExAgent.Optimize.Result do
  @moduledoc stability: :candidate
  @moduledoc """
  The selected agent, its evaluation evidence and the bounded search frontier.

  **Stability — Candidate.**

  `baseline_report` and `best_report` come from the selection split. That is
  the validation set when both candidates were evaluated on it. If the budget
  stops the baseline before validation, its training report is used.
  `frontier` is ordered by candidate ID, with ID zero for the baseline.
  `diff` contains the selected edits compared with the baseline. It is empty
  when the baseline wins.
  """

  alias ExAgent.Eval.Report
  alias ExAgent.Message.Usage

  @type parameter :: :instructions | {:tool, String.t()}
  @type edit :: %{param: parameter(), before: String.t() | nil, after: String.t() | nil}
  @type candidate :: %{
          id: non_neg_integer(),
          parent_id: non_neg_integer() | nil,
          edited_param: parameter() | nil,
          train_score: float(),
          validation_score: float() | nil,
          rationale: String.t() | nil,
          diff: [edit()]
        }
  @type stop_reason ::
          :max_iterations
          | :budget_exhausted
          | :unknown_cost
          | :perfect_score
          | :reflection_failed

  @enforce_keys [
    :best,
    :baseline_report,
    :best_report,
    :comparison,
    :frontier,
    :diff,
    :usage,
    :iterations,
    :stop_reason
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          best: ExAgent.t(),
          baseline_report: Report.t(),
          best_report: Report.t(),
          comparison: map(),
          frontier: [candidate()],
          diff: [edit()],
          usage: %{target: Usage.t(), reflection: Usage.t()},
          iterations: non_neg_integer(),
          stop_reason: stop_reason()
        }
end
