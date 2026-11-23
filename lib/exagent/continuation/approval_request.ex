defmodule ExAgent.Continuation.ApprovalRequest do
  @moduledoc """
  A pending tool decision read from a trusted scoped Store.

  Present `:tool_name` and `:args` only to an authorized reviewer. Keep the
  request server-side and pass that same value to `ExAgent.Continuation.decide/4`
  when submitting or retrying a decision. Its identity is not an authorization.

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
    :tool_name,
    :args
  ]
  defstruct @enforce_keys
end
