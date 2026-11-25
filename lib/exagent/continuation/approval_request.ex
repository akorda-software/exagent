defmodule ExAgent.Continuation.ApprovalRequest do
  @moduledoc """
  A pending tool decision read from a trusted scoped Store by
  `ExAgent.Continuation.pending/2`.

  Present `:tool_name` and `:args` only to an authorized reviewer. Keep the
  request server-side and pass that same value to `ExAgent.Continuation.decide/4`
  when submitting or retrying a decision. Its identity is not an authorization.

  `:run_id` and `:call_id` identify the call inside the run, `:definition` is
  the `%{"id", "version"}` reference of the agent that requested it and
  `:decisions` lists what this request accepts: `:approve`, `:edit` (approve
  with replacement arguments) and `:deny`. In Composition and Flow a Plan
  checklist offers edits when the node has no tool-input guardrail. Other
  structural calls accept `[:approve, :deny]`.

  Ordinary inspection omits `:args`. An authorized review interface can read
  them through `request.args`. Run histories and stored records can also
  contain the original arguments.
  """
  @derive {Inspect, except: [:args]}
  @enforce_keys [
    :id,
    :namespace,
    :record_id,
    :revision,
    :approval_id,
    :payload_hash,
    :operation_id,
    :run_id,
    :call_id,
    :tool_name,
    :args,
    :definition,
    :decisions
  ]
  defstruct @enforce_keys ++ [:expires_at]

  @type decision_kind :: :approve | :edit | :deny
  @type t :: %__MODULE__{
          id: String.t(),
          namespace: String.t(),
          record_id: String.t(),
          revision: pos_integer(),
          expires_at: integer() | nil,
          approval_id: String.t(),
          payload_hash: String.t(),
          operation_id: String.t(),
          run_id: String.t(),
          call_id: String.t(),
          tool_name: String.t(),
          args: map(),
          definition: %{String.t() => String.t()},
          decisions: [decision_kind()]
        }
end
