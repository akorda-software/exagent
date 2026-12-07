defmodule ExAgent.Tool.Receipt do
  @moduledoc stability: :candidate
  @moduledoc """
  Outcome struct returned by model-free `ExAgent.Tool.execute/3`,
  `ExAgent.Tool.execute_many/2`, and `ExAgent.Tool.chain/3`.

  **Stability — Candidate.**

      {:ok, %ExAgent.Tool.Receipt{status: :succeeded, content: content}} =
        ExAgent.Tool.execute(tool, %{"id" => "order-17"})

  `duration_ms` covers admission and all attempts. `content` comes from the
  tool's retained return. `usage` is `nil` unless a tool reported usage.
  `reason` carries a host-side failure when available. When retention omits a
  payload, `payload_omitted` describes the limit while `status` still describes
  the effect. `attempts` counts volatile runs opened. See
  [Compose tools without a model](tools-and-output.md#compose-tools-without-a-model).
  """
  @enforce_keys [:status]
  defstruct [:status, :content, :usage, :reason, :payload_omitted, duration_ms: 0, attempts: 0]

  @type status ::
          :succeeded | :tool_error | :validation_error | :failed | :unknown | :not_executed
  @type t :: %__MODULE__{
          status: status(),
          content: term(),
          usage: ExAgent.Message.Usage.t() | nil,
          reason: term(),
          payload_omitted: map() | nil,
          duration_ms: non_neg_integer(),
          attempts: non_neg_integer()
        }
end
