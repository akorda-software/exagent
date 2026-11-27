defmodule ExAgent.Continuation.DeferredCall do
  @moduledoc stability: :stable,
             candidate_fields: [:call_ref, :wake_at, :delegation_path],
             candidate_variants: [:input, :timer]
  @moduledoc """
  An open deferred tool call read from a trusted scoped Store by
  `ExAgent.Continuation.pending/2`.

  **Stability — Stable.**

  A tool returned `{:defer, meta}` or `{:defer, meta, kind: kind}`: its work
  continues outside the run (`:external`) or it waits for a datum (`:input`)
  or a time (`:timer`). The input and timer variants are candidate.
  A timer carries the candidate field `:wake_at` in UTC milliseconds.
  Pass this value to `ExAgent.Continuation.supply_result/4` with the result.
  For a timer, supply it before the Store clock reaches that time.

  The candidate `:call_ref` correlates this invocation with tool events. `:call_id` is the
  provider ID and `:deferral_id` is the effect ID. `:meta` is the JSON
  object the tool returned for the host. `:deferred_hash` binds the supplied
  result to this deferral. `:args` are the arguments used at dispatch.
  Ordinary inspection omits `:args` and `:meta`.

  The candidate `:delegation_path` lists the edges from the root to the
  requesting run. `:definition` identifies the agent owning the tool.
  """
  @derive {Inspect, except: [:args, :meta]}
  @enforce_keys [
    :id,
    :namespace,
    :record_id,
    :revision,
    :operation_id,
    :deferral_id,
    :run_id,
    :call_id,
    :tool_name,
    :args,
    :kind,
    :meta,
    :deferred_hash,
    :definition
  ]
  defstruct @enforce_keys ++ [:expires_at, :call_ref, :wake_at, delegation_path: []]

  @type t :: %__MODULE__{
          id: String.t(),
          namespace: String.t(),
          record_id: String.t(),
          revision: pos_integer(),
          expires_at: integer() | nil,
          operation_id: String.t(),
          deferral_id: String.t(),
          run_id: String.t(),
          call_id: String.t(),
          call_ref: String.t() | nil,
          tool_name: String.t(),
          args: map(),
          delegation_path: ExAgent.Continuation.delegation_path(),
          kind: :external | :input | :timer,
          wake_at: non_neg_integer() | nil,
          meta: map(),
          deferred_hash: String.t(),
          definition: %{String.t() => String.t()}
        }
end
