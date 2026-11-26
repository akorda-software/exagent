defmodule ExAgent.Classifier.Result do
  @moduledoc stability: :candidate
  @moduledoc """
  One declared classification label, optional confidence in `0..1`, and
  qualified usage. Missing confidence is `nil`.

  **Stability — Candidate.**
  """

  @enforce_keys [:label, :usage]
  defstruct [:label, :confidence, :usage]

  @type t :: %__MODULE__{
          label: String.t(),
          confidence: number() | nil,
          usage: ExAgent.Message.Usage.t()
        }
end

defmodule ExAgent.Classifier.Error do
  @moduledoc stability: :candidate
  @moduledoc """
  A classification failure with a bounded reason and any qualified usage.

  **Stability — Candidate.**

  Classifier adapters can return `:refused`, `:invalid_response`,
  `:provider_rejected`, `:result_unconfirmed`, `:unsupported_model`,
  `:invalid_provider_options`, or `:unavailable`. The classifier can also
  fail input validation, deadline, quota, shared spend or execution-scope
  admission.
  `usage` is `nil` for a refusal to dispatch. A lost response carries
  an unknown usage report. No provider payload enters the error.
  """

  @enforce_keys [:reason]
  defstruct [:reason, :usage]

  @type t :: %__MODULE__{
          reason: atom() | tuple(),
          usage: ExAgent.Message.Usage.t() | nil
        }
end

defmodule ExAgent.Classifier.Identity do
  @moduledoc false
  # The execution ledger and Eval accept identities with the Model accessors.
  # Classifier dispatch uses its own behaviour.
  defstruct [:provider, :name, :quality]

  def model_name(identity), do: identity.name
  def system(identity), do: identity.provider
  def profile(identity), do: %ExAgent.ModelProfile{accounting_quality: identity.quality}
end
