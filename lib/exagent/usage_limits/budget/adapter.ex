defmodule ExAgent.UsageLimits.Budget.Adapter do
  @moduledoc stability: :candidate
  @moduledoc """
  Transactional admission and settlement for a shared monetary account.

  **Stability — Candidate.**

  The handle selects the account. Each fresh attempt reserves an integer
  amount in microcents. A successful acknowledgement represents a committed
  reservation. Refuse duplicate IDs so a lost acknowledgement can never
  authorize a repeated dispatch. A denial's finite delay comes from the
  backend's clock. Use `:infinity` for a quote that can never fit and
  `:unknown` when renewal alone cannot be shown to free enough balance.
  Return `{:error, :spend_budget_policy_mismatch}` when the handle's policy
  differs from the account's active policy.

  The reservation stays charged when the attempt has no known terminal price.
  A partial price raises the hold to at least the known subtotal. A full price
  replaces the hold. `:unused` releases it only when the attempt never started.
  The adapter accepts retried reports idempotently. A conflict with a closed
  reservation leaves the applied amount intact. Receive only account handles,
  opaque identifiers and amounts from the runtime.
  """

  @type request :: %{id: String.t(), request_id: String.t(), amount: pos_integer()}
  @type settlement :: :unused | {:partial | :priced, non_neg_integer()}
  @type settlement_error ::
          ExAgent.UsageLimits.Budget.unavailable()
          | :result_unconfirmed
          | :budget_reservation_not_found
          | :budget_settlement_conflict

  @doc "Commits a fresh hold or reports that this attempt may not start."
  @callback reserve(handle :: term(), request(), timeout_ms :: pos_integer()) ::
              :ok
              | {:deny, pos_integer() | :infinity | :unknown}
              | {:error, ExAgent.UsageLimits.Budget.unavailable() | :spend_budget_policy_mismatch}

  @doc "Applies the evidence to an existing reservation within the relative IO budget."
  @callback settle(handle :: term(), String.t(), settlement(), timeout_ms :: pos_integer()) ::
              :ok | {:error, settlement_error()}
end
