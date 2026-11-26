defmodule ExAgent.Verdict do
  @moduledoc stability: :candidate
  @moduledoc """
  A policy decision shared by permissions, judges, classifier-backed guards
  and evaluators.

  **Stability — Candidate.**

  `:allow` and `:deny` are decisive. `:ask` leaves a decision to another
  reviewer. Failures remain errors on the surface that ran the review.
  Classifiers still return domain labels. Use `classified/2` to choose
  which labels pass a particular guard or evaluator.
  """

  alias ExAgent.Classifier.Result

  @type t :: :allow | :deny | :ask

  @doc "Interpret a classification with an explicit list of passing labels."
  @spec classified(Result.t(), [String.t()]) :: :allow | :deny
  def classified(%Result{label: label}, passing),
    do: if(label in passing, do: :allow, else: :deny)

  @doc "Project a decision into a Guardrail check. Only an allow passes."
  @spec guardrail(t()) :: :ok | {:tripwire, nil}
  def guardrail(:allow), do: :ok
  def guardrail(action) when action in [:deny, :ask], do: {:tripwire, nil}

  @doc "Project a decision into an Eval score. An unresolved decision abstains."
  @spec score(t()) :: boolean() | :skip
  def score(:allow), do: true
  def score(:deny), do: false
  def score(:ask), do: :skip

  @doc false
  def from_review_label(word) when word in ["PASS", "ALLOW", "allow"], do: :allow
  def from_review_label(word) when word in ["FAIL", "DENY", "deny"], do: :deny
  def from_review_label(word) when word in ["ASK", "ask"], do: :ask
end
