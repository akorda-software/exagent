defmodule ExAgent.Continuation do
  @moduledoc """
  Administrative queries and host-authorized decisions for atomic records.

  Runtime pause/resume integration is separate. The host authorizes commands and
  owns templates, policies, credentials and effect dispatch. A Store receipt says
  a data transition committed, not that an external effect ran exactly once.

  Options for decisions, recovery, reconciliation, effect retries and history
  acknowledgements must be keyword lists with known, unique keys. Invalid lists
  are rejected before reading a record or calling the authorizer.
  """
  alias ExAgent.Store
  alias ExAgent.Continuation.{ApprovalRequest, ModelRecovery, Record}

  @stored_statuses [:pending, :uncertain, :completed, :failed, :denied, :expired, :cancelled]
  @run_statuses @stored_statuses ++ [:claimed, :executing, :ready, :approved]

  @actor_options [:actor, :authorize]
  @binding_options [:record_id, :revision, :operation_id | @actor_options]
  @decision_options [:approval_id, :payload_hash | @binding_options]
  @administrative_options %{
    recover: @binding_options,
    reconcile: @binding_options,
    reconcile_model: [:agent, :continuation | @binding_options],
    retry_effect: [:idempotency_key, :accept_duplicate_risk | @binding_options],
    acknowledge_history: [:evidence_hash, :allow_evidence_deletion | @binding_options]
  }

  @doc """
  Read one page of agent runs in a trusted scoped Store. Each entry contains
  the logical `:id`, current `:status` (as in `get/2`), `:revision`,
  `:updated_at` (UTC milliseconds) and the count of `:pending_approvals`.

  The `:executing` filter finds claimed records with an admitted intent or
  callback whose outcome is unconfirmed. That status can outlive the worker.

  Pass a map with optional `:status`, `:limit` (1–100, default 50) and
  `:after` (the previous page's cursor). The limit bounds physical rows
  examined. Even an empty page can have a next cursor. Keep the complete Store
  cursor on the server and pass it back unchanged. Its size is adapter-defined.
  Pages reflect successive reads, not a consistent snapshot.

  Authorize the operator for the namespace before listing. Use
  `pending_approvals/2` for a fresh review request on the selected run.
  """
  def list_runs(store, query \\ %{})

  def list_runs(%Store.Scope{} = store, query) when is_map(query) do
    {wanted, scan} = Map.pop(query, :status)

    with true <- is_nil(wanted) or wanted in @run_statuses,
         {:ok, page} <- Store.scan_records(store, scan) do
      runs =
        for %{"key" => [_, "agent", id]} = record <- page.records,
            state = status(record),
            is_nil(wanted) or state == wanted do
          %{
            id: id,
            status: state,
            revision: record["revision"],
            updated_at: record["updated_at"],
            pending_approvals:
              if(state == :pending,
                do: ExAgent.Continuation.Approval.pending_count(record["execution"]["progress"]),
                else: 0
              )
          }
        end

      {:ok, %{runs: runs, cursor: page.cursor}}
    else
      false -> {:error, :invalid_scan}
      error -> error
    end
  end

  def list_runs(_, _), do: {:error, :invalid_scan}

  @doc """
  List undecided tool requests in approval-ID order. Returns an empty list for
  an existing execution outside the pending state. Refresh after each decision
  when reviewing several tools because their shared record revision changes.
  """
  def pending_approvals(store, id) do
    with {:ok, record} <- Store.load_record(store, :agent, id) do
      requests =
        for {key, approval} <-
              Enum.sort(get_in(record, ["execution", "progress", "approvals"]) || %{}),
            record["execution"]["state"] == "pending",
            is_nil(approval["decision"]) do
          %ApprovalRequest{
            id: id,
            namespace: store.namespace,
            record_id: record["record_id"],
            revision: record["revision"],
            approval_id: key,
            payload_hash: approval["payload_hash"],
            operation_id: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false),
            tool_name: approval["tool_name"],
            args: approval["args"]
          }
        end

      {:ok, requests}
    end
  end

  @doc """
  Read one agent continuation from the trusted scoped Store, independently of its
  former runtime process. Returns data only, including the current record/revision.
  A claimed record is reported as `:executing` when an admitted intent or
  callback has an unconfirmed outcome. It can retain that status after the
  worker exits and until recovery.
  Agent runs expose retry bindings only in `:uncertain`. A model retry also
  needs the saved request data. While a run is `:executing`, inspect the
  effect intents in the record. Read fresh bindings after recovering the
  expired claim. Authorization, expiry and capacity are checked separately.
  For Composition and Flow records, `:retryable_effects` is empty because those
  executions have no administrative effect retry.
  This query never authorizes execution or resolves executable configuration.
  """
  def get(store, id) do
    with {:ok, record} <- Store.load_record(store, :agent, id) do
      {:ok,
       %{
         status: status(record),
         record: record,
         retryable_effects: ExAgent.Continuation.Retry.bindings(record),
         historical_uncertainty: ExAgent.Continuation.Retry.summary(record["execution"])
       }}
    end
  end

  @doc """
  Persist an `:approve`, `:deny`, `:cancel` or `:expire` decision without executing IO
  on behalf of the agent. Deny terminates the pending execution, retaining effects.
  Malformed option lists and unknown or duplicate keys return `{:error, :invalid_decision}`.

  With a request from `pending_approvals/2`, pass `:approve` or `:deny` and
  just `:actor` and `:authorize`. Success includes the current `:status` and a
  `:continuation` reference if this decision made the current revision ready
  to resume (otherwise nil). Replaying an earlier decision after the record
  advanced never produces a reference to the later revision.

  With a logical ID, required options are `:record_id`, `:revision`, `:operation_id`, `:actor` and
  `:authorize`. Approve/deny also require `:approval_id` and `:payload_hash`.
  The trusted `authorize.(actor, decision, target)` must return `{:ok, actor_id}`;
  all other returns and exceptions deny. Only that bounded string actor ID is
  persisted, never the actor context or callback. Target contains the current
  data record and exact requested binding; applications enforce tenant/business
  authorization here, not through model text.

  Reuse all binding options and operation ID to retry a lost ACK. A receipt proves
  the earlier transition committed, not permission for new model/tool effects.
  Opposite decisions and changed bindings cannot reuse an operation ID.
  """
  def decide(
        %Store.Scope{namespace: ns} = store,
        %ApprovalRequest{namespace: ns} = request,
        decision,
        opts
      )
      when decision in [:approve, :deny] and is_list(opts) do
    with true <- options?(opts, @actor_options),
         binding =
           Map.take(request, [:record_id, :revision, :operation_id, :approval_id, :payload_hash]),
         {:ok, reply} <-
           decide_record(store, request.id, decision, Map.to_list(binding) ++ opts, request) do
      state = status(reply.record)

      reference =
        if state == :approved and reply.receipt["revision"] == reply.record["revision"],
          do: Record.runtime_reference(reply.record, request.id)

      {:ok, %{status: state, continuation: reference, replayed: reply.replayed}}
    else
      false -> {:error, :invalid_decision}
      error -> error
    end
  end

  def decide(_, %ApprovalRequest{}, _, _), do: {:error, :invalid_decision}

  def decide(store, id, decision, opts) when is_list(opts),
    do: decide_record(store, id, decision, opts, nil)

  def decide(_, _, _, _), do: {:error, :invalid_decision}

  defp decide_record(store, id, decision, opts, request) do
    with true <- options?(opts, @decision_options),
         {:ok, operation, payload} <- decision_payload(decision, opts),
         true <- Record.text?(opts[:record_id]) and Record.text?(opts[:operation_id]),
         true <- Record.positive?(opts[:revision]) and Keyword.has_key?(opts, :actor),
         {:ok, record} <- Store.load_record(store, :agent, id),
         :ok <- verify_presentation(record, request),
         {:ok, actor_id} <-
           authorize(opts, decision, %{
             record: record,
             record_id: opts[:record_id],
             revision: opts[:revision],
             operation_id: opts[:operation_id],
             payload: payload
           }) do
      command = %{
        "record_id" => opts[:record_id],
        "operation_id" => opts[:operation_id],
        "operation" => operation,
        "actor_id" => actor_id,
        "payload" => payload
      }

      Store.transition(store, :agent, id, opts[:revision], command)
    else
      false -> {:error, :invalid_decision}
      {:error, _} = error -> error
    end
  end

  # Once the frame advances, the Store binds an exact replay to its receipt.
  defp verify_presentation(
         %{"revision" => revision} = record,
         %ApprovalRequest{revision: revision} = request
       ) do
    case get_in(record, ["execution", "progress", "approvals", request.approval_id]) do
      %{"tool_name" => name, "args" => args}
      when name === request.tool_name and args === request.args ->
        :ok

      _ ->
        {:error, :invalid_decision}
    end
  end

  defp verify_presentation(_record, _request), do: :ok

  @doc """
  Retry only the exact data transition from a failed runtime checkpoint. Store
  configuration is supplied separately and never appears in the data-only token.
  A committed/replayed claim or effect-intent receipt does not authorize dispatch;
  inspect/recover the current record explicitly before requesting a new resume.
  """
  def retry_checkpoint(store, token) do
    with true <- Record.exact?(token, ~w(token_version namespace id expected_revision command)),
         true <- token["token_version"] == 1 and token["namespace"] == store.namespace,
         true <- ExAgent.Retention.bytes(token) <= Record.max_bytes(),
         expected =
           if(token["expected_revision"] == "absent",
             do: :absent,
             else: token["expected_revision"]
           ),
         true <- expected == :absent or Record.positive?(expected) do
      Store.transition(store, :agent, token["id"], expected, token["command"])
    else
      _ -> {:error, :invalid_checkpoint_token}
    end
  rescue
    _ -> {:error, :invalid_checkpoint_token}
  end

  @doc "Revoke an expired claim; unresolved effect intents become uncertain, never automatic retries."
  def recover(store, id, opts),
    do: administrative(store, id, :recover, opts, fn _ -> {:ok, %{}} end)

  @doc """
  Reconcile one uncertain tool effect using a host-confirmed outcome. The host must
  obtain the real external result (or prove non-execution); this API performs no
  external IO and does not roll back or retry the tool. Model recovery requires its
  explicit model-state/frame evidence and is not inferred from a tool outcome.
  Options use the same lifetime/revision/operation/actor/authorize binding as decide.

  Pass exactly `%{"status" => status, "data" => value}` with a JSON-portable
  value and a status of `"succeeded"`, `"tool_error"`, `"validation_error"`,
  `"denied"`, `"failed"` or `"not_executed"`. `"tool_error"` confirms a domain
  failure the model sees, like a tool's `{:tool_error, message}`. Success returns
  `{:ok, %{record: record, receipt: receipt, replayed: boolean}}`. The record
  contains the current state and revision. Errors return `{:error, reason}`.
  """
  def reconcile(store, id, effect_id, outcome, opts) do
    administrative(store, id, :reconcile, opts, fn record ->
      effect = record["execution"]["effects"][effect_id]

      with %{"intent" => %{"kind" => "tool", "call_id" => call_id, "payload" => intent}} <- effect,
           false <- ExAgent.Continuation.Retry.retired?(record["execution"], effect_id),
           true <- Record.outcome?(outcome) and outcome["status"] != "unknown",
           {:ok, value} <- ExAgent.Tool.JSON.normalize(outcome["data"]),
           status when not is_nil(status) <-
             Enum.find(
               [:succeeded, :tool_error, :validation_error, :denied, :failed, :not_executed],
               &(Atom.to_string(&1) == outcome["status"])
             ) do
        part = %ExAgent.Message.Part.ToolReturn{
          tool_name: intent["tool_name"],
          tool_call_id: call_id,
          status: status,
          content: value
        }

        progress = record["execution"]["progress"]
        runtime = progress["runtime"]
        run_id = Map.get(intent, "run_id", runtime["run_id"])

        frame =
          ExAgent.Continuation.Frame.put_node(
            runtime,
            run_id,
            ExAgent.Continuation.Frame.put_outcome(
              ExAgent.Continuation.Frame.node(runtime, run_id),
              part
            )
          )

        {:ok, stored_outcome} = ExAgent.Continuation.Outcome.new(part, "final")

        {:ok,
         %{
           "effect_id" => effect_id,
           "outcome" => stored_outcome,
           "snapshot" => record["snapshot"],
           "progress" => Map.put(progress, "runtime", frame)
         }}
      else
        _ -> {:error, :invalid_reconciliation}
      end
    end)
  end

  defp administrative(store, id, operation, opts, payload, validate \\ fn _, _ -> :ok end) do
    with true <- options?(opts, Map.fetch!(@administrative_options, operation)),
         true <- Record.text?(opts[:record_id]) and Record.text?(opts[:operation_id]),
         true <- Record.positive?(opts[:revision]) and Keyword.has_key?(opts, :actor),
         {:ok, record} <- Store.load_record(store, :agent, id),
         {:ok, payload} <- payload.(record),
         {:ok, actor_id} <-
           authorize(opts, operation, %{
             record: record,
             record_id: opts[:record_id],
             revision: opts[:revision],
             operation_id: opts[:operation_id],
             payload: payload
           }),
         :ok <- validate.(record, payload) do
      Store.transition(store, :agent, id, opts[:revision], %{
        "record_id" => opts[:record_id],
        "operation_id" => opts[:operation_id],
        "operation" => Atom.to_string(operation),
        "actor_id" => actor_id,
        "payload" => payload
      })
    else
      false -> {:error, :invalid_decision}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, :invalid_reconciliation}
  end

  @doc """
  Reconcile an uncertain Model request with host-confirmed effective (post-hook)
  response and portable model data. Evidence is `%{response: response,
  model_data: data}`; optional `:accounting` supplies already-qualified Usage maps
  for the exact ancestor IDs. Existing confirmed accounting is never repriced.

  Every tool call in the response must already have a distinct UTF-8 ID of
  1 to 512 bytes. Invalid IDs return `{:error, :invalid_model_reconciliation}`
  before the record is updated.
  The response must meet the same JSON portability checks as a new model checkpoint.
  Once an effect retry is authorized, its original effect ID returns
  `{:error, :invalid_model_reconciliation}`. Use the active attempt's effect ID
  when reconciling its response.

  In addition to the administrative actor/revision/authorize options, pass the
  trusted target `:agent` and its `:continuation` references/model codec. For a
  child this is that child's host definition, not code selected from stored data.
  Malformed option lists and unknown or duplicate keys return
  `{:error, :invalid_model_reconciliation}`.
  The authorizer receives a portable proposal after its data checks and before
  the codec, Model's no-IO resume preflight, and output profile checks. An
  authorized proposal can still fail validation. The Store receipt confirms
  the write.
  No Model request or after-model hook is executed by this operation.
  """
  def reconcile_model(store, id, effect_id, evidence, opts) when is_list(opts) do
    with true <- options?(opts, @administrative_options.reconcile_model),
         config when is_map(config) <- opts[:continuation] do
      config = config |> Map.put(:store, store) |> Map.put(:id, id)
      opts = Keyword.put(opts, :continuation, config)

      administrative(
        store,
        id,
        :reconcile_model,
        opts,
        &ModelRecovery.payload(&1, effect_id, evidence),
        &ModelRecovery.validate(&1, &2, opts)
      )
    else
      _ -> {:error, :invalid_model_reconciliation}
    end
  end

  def reconcile_model(_, _, _, _, _), do: {:error, :invalid_model_reconciliation}

  @doc """
  Explicitly accept the risk of duplicating one uncertain effect and authorize a
  new linked attempt. Pass a binding returned in `get/2`'s `:retryable_effects` and
  the usual operation/actor/authorize options, plus `accept_duplicate_risk: true`
  and a nonsecret visible-ASCII `:idempotency_key` (at most512 bytes).
  The binding supplies the record ID and revision even if both keys are present
  in a shared option list. Malformed or ambiguous options return
  `{:error, :invalid_effect_retry}`.

  This only records the decision; resume still needs a new claim and intent ACK.
  The original intent/outcome stays literally uncertain in historical evidence.
  A key's delivery to the tool context or Model callback/provider is not a claim
  that the external service deduplicates it, especially if the first call had no
  key. Context-free tools and unsupported Model transports reject retry before IO.
  """
  def retry_effect(store, id, binding, opts) when is_map(binding) and is_list(opts) do
    with true <- options?(opts, @administrative_options.retry_effect),
         {:ok, data} <- ExAgent.Tool.JSON.normalize(binding) do
      opts =
        opts
        |> Keyword.put(:record_id, data["record_id"])
        |> Keyword.put(:revision, data["revision"])

      administrative(store, id, :retry_effect, opts, fn record ->
        ExAgent.Continuation.Retry.command_payload(
          record,
          data,
          opts[:idempotency_key],
          opts[:operation_id],
          opts[:accept_duplicate_risk]
        )
      end)
    else
      false -> {:error, :invalid_effect_retry}
      {:error, _} = error -> error
    end
  end

  def retry_effect(_, _, _, _), do: {:error, :invalid_effect_retry}

  @doc """
  Explicitly allow later deletion/replacement of an exact terminal run's retained
  historical uncertainty. Requires administrative bindings/authorization, the
  `:evidence_hash` from `get/2` and `allow_evidence_deletion: true`. This is not an
  assertion that the old external effect was reconciled and does not delete data.
  Without it, start/prune cannot silently discard evidence retired by a retry.
  """
  def acknowledge_history(store, id, opts) do
    administrative(store, id, :acknowledge_history, opts, fn _ ->
      {:ok,
       %{
         "evidence_hash" => opts[:evidence_hash],
         "allow_evidence_deletion" => opts[:allow_evidence_deletion]
       }}
    end)
  end

  defp options?(opts, allowed),
    do: Keyword.keyword?(opts) and match?({:ok, _}, Keyword.validate(opts, allowed))

  defp decision_payload(decision, opts) when decision in [:approve, :deny] do
    if Record.text?(opts[:approval_id]) and Record.text?(opts[:payload_hash]) do
      {:ok, "decide",
       %{
         "approval_id" => opts[:approval_id],
         "payload_hash" => opts[:payload_hash],
         "decision" => Atom.to_string(decision)
       }}
    else
      {:error, :invalid_decision}
    end
  end

  defp decision_payload(decision, _) when decision in [:cancel, :expire],
    do: {:ok, Atom.to_string(decision), %{}}

  defp decision_payload(_, _), do: {:error, :invalid_decision}

  defp authorize(opts, decision, target) do
    case opts[:authorize] do
      fun when is_function(fun, 3) ->
        case fun.(opts[:actor], decision, target) do
          {:ok, actor_id} ->
            if Record.text?(actor_id), do: {:ok, actor_id}, else: {:error, :unauthorized}

          _ ->
            {:error, :unauthorized}
        end

      _ ->
        {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unauthorized}
  catch
    _, _ -> {:error, :unauthorized}
  end

  defp status(%{"execution" => %{"state" => "claimed"} = execution}) do
    if Record.unresolved?(execution), do: :executing, else: :claimed
  end

  defp status(%{"execution" => %{"state" => "ready", "progress" => progress}}),
    do: if(Map.has_key?(progress, "approvals"), do: :approved, else: :ready)

  defp status(%{"execution" => %{"state" => state}}),
    do:
      Enum.find(
        @stored_statuses,
        &(Atom.to_string(&1) == state)
      )

  @doc """
  Delete eligible terminal records from one bounded page in the trusted namespace.
  Returns deleted and retained/conflicted identities plus the next scan cursor.
  Active/uncertain records are never deleted. Stop admissions and writers before
  using this for namespace removal; this is not a namespace-wide atomic operation.
  `before` is an exclusive UTC-millisecond retention cutoff. Actor is host supplied.
  Each delete uses an operation ID that is free in the scanned revision.

  If queue delivery starts a run when its ID is absent, keep its terminal record
  through the last possible redelivery or manual retry. To prune earlier, first
  retire the queue reference durably and drain deliveries already admitted.
  """
  def prune_page(store, before, actor_id, query \\ %{}) do
    with true <-
           ExAgent.Continuation.Record.timestamp?(before) and
             ExAgent.Continuation.Record.text?(actor_id),
         {:ok, page} <- Store.scan_records(store, query) do
      results =
        Enum.map(page.records, fn record ->
          [_, "agent", id] = record["key"]

          command = %{
            "record_id" => record["record_id"],
            "operation" => "delete",
            "operation_id" => prune_operation_id(record),
            "actor_id" => actor_id,
            "payload" => %{"before" => before}
          }

          {record["key"], Store.transition(store, :agent, id, record["revision"], command)}
        end)

      {:ok, %{results: results, cursor: page.cursor}}
    else
      false -> {:error, :invalid_retention}
      {:error, _} = error -> error
    end
  end

  defp prune_operation_id(%{"receipts" => receipts, "revision" => revision}) do
    Enum.find_value(revision..(revision + map_size(receipts)), fn n ->
      id = "delete-#{n}"
      unless Map.has_key?(receipts, id), do: id
    end)
  end
end
