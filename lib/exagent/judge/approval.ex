defmodule ExAgent.Judge.Approval do
  @moduledoc stability: :candidate
  @moduledoc """
  Review and certify a persisted `:ask` decision.

  **Stability — Candidate.**

  The host reads an approval request from `ExAgent.Continuation.pending/2`
  and gives it to `review/3`. Pass the resulting review to `commit/3`, then
  use the returned continuation reference on the ordinary resume path. Review
  does the inference. Commit uses the existing C7 approval CAS and can be
  retried with the same review after a lost acknowledgement.

  The host authorizes disclosure of the stored call to the reviewer with
  `:review`, and authorizes `:approve` or `:deny` when committing. Both
  calls must return the same reviewer actor ID. An abstention or unavailable
  review leaves the approval pending. A review whose inference outcome was lost
  also remains pending for explicit resolution. Resuming the run consumes the
  recorded decision even if the reviewer is now offline.
  """

  alias ExAgent.{CallTimeout, Continuation, Guardrail, Judge, Options, Store, Verdict}
  alias ExAgent.Continuation.{ApprovalRequest, Record}
  alias ExAgent.Message.Part.ToolCall

  @derive {Inspect, except: [:request]}
  @enforce_keys [:request, :actor_id, :version, :kind, :action, :label, :confidence, :usage]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{}
  @type evidence :: %{
          actor_id: String.t(),
          version: String.t(),
          kind: :classifier | :judge,
          action: :allow | :deny,
          label: String.t(),
          confidence: number() | nil
        }

  @authority [:actor, :authorize]
  @actor_prefix "exagent.judge.v1:"

  @doc """
  Obtain a decisive review for the exact stored request.

  Supply the approval policy options of `ExAgent.Judge.approver/1`, excluding
  `:escalate`. Also supply `:actor`, `:authorize` and a `:version` for the
  reviewer policy. Versions and reviewer actor IDs are 1–64 ASCII letters,
  digits, underscores, hyphens or dots. Bump the version when the reviewer
  policy changes.

  The reviewer uses its own usage and timeout. The paused run's Store clock
  also caps the review by its expiry and deadline. `{:error, :review_abstained}`
  asks the host to decide through its usual approval inbox. An inference error
  is returned as `{:error, {:review_failed, reason}}`.
  """
  @spec review(Store.scoped(), ApprovalRequest.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def review(%Store.Scope{} = store, %ApprovalRequest{} = request, opts) do
    label = "Judge.Approval.review"
    keys = @authority ++ [:version | Judge.approval_option_keys()]
    opts = options!(opts, label, keys, [:version | @authority])
    Options.check!(Guardrail.identifier?(opts[:version]), label, :version, "a policy identifier")
    reviewer = Judge.approval_reviewer!(opts, label)

    with {:ok, record, approval} <- lookup(store, request),
         :ok <- pending(record["execution"], approval),
         {:ok, deadline} <- deadline(store, record["execution"]),
         {:ok, actor_id} <-
           authorize(opts, :review, target(record, request, approval, opts[:version])),
         {:ok, decision} <- review_call(reviewer, approval, deadline) do
      {:ok,
       struct!(
         __MODULE__,
         Map.merge(decision, %{request: request, actor_id: actor_id, version: opts[:version]})
       )}
    end
  end

  @doc """
  Commit the review using the original request's operation ID.

  Supply `:actor`, `:authorize` and optionally `:diagnostics`, as for
  `ExAgent.Continuation.decide/4`. The authorizer's target includes
  `:review` with the bounded evidence. A denial uses the ordinary fixed
  tool denial message. Reviewer explanations and usage stay outside the
  decision record. `usage/1` returns the measured usage to the host.
  """
  @spec commit(Store.scoped(), t(), keyword()) ::
          {:ok, Continuation.admin_reply()} | {:error, term()}
  def commit(%Store.Scope{} = store, %__MODULE__{} = review, opts) do
    opts = options!(opts, "Judge.Approval.commit", [:diagnostics | @authority], @authority)
    evidence = summary(review)

    authorize_review = fn actor, operation, target ->
      with {:ok, actor_id} <-
             opts[:authorize].(actor, operation, Map.put(target, :review, evidence)),
           true <- actor_id === review.actor_id do
        {:ok, encode_actor(evidence)}
      else
        _ -> :deny
      end
    end

    Continuation.decide(
      store,
      review.request,
      decision(review.action),
      Keyword.put(opts, :authorize, authorize_review)
    )
  end

  @doc """
  Read the actor and bounded verdict evidence from a confirmed automatic
  decision in the trusted scoped Store. Returns `{:error, :no_review_evidence}`
  for a pending or manual decision.
  """
  @spec evidence(Store.scoped(), ApprovalRequest.t()) :: {:ok, evidence()} | {:error, term()}
  def evidence(%Store.Scope{} = store, %ApprovalRequest{} = request) do
    with {:ok, _, approval} <- lookup(store, request) do
      case approval["decision"] do
        %{"actor_id" => @actor_prefix <> data, "action" => action} -> decode_actor(data, action)
        _ -> {:error, :no_review_evidence}
      end
    end
  end

  @doc "The review's qualified usage, separate from the paused run's accounting."
  @spec usage(t()) :: ExAgent.Message.Usage.t()
  def usage(%__MODULE__{usage: usage}), do: usage

  defp options!(opts, label, keys, required) do
    opts = Options.validate!(opts, label, keys, required)
    Options.check!(is_function(opts[:authorize], 3), label, :authorize, "an arity-three function")
    opts
  end

  defp lookup(store, %{namespace: namespace} = request) when namespace === store.namespace do
    with {:ok, record} <- Store.load_record(store, :agent, request.id) do
      approval = get_in(record, ["execution", "progress", "approvals", request.approval_id])

      cond do
        record["record_id"] !== request.record_id -> {:error, :record_mismatch}
        matches?(approval, request) -> {:ok, record, approval}
        true -> {:error, :stale_request}
      end
    end
  end

  defp lookup(_, _), do: {:error, :stale_request}

  defp matches?(approval, request) do
    is_map(approval) and approval["payload_hash"] === request.payload_hash and
      approval["tool_name"] === request.tool_name and approval["args"] === request.args and
      approval["call_id"] === request.call_id and approval["run_id"] === request.run_id and
      approval["definition"] === request.definition and Record.text?(request.operation_id)
  end

  defp pending(_, %{"decision" => %{}}), do: {:error, :decision_conflict}
  defp pending(%{"state" => "pending"}, _), do: :ok
  defp pending(_, _), do: {:error, :invalid_transition}

  defp deadline(store, execution) do
    case min(execution["expires_at"] || :infinity, execution["deadline_at"] || :infinity) do
      :infinity ->
        {:ok, :infinity}

      expires ->
        with {:ok, now} <- Store.recovery_clock(store) do
          if expires > now,
            do: {:ok, CallTimeout.deadline(expires - now)},
            else: {:error, :expired}
        end
    end
  end

  defp target(record, request, approval, version) do
    %{
      id: request.id,
      record_id: record["record_id"],
      revision: record["revision"],
      operation_id: request.operation_id,
      run_id: approval["run_id"],
      call_id: approval["call_id"],
      tool_name: approval["tool_name"],
      definition: approval["definition"],
      policy: approval["policy"],
      original_args: approval["args"],
      args: approval["args"],
      review: %{version: version},
      record: record
    }
  end

  defp authorize(opts, operation, target) do
    with {:ok, id} <- opts[:authorize].(opts[:actor], operation, target),
         true <- Guardrail.identifier?(id) do
      {:ok, id}
    else
      _ -> {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unauthorized}
  catch
    _, _ -> {:error, :unauthorized}
  end

  defp review_call(reviewer, approval, deadline) do
    call = %ToolCall{
      tool_name: approval["tool_name"],
      tool_call_id: approval["call_id"],
      args: approval["args"]
    }

    case Judge.review_call(reviewer, call, deadline) do
      {:ok, %{action: :ask}} -> {:error, :review_abstained}
      {:ok, _} = result -> result
      {:error, reason} -> {:error, {:review_failed, reason}}
    end
  end

  # A versioned actor identifier fits the existing decision and receipt.
  # The C7 operation binds this identifier to the approval's payload hash.
  defp summary(review),
    do: Map.take(review, [:actor_id, :version, :kind, :action, :label, :confidence])

  defp encode_actor(evidence) do
    fields = [
      evidence.actor_id,
      evidence.version,
      evidence.kind,
      evidence.label,
      evidence.confidence
    ]

    @actor_prefix <> Base.url_encode64(Jason.encode!(fields), padding: false)
  end

  defp decode_actor(data, stored_action) do
    with {:ok, json} <- Base.url_decode64(data, padding: false),
         {:ok, [actor, version, kind, label, confidence]} <- Jason.decode(json),
         true <- Guardrail.identifier?(actor) and Guardrail.identifier?(version),
         true <- kind in ["judge", "classifier"] and label in ["allow", "deny"],
         true <-
           is_nil(confidence) or (is_number(confidence) and confidence >= 0 and confidence <= 1),
         true <- kind == "classifier" or is_nil(confidence),
         action = Verdict.from_review_label(label),
         true <- Atom.to_string(decision(action)) === stored_action do
      {:ok,
       %{
         actor_id: actor,
         version: version,
         kind: kind(kind),
         action: action,
         label: label,
         confidence: confidence
       }}
    else
      _ -> {:error, :no_review_evidence}
    end
  end

  defp kind("classifier"), do: :classifier
  defp kind("judge"), do: :judge
  defp decision(:allow), do: :approve
  defp decision(:deny), do: :deny
end
