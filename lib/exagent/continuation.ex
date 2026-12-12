defmodule ExAgent.Continuation do
  @moduledoc stability: :stable
  @moduledoc """
  Administrative queries and host-authorized decisions for atomic records.

  **Stability — Stable.**

  Runtime pause/resume integration is separate. The host authorizes commands and
  owns templates, policies, credentials and effect dispatch. A Store receipt
  confirms a data transition.

  Every mutation (`decide/4`, `supply_result/4`, `recover/3`, `reconcile/5`,
  `reconcile_tool/4`, `reconcile_model/5`, `retry_effect/4`, `adopt/4` and
  `acknowledge_history/3`) returns the
  same `t:admin_reply/0`. Options are keyword lists with known, unique keys; an
  unknown, duplicate or missing required key raises `ArgumentError` before the
  record is read or the authorizer runs. An invalid reviewer value (decision,
  arguments, message or result) returns `{:error, reason}`.

  The trusted `authorize.(actor, operation, target)` must return
  `{:ok, actor_id}`; every other return and every exception denies with
  `{:error, :unauthorized}`. `operation` is `:approve`, `:edit`, `:deny`,
  `:cancel`, `:expire`, `:supply_result`, `:recover`, `:reconcile`, `:reconcile_tool`,
  `:reconcile_model`, `:retry_effect`, `:adopt` or `:acknowledge_history`, so a policy can
  approve without authorizing edits. `target` is a map with `:id`, `:record_id`,
  `:revision`, `:operation_id`, `:run_id`, `:call_id`, `:tool_name`,
  `:definition`, `:policy`, `:leaf`, `:permission_rule`, `:original_args`, `:args`,
  `:message` and `:result`
  (nil when they do not apply). `:record` is the current record for
  diagnostics only; its fields are not a compatibility contract. Recovery
  operations also receive the exact data proposal as `:payload`. The
  `:leaf` of an effect comes from its saved node, and `:definition` and
  `:policy` without a leaf qualifier retain their existing scope. The candidate
  `:delegation_path` identifies a delegated Frame3 destination on the root
  record. The bounded string actor ID is the only part of the actor
  context that is persisted.
  """
  alias ExAgent.{Catalog, Handoff, Options, Retention, Store, Tool}
  alias ExAgent.Continuation.{ApprovalRequest, Approval, DeferredCall, Deferral, Frame}
  alias ExAgent.Continuation.Frame.Tree
  alias ExAgent.Continuation.{HandoffCatalog, HandoffJournal, ModelRecovery, Outcome}
  alias ExAgent.Continuation.{Record, Retry, ToolEvidence}
  alias ExAgent.Continuation.ToolRecovery
  alias ExAgent.Continuation.RunHeader
  alias ExAgent.MCP.Input, as: MCPInput
  alias ExAgent.Store.Cursor

  import RunHeader, only: [open_approvals: 1, open_deferrals: 1, pending_count: 1, status: 1]

  @typedoc "Exact public continuation reference, optionally including its confirmed attempt."
  @type continuation_reference :: %{
          required(:version) => 1,
          required(:id) => String.t(),
          required(:record_id) => String.t(),
          required(:revision) => pos_integer(),
          required(:run_id) => String.t(),
          optional(:attempt_id) => String.t() | nil
        }

  @typedoc stability: :candidate
  @typedoc "Delegation edges from the root to the requesting agent, in traversal order."
  @type delegation_path :: [
          %{
            parent_run_id: String.t(),
            run_id: String.t(),
            call_ref: String.t(),
            call_id: String.t(),
            tool_name: String.t()
          }
        ]

  @doc false
  defdelegate stored_status(state), to: RunHeader

  @typedoc """
  Status of a run as `get/2` and `list_runs/2` report it. `:executing` is a
  claimed record with an admitted intent or callback whose outcome is
  unconfirmed; `:approved` is a ready record whose current revision was written
  by `decide/4` or `supply_result/4`. A Frame3 guardrail failure with settled
  effects is `:failed`. `:denied` is only read from 2.x records.
  """
  @type run_status ::
          :ready
          | :approved
          | :claimed
          | :executing
          | :pending
          | :uncertain
          | :completed
          | :failed
          | :denied
          | :expired
          | :cancelled

  @typedoc "Operator metadata for one continuation run."
  @type run_summary :: %{
          id: String.t(),
          status: run_status(),
          revision: pos_integer(),
          updated_at: non_neg_integer(),
          pending: non_neg_integer()
        }

  @typedoc """
  Versioned configuration of the agent node that owns an effect. The path
  starts with the workflow step or branch ID, if applicable, followed by
  delegation tool names in order. A root agent has an empty path. Repeated
  invocations on the same path have distinct run IDs. A root with saved
  handoff policies also carries those references.
  """
  @type effect_leaf :: %{
          optional(:handoff_policies) => %{String.t() => versioned_reference()},
          path: [String.t()],
          definition: versioned_reference(),
          policy: versioned_reference(),
          model_ref: versioned_reference(),
          output_ref: versioned_reference() | nil
        }

  @typedoc "Journal metadata for one effect."
  @type effect_summary :: %{
          effect_id: String.t(),
          kind: :tool | :model,
          run_id: String.t(),
          leaf: effect_leaf() | nil,
          call_id: String.t() | nil,
          call_ref: String.t() | nil,
          idempotency_key: String.t() | nil,
          tool_name: String.t() | nil,
          effect: Tool.effect() | nil,
          phase: :intent | :raw | :deferred | :final,
          state: :running | :uncertain | :confirmed | :retired,
          status:
            :succeeded
            | :tool_error
            | :validation_error
            | :denied
            | :failed
            | :not_executed
            | :unknown
            | :deferred
            | nil,
          args_source: :model | :reviewer | nil
        }

  @typedoc "The revision and intent binding used by `retry_effect/4`."
  @type retry_binding :: %{
          version: 1,
          record_id: String.t(),
          revision: pos_integer(),
          run_id: String.t(),
          node_id: String.t(),
          effect_id: String.t(),
          intent_hash: String.t()
        }

  @typedoc "The retained evidence binding used by `acknowledge_history/3`."
  @type historical_uncertainty :: %{
          version: 1,
          count: pos_integer(),
          evidence_hash: String.t(),
          retention_acknowledged: boolean()
        }

  @typedoc ~s(A host-owned reference with string keys "id" and "version".)
  @type versioned_reference :: %{required(String.t()) => String.t()}

  @typedoc candidate_variants: [:catalog_references, :tool_effect_details, :timeline]
  @typedoc "Operator details and versioned configuration references from one revision."
  @type run_details :: %{
          required(:id) => String.t(),
          required(:status) => run_status(),
          required(:revision) => pos_integer(),
          required(:updated_at) => non_neg_integer(),
          required(:pending) => non_neg_integer(),
          required(:kind) => :agent | :composition | :flow,
          required(:record_id) => String.t(),
          required(:run_id) => String.t(),
          required(:lease_until) => non_neg_integer() | nil,
          required(:continuation) => continuation_reference() | nil,
          required(:definition) => versioned_reference(),
          required(:policy) => versioned_reference(),
          required(:model_ref) => versioned_reference() | nil,
          required(:adopted_binding) => map() | nil,
          required(:handoff_policies) => %{String.t() => versioned_reference()},
          required(:effects) => [effect_summary()],
          required(:retryable_effects) => [retry_binding()],
          required(:historical_uncertainty) => historical_uncertainty() | nil,
          optional(:record) => map(),
          optional(:timeline) => map()
        }

  @typedoc "The result of a prune attempt for one logical ID."
  @type prune_result :: %{id: String.t(), outcome: :deleted | {:error, term()}}

  @typedoc """
  The single return of every administrative mutation.

  `:revision` is the revision the committed transition wrote; a replay reports
  the original one. `:status` and `:pending` (open approvals plus deferrals)
  describe the current record. `:continuation` is the reference to resume only
  when this transition left the current revision `:ready` or `:approved`; a
  replay never points to a later revision. With `diagnostics: true` the reply
  also carries the current `:record` and the Store `:receipt`.
  """
  @type admin_reply :: %{
          required(:status) => run_status(),
          required(:revision) => pos_integer() | nil,
          required(:replayed) => boolean(),
          required(:continuation) => map() | nil,
          required(:pending) => non_neg_integer(),
          optional(:record) => map(),
          optional(:receipt) => map()
        }

  @typedoc """
  A host-supplied result for a deferred call. Successful values carry JSON or
  declared `ExAgent.Tool.Content`. On resume the result hooks run before any
  result schema is checked. The other statuses carry JSON-portable content.
  """
  @type supplied :: {:succeeded | :failed | :denied | :not_executed, term()} | {:input, map()}

  @actor [:actor, :authorize]
  @request_options [:actor, :authorize, :tool, :diagnostics]
  @approval_options [:catalog | @request_options]
  @census_options [page_size: 50, include_closed: false]
  @get_options [:diagnostics, timeline: false]
  @id_options [:record_id, :revision, :operation_id, :actor, :authorize, :diagnostics]
  @binding_required [:record_id, :revision, :operation_id | @actor]
  @decision_help ". See https://hexdocs.pm/exagent/migration.html#approvals-and-continuation-administration"
  @reconcile_tool_options {[:tool | @id_options], [:tool | @binding_required]}
  @effect_binding_options [:agent, :continuation]
  @administrative_options %{
    recover: {@id_options, @binding_required},
    adopt: {[:definition | @id_options], [:definition | @binding_required]},
    reconcile: {@id_options, @binding_required},
    reconcile_model:
      {@effect_binding_options ++ [:catalog | @id_options], @effect_binding_options},
    retry_effect:
      {@effect_binding_options ++
         [:catalog, :idempotency_key, :accept_duplicate_risk | @id_options],
       [:operation_id | @actor]},
    acknowledge_history:
      {[:evidence_hash, :allow_evidence_deletion | @id_options], @binding_required}
  }
  @supplied_statuses [:succeeded, :failed, :denied, :not_executed]

  @doc """
  Read one page of `t:run_summary/0` items in a trusted scoped Store.
  `:updated_at` is in UTC milliseconds. `:pending` counts open approvals and
  deferred calls.

  The `:executing` filter finds claimed records with an admitted intent or
  callback whose outcome is unconfirmed. That status can outlive the worker.

  Options are `:status` (one of `t:run_status/0`), `:limit` (1–100, default 50)
  and `:after` (the previous page's cursor, or nil). An unknown option or an
  invalid value raises `ArgumentError`. The limit bounds candidate rows in the
  namespace. Even an empty page can have a next cursor after status filtering
  or skipping standalone snapshots. Pass the opaque cursor to the same Store,
  namespace and status filter. The page size may change. A mismatched or
  malformed cursor returns `{:error, :invalid_scan}`. Writes between pages
  are visible.

  Pages use the header committed with each journal revision. PostgreSQL
  returns `{:error, {:store_migration_required, 4}}` if the SQL 4 column or
  index is missing. A candidate with a missing header returns
  `{:error, :run_header_missing}`. Rebuild the headers for existing journals
  after applying the migration or importing older rows. Use `get/3` with
  `diagnostics: true` to inspect the journal for one run.

  Authorize the operator for the namespace before listing. Use `pending/2`
  for fresh review items on the selected run.
  """
  @spec list_runs(Store.scoped(), keyword()) ::
          {:ok, Store.page(run_summary())} | {:error, term()}
  def list_runs(store, opts \\ []) do
    opts = Cursor.options!(opts, "Continuation.list_runs", status: nil)
    wanted = opts[:status]

    Options.check!(
      is_nil(wanted) or wanted in RunHeader.statuses(),
      "Continuation.list_runs",
      :status,
      "a run status"
    )

    with {:ok, %{items: headers, cursor: cursor}} <-
           Store.scan_run_headers(store, opts, {:continuation_runs_v1, wanted}) do
      items = if is_nil(wanted), do: headers, else: Enum.filter(headers, &(&1.status == wanted))
      {:ok, %{items: Enum.map(items, &Map.drop(&1, [:references, :wake_at])), cursor: cursor}}
    end
  end

  @doc validated_options: {@census_options, []}
  @doc """
  Count records in a trusted Store scope or list of scopes by saved definition,
  policy, model references and status. The result contains the total
  `:open` and `:closed` records in the selected census, the count of
  `:unclassified` records whose custom Store supplies a summary without
  version references, and a list of `:groups`. Each group counts a record
  once per distinct reference triple and kind. Workflows include their root
  and the agent references in saved nodes and step bindings. Workflow roots
  have a nil model reference.

  Pass `include_closed: true` to count terminal records too. An adopted
  conversation counts under its adopted definition. Pass `Jobs.Durable.store/1`
  as a scope to include its committed C7 records.
  The scan reads journal headers in pages of 1–100 (`:page_size`, default 50).
  The bundled Stores include version references in every run header and
  return `{:error, :run_header_missing}` for a journal without its header.
  A nonzero `:unclassified` count means the groups cover only part of the census.
  Writes between pages are visible. Stop admitting work to versions being
  retired and check all relevant scopes.
  """
  @spec census(Store.scoped() | [Store.scoped()], keyword()) ::
          {:ok,
           %{
             open: non_neg_integer(),
             closed: non_neg_integer(),
             unclassified: non_neg_integer(),
             groups: [
               %{
                 kind: :agent | :composition | :flow,
                 definition: versioned_reference(),
                 policy: versioned_reference(),
                 model_ref: versioned_reference() | nil,
                 count: pos_integer(),
                 statuses: %{run_status() => pos_integer()}
               }
             ]
           }}
          | {:error, term()}
  def census(store, opts \\ []) do
    label = "Continuation.census"
    opts = Options.validate!(opts, label, @census_options)
    Options.check!(opts[:page_size] in 1..100, label, :page_size, "an integer in 1..100")
    Options.check!(is_boolean(opts[:include_closed]), label, :include_closed, "a boolean")

    pages = [limit: opts[:page_size], after: nil]
    result = %{open: 0, closed: 0, unclassified: 0, groups: %{}}

    with {:ok, census} <-
           Enum.reduce_while(Enum.uniq(List.wrap(store)), {:ok, result}, fn scope,
                                                                            {:ok, census} ->
             case census_pages(scope, pages, census, opts[:include_closed]) do
               {:ok, _} = next -> {:cont, next}
               {:error, _} = error -> {:halt, error}
             end
           end) do
      groups =
        for {[kind, definition, policy, model], statuses} <- Enum.sort(census.groups) do
          %{
            kind: String.to_existing_atom(kind),
            definition: definition,
            policy: policy,
            model_ref: model,
            count: Enum.sum(Map.values(statuses)),
            statuses: statuses
          }
        end

      {:ok, %{census | groups: groups}}
    end
  end

  defp census_pages(store, opts, census, include_closed?) do
    with {:ok, %{items: items, cursor: cursor}} <-
           Store.scan_run_headers(store, opts, :continuation_census_v1) do
      census = Enum.reduce(items, census, &count_header(&1, &2, include_closed?))

      if cursor do
        census_pages(store, Keyword.put(opts, :after, cursor), census, include_closed?)
      else
        {:ok, census}
      end
    end
  end

  defp count_header(header, census, include_closed?) do
    open? = RunHeader.open?(header.status)

    if open? or include_closed? do
      census = Map.update!(census, if(open?, do: :open, else: :closed), &(&1 + 1))

      case header do
        %{references: refs} ->
          groups =
            Enum.reduce(refs, census.groups, fn ref, groups ->
              Map.update(groups, ref, %{header.status => 1}, fn counts ->
                Map.update(counts, header.status, 1, &(&1 + 1))
              end)
            end)

          %{census | groups: groups}

        _ ->
          %{census | unclassified: census.unclassified + 1}
      end
    else
      census
    end
  end

  @doc """
  The review inbox of one run: undecided `%ApprovalRequest{}` items in
  approval-ID order followed by open `%DeferredCall{}` items in effect-ID order,
  all read from one revision because a batch can mix them and the run is ready
  only when every item is resolved. Each item carries a `:call_ref` for
  correlation and a fresh `:operation_id`. Keep the item server-side and pass
  it unchanged to `decide/4` or `supply_result/4`, also when retrying after a
  lost reply. A delegated item also carries the path from the root and the
  definition of the agent that owns the tool.

  Returns `{:ok, []}` for a run with nothing to resolve. A deferred call that a
  cancellation left unconfirmed is listed while the run is `:uncertain`.
  """
  @spec pending(Store.scoped(), String.t()) ::
          {:ok, [ApprovalRequest.t() | DeferredCall.t()]} | {:error, term()}
  def pending(%Store.Scope{} = store, id) do
    with {:ok, record} <- Store.load_record(store, :agent, id) do
      execution = record["execution"]

      approvals =
        for {key, approval} <- open_approvals(record) do
          %ApprovalRequest{
            expires_at: record["execution"]["expires_at"],
            id: id,
            namespace: store.namespace,
            record_id: record["record_id"],
            revision: record["revision"],
            approval_id: key,
            payload_hash: approval["payload_hash"],
            operation_id: operation_id(),
            run_id: approval["run_id"],
            call_ref: ToolEvidence.approval_call_ref(execution, approval),
            call_id: approval["call_id"],
            tool_name: approval["tool_name"],
            args: approval["args"],
            permission_rule: approval["permission_rule"],
            delegation_path: Tree.delegation_path(execution, approval["run_id"]),
            definition: approval["definition"],
            decisions: decisions(record, approval)
          }
        end

      deferrals =
        for {effect_id, effect} <- open_deferrals(record) do
          data = effect["outcome"]["data"]
          intent = effect["intent"]
          payload = intent["payload"]
          {run_id, call_ref} = ToolEvidence.effect_call_identity(execution, effect_id, intent)
          {:ok, hash} = Deferral.hash(effect)

          %DeferredCall{
            expires_at: record["execution"]["expires_at"],
            wake_at: data["wake_at"],
            id: id,
            namespace: store.namespace,
            record_id: record["record_id"],
            revision: record["revision"],
            operation_id: operation_id(),
            deferral_id: effect_id,
            run_id: run_id,
            call_ref: call_ref,
            call_id: intent["call_id"],
            tool_name: payload["tool_name"],
            args: payload["args"],
            kind: String.to_existing_atom(data["kind"]),
            meta: data["meta"],
            deferred_hash: hash,
            delegation_path: Tree.delegation_path(execution, run_id),
            definition: definition_at(execution, run_id, "definition")
          }
        end

      {:ok, approvals ++ deferrals}
    end
  end

  def pending(_, _), do: {:error, :invalid_scan}

  # Argument-free summary of the open items, for the `:approval_requested` event.
  @doc false
  def inbox(record) do
    execution = record["execution"]

    approvals =
      for {key, a} <- open_approvals(record) do
        item =
          %{
            kind: :approval,
            id: key,
            run_id: a["run_id"],
            call_ref: ToolEvidence.approval_call_ref(execution, a),
            tool: a["tool_name"]
          }
          |> Tree.put_delegation_path(execution, a["run_id"])

        if rule = a["permission_rule"], do: Map.put(item, :permission_rule, rule), else: item
      end

    deferrals =
      for {key, %{"intent" => intent, "outcome" => outcome}} <- open_deferrals(record) do
        {run_id, call_ref} = ToolEvidence.effect_call_identity(execution, key, intent)

        item =
          %{
            kind: :deferred,
            deferral_kind: String.to_existing_atom(outcome["data"]["kind"]),
            id: key,
            run_id: run_id,
            call_ref: call_ref,
            tool: intent["payload"]["tool_name"]
          }
          |> Tree.put_delegation_path(execution, run_id)

        if at = outcome["data"]["wake_at"], do: Map.put(item, :wake_at, at), else: item
      end

    approvals ++ deferrals
  end

  @doc validated_options: {@get_options, []}, candidate_options: [:timeline]
  @doc """
  Read one continuation from the trusted scoped Store, independently of its
  former runtime process. The `t:run_details/0` result includes run metadata,
  effects, retry bindings and historical uncertainty. `:definition` and
  `:policy` are the origin's versioned references. `:handoff_policies` maps
  each guarded destination's slash-delimited path to its saved policy
  reference, including destinations the run has yet to visit.

  `:lease_until` is the current claim's horizon as a UTC timestamp in
  milliseconds, or `nil` without a claim. The Store compares it with its own
  clock when deciding whether `recover/3` can revoke the claim.

  `:continuation` is the exact reference to pass to resume when the record
  is `:ready` or `:approved`. Completed, failed, cancelled and expired
  workflows also supply this reference for a read through their `resume/3`.
  In other states it is `nil`. Resume checks the saved revision and the
  host's runtime bindings.

  Effects summarize the journal without tool arguments or results. Each
  carries its owning `:leaf` when the journal identifies the node and the
  opaque `:call_ref` of a tool call. To inspect the stored body,
  pass `diagnostics: true` and read `:record`. The body uses the internal
  persistence schema. A source configured with `:retain_failed_turn` can
  include failed-turn evidence here for authorized capture. Invalid options
  raise `ArgumentError`.

  The candidate `timeline: true` option adds an operator projection of the
  current run from that same revision. It includes the turn's `:request_id`,
  qualified aggregate `:usage`, host `:request_count` and `:tool_calls`,
  and the current `:active_time` budget, when recorded. The `:children`
  identify retained child runs by run ID, parent ID, link name and status.
  `:entries` group model attempts, approvals and tools by run and model
  step. Each entry identifies its kind and run. Model entries include the
  request ID, model reference and qualified usage, tool entries include
  their opaque call reference and effect state, and approvals include the
  tool, call reference, rule, status, actor and decision time when available.
  Frame3 child entries carry a `:delegation_path` from the root with a run ID,
  parent run ID, tool name and opaque call reference per hop. Approvals keep
  `:pending`, `:approved`, `:edited` or `:denied` as their status.
  Child deferrals have `kind: :deferred`, a `:deferral_kind` of `:external`,
  `:timer` or `:input`, and `:mcp_input?` for a bound MCP form. Their status
  is `:pending`, `:supplied`, `:uncertain` or `:reconciled`, or `:cancelled`
  or `:expired` if closed without a reply. Each retained MCP round has its
  own entry. Timers include `:wake_at` in UTC milliseconds. Recorded replies
  include the actor and resolution revision when available.
  Nil fields mean the journal provides no evidence for that value.
  `:reconciliations` list retained reconciliation receipts by revision, with
  their operation and actor. A receipt linked to a child tool also includes its
  call reference and delegation path. Older receipts provide run-level
  evidence. A historical deferral row needs the retained paused outcome or
  a bound receipt. Steps order entries within a run. The entries carry
  metadata only. Prompts,
  arguments, results, form bodies and provider call IDs stay private.
  The projection defaults to off.

  Pass `timeline: {:redact, {module, function, extra_args}}` to also add
  `:history` for the retained root turn. The redactor receives `:history`
  for the prompt or accepted answer, `:args` for a retained tool call's
  arguments, or `:content` for a confirmed tool return, then the value
  and extra arguments. The result is bounded UTF-8 text or nil to omit it.
  Invalid results and failures never return the input. Guarded answers use
  only the stored accepted text. Tool content is available on completed
  turns, excluding withheld and omitted payloads.

  A claimed record with an admitted intent or callback whose outcome is
  unconfirmed reports `:executing` until the claim releases or recovery takes
  over. If a write task is killed before confirming its outcome, the writer
  can release the claim as `:uncertain` once the other workers finish.
  Reconcile that effect directly. If the owner also dies, wait for the lease
  to expire before recovering the claim. A closed run can still show a model
  intent as `:uncertain` in `:effects` while reporting `:cancelled` or `:expired`.
  """
  @spec get(Store.scoped(), String.t(), keyword()) :: {:ok, run_details()} | {:error, term()}
  def get(store, id, opts \\ []) do
    opts = Options.validate!(opts, "Continuation.get", @get_options)
    diagnostics!(opts, "Continuation.get")
    timeline = ExAgent.Continuation.RunTimeline.options!(opts[:timeline])

    with {:ok, record} <- Store.load_record(store, :agent, id) do
      e = record["execution"]
      summary = RunHeader.summary(record)

      kind = kind(record)

      details =
        Map.merge(summary, %{
          kind: kind,
          record_id: record["record_id"],
          run_id: e["run_id"],
          lease_until: e["lease_until"],
          continuation: read_reference(record, id, kind, summary.status),
          definition: e["definition"],
          policy: e["policy"],
          model_ref: e["model_ref"],
          adopted_binding: Record.adopted_binding(record),
          handoff_policies: HandoffJournal.policy_references(e["progress"]["runtime"]),
          effects: effects(record),
          retryable_effects: Retry.bindings(record),
          historical_uncertainty: Retry.summary(e)
        })

      details =
        if timeline,
          do:
            Map.put(
              details,
              :timeline,
              ExAgent.Continuation.RunTimeline.project(record, details.effects, timeline)
            ),
          else: details

      {:ok, if(opts[:diagnostics] == true, do: Map.put(details, :record, record), else: details)}
    end
  end

  @doc validated_options: [
         approval: {@approval_options, @actor},
         id: {@id_options, @binding_required}
       ]
  @doc """
  Persist a reviewer decision without executing IO on behalf of the agent.

  With a request from `pending/2`, the decision is `:approve`,
  `{:approve, args: map}` (an edit), `:deny`, `{:deny, message: text}` or
  `:cancel`. Options are `:actor` and `:authorize` (required), `:tool` (the
  `ExAgent.Tool` the model was offered, required to edit without a catalogue),
  `:catalog` and `:diagnostics`. A catalogue validates the stored definition
  and tool before a fresh decision and supplies the tool for an edit.

    * An edit must use a tool with the request's name and schema fingerprint
      (`{:error, :tool_mismatch}`) and arguments that pass its validation, JSON
      normalization and the run's `max_payload_bytes`
      (`{:error, {:invalid_args, errors}}`). Arguments equal to the request's
      are a plain approval. The resumed call executes the edited arguments;
      the model's tool call in the history is not rewritten.
      An edit that changes a winning permission rule or reaches a denial
      returns `{:error, {:permission_rule_changed, %{permission_rule: rule}}}`.
      The rule names the edited match or is `nil` for a default. The request
      remains pending and its original rule stays bound to its original call.
    * A denial is per call and does not end the run: the resumed call returns
      `:denied` with the message (1 to 4096 bytes of UTF-8; by default "The
      reviewer denied this tool call.") and the model continues. Use
      `:cancel` to stop the run.
    * `:decisions` in the request lists the per-call decisions the stored
      record accepts; anything else returns `{:error, :unsupported_decision}`.
    * `:cancel` stops the run the request belongs to, decided or not; a
      request whose approval is no longer in the current execution (another
      run of the same lifetime) returns `{:error, :stale_request}`.

  With a logical ID, the decision is `:cancel` or `:expire` and the options
  are `:record_id`, `:revision`, `:operation_id`, `:actor`, `:authorize`
  (required) and `:diagnostics`. Cancel can fence a ready, claimed or pending run.
  It can also close a recovered run with only model requests unconfirmed.
  Unconfirmed tools, callbacks and external deferrals keep the run `:uncertain`.
  A live Server that observes the external cancellation publishes its
  confirmed status and releases the owned worker. The queue waits while
  effects still need reconciliation.
  Expire closes a ready or pending run whose deadline passed.
  A run that cancel or expire left `:uncertain` ends `:cancelled` or `:expired`
  once its uncertainty is resolved: it is never offered for resume again.

  Cancellation retains the uncertain model intents and their unknown cost.
  In a conversation it removes the provisional turn. A Composition or Flow
  can also expire from recovered model-only uncertainty after its deadline.
  A workflow's `resume/3` reads the terminal and its confirmed steps.

  Requests read by one `pending/2` call can be decided in any order: each binds
  its record ID, approval ID and payload hash rather than the whole revision,
  and the write compares the revision it reads. A request whose namespace,
  approval, tool name or arguments no longer match returns
  `{:error, :stale_request}`, another lifetime `{:error, :record_mismatch}` and
  an item already decided `{:error, :decision_conflict}`. A decision after the
  run's deadline returns `{:error, :expired}` and one on a run that is not
  pending `{:error, :invalid_transition}`. The authorizer's target describes
  the stored approval and run, never fields copied from the request.
  Repeat the same request and decision to retry a lost reply: the Store replays
  the original receipt (`replayed: true`). A receipt proves the transition
  committed, not permission for new model or tool effects.
  """
  @spec decide(
          Store.scoped(),
          ApprovalRequest.t() | String.t(),
          ExAgent.Permissions.decision() | :cancel | :expire,
          keyword()
        ) :: {:ok, admin_reply()} | {:error, term()}
  def decide(store, target, decision, opts)

  def decide(%Store.Scope{} = store, %ApprovalRequest{} = request, decision, opts) do
    {opts, tool} = decide_options!(request, decision, opts)

    with :ok <- same_scope(store, request),
         {:ok, normalized} <- normalize_decision(decision),
         {:ok, record} <- Store.load_record(store, :agent, request.id) do
      case expected(record, request.operation_id) do
        {:replay, expected} ->
          submit_decision(store, record, request, normalized, tool, opts, expected)

        :fresh ->
          fresh_decision(store, record, request, normalized, tool, opts)
      end
    end
  end

  def decide(%Store.Scope{} = store, id, decision, opts) when is_binary(id) do
    {opts, nil} = decide_options!(id, decision, opts)

    with true <- decision in [:cancel, :expire],
         true <- binding?(opts),
         {:ok, record} <- Store.load_record(store, :agent, id),
         {:ok, actor_id} <-
           authorize(opts, decision, target(record, id, opts[:revision], opts[:operation_id])) do
      command(opts[:record_id], opts[:operation_id], Atom.to_string(decision), actor_id, %{})
      |> then(&Store.transition(store, :agent, id, opts[:revision], &1))
      |> reply(id, opts)
    else
      false -> {:error, :invalid_decision}
      {:error, _} = error -> error
    end
  end

  def decide(_, _, _, _), do: {:error, :invalid_decision}

  # Option checks run before any read, so a Server can raise them in its caller.
  @doc false
  def decide_options!(target, decision, opts, require_tool? \\ true)

  def decide_options!(%ApprovalRequest{}, decision, opts, require_tool?) do
    label = "Continuation.decide"
    opts = Options.validate!(opts, label, @approval_options, @actor, @decision_help)
    diagnostics!(opts, label)

    Options.check!(
      is_nil(opts[:catalog]) or is_struct(opts[:catalog], Catalog),
      label,
      :catalog,
      "a catalogue"
    )

    Options.check!(
      is_nil(opts[:catalog]) or is_nil(opts[:tool]),
      label,
      :tool,
      "omitted when using a catalogue"
    )

    {opts,
     tool!(
       opts,
       label,
       require_tool? and is_nil(opts[:catalog]) and match?({:approve, _}, decision),
       @decision_help
     )}
  end

  def decide_options!(_id, _decision, opts, _require_tool?) do
    label = "Continuation.decide"

    hint =
      ". For approval or denial, pass an ApprovalRequest from Continuation.pending/2 to " <>
        "Continuation.decide/4#{@decision_help}"

    opts = Options.validate!(opts, label, @id_options, @binding_required, hint)
    diagnostics!(opts, label)
    {opts, nil}
  end

  @doc false
  def supply_options!(opts) do
    opts =
      Options.validate!(opts, "Continuation.supply_result", @request_options, [:tool | @actor])

    diagnostics!(opts, "Continuation.supply_result")
    {opts, tool!(opts, "Continuation.supply_result", true)}
  end

  # A cancel through a request stops only the run that request belongs to: its
  # approval must still be in the current execution, decided or not.
  defp fresh_decision(store, record, request, decision, tool, opts) do
    approval = stored_approval(record, request)

    cond do
      record["record_id"] != request.record_id ->
        {:error, :record_mismatch}

      decision == :cancel and not same_item?(approval, request) ->
        {:error, :stale_request}

      decision == :cancel ->
        submit_decision(store, record, request, decision, tool, opts, record["revision"])

      Approval.decided?(approval) ->
        {:error, :decision_conflict}

      not same_item?(approval, request) ->
        {:error, :stale_request}

      true ->
        submit_decision(store, record, request, decision, tool, opts, record["revision"])
    end
  end

  defp stored_approval(record, request),
    do: get_in(record, ["execution", "progress", "approvals", request.approval_id])

  defp same_item?(approval, request),
    do:
      is_map(approval) and approval["payload_hash"] === request.payload_hash and
        approval["tool_name"] === request.tool_name and approval["args"] === request.args and
        approval["call_id"] === request.call_id

  # The command is rebuilt from the request and decision alone, so a retry
  # produces the same digest whatever the record became in between. A fresh
  # write expects the revision just read; a retry, the one its receipt followed.
  defp submit_decision(store, record, request, decision, tool, opts, expected) do
    replay? = replay?(record, request.operation_id)

    with {:ok, tool} <- decision_tool(record, request, decision, tool, opts[:catalog], replay?),
         {:ok, operation, payload, fields} <-
           decision_command(record, request, decision, tool, replay?),
         {:ok, actor_id} <-
           authorize(
             opts,
             operation,
             target(record, request.id, record["revision"], request.operation_id, fields)
           ) do
      name = if operation == :cancel, do: "cancel", else: "decide"

      command(request.record_id, request.operation_id, name, actor_id, payload)
      |> then(&Store.transition(store, :agent, request.id, expected, &1))
      |> reply(request.id, opts)
    end
  end

  @doc false
  def validate_approval_definition(_record, _request, nil), do: :ok

  def validate_approval_definition(record, request, %Catalog{} = catalog) do
    case decision_tool(record, request, :approve, nil, catalog, false) do
      {:ok, _tool} -> :ok
      {:error, _} = error -> error
    end
  end

  defp decision_tool(_record, _request, _decision, tool, nil, _replay?), do: {:ok, tool}
  defp decision_tool(_record, _request, :cancel, _, _catalog, _replay?), do: {:ok, nil}
  defp decision_tool(_record, _request, _decision, _, _catalog, true), do: {:ok, nil}

  defp decision_tool(record, request, _decision, _, catalog, false) do
    execution = record["execution"]
    approval = stored_approval(record, request)
    root? = approval["run_id"] == execution["run_id"]

    identity =
      if root?,
        do: Catalog.record_identity(record),
        else: effect_leaf(execution, approval["run_id"])

    result =
      with {:ok, %{kind: :agent} = entry} <- Catalog.resolve(catalog, identity),
           {:ok, tools} <- approval_tools(entry, execution, root?),
           %Tool{} = tool <- Enum.find(tools, &(&1.name == approval["tool_name"])),
           true <- Frame.fingerprint_matches?(tool, approval["schema_hash"]) do
        {:ok, tool}
      else
        {:error, _} = error -> error
        _ -> {:error, {:definition_incompatible, :tools}}
      end

    Catalog.classify(result, catalog)
  end

  defp approval_tools(entry, execution, true) do
    frame = execution["progress"]["runtime"]
    journal = frame["handoff"]

    with :ok <- Frame.validate_binding(journal["origin_model"] || frame, entry.agent.model),
         {:ok, _} <- HandoffCatalog.verify(entry.agent, entry.binding, journal) do
      phase =
        Enum.reduce_while(journal["transfers"] || [], entry.agent, fn transfer, agent ->
          case Enum.find(agent.handoffs, &(&1.id == transfer["to"])) do
            %Handoff{agent: next} -> {:cont, next}
            nil -> {:halt, nil}
          end
        end)

      if phase == nil,
        do: {:error, :continuation_handoff_catalog_changed},
        else: {:ok, declared_approval_tools(phase, entry)}
    end
  end

  defp approval_tools(entry, _execution, false),
    do: {:ok, declared_approval_tools(entry.agent, entry)}

  defp declared_approval_tools(agent, entry) do
    if entry.binding[:rehydrate_tools],
      do: Map.values(entry.tools),
      else: agent.tools ++ Handoff.tools(agent.handoffs)
  end

  # The authorizer's target describes the stored approval and run, never the
  # request: a request only selects the item it was read for.
  defp decision_command(record, request, :cancel, _tool, _replay?) do
    approval = stored_approval(record, request) || %{}

    fields =
      %{call_id: approval["call_id"], tool_name: approval["tool_name"]}
      |> Tree.put_delegation_path(record["execution"], approval["run_id"])

    {:ok, :cancel, %{}, fields}
  end

  defp decision_command(record, request, decision, tool, replay?) do
    approval = stored_approval(record, request) || %{}

    base = %{
      "approval_id" => request.approval_id,
      "payload_hash" => request.payload_hash
    }

    fields = %{
      run_id: approval["run_id"] || record["execution"]["run_id"],
      call_id: approval["call_id"],
      tool_name: approval["tool_name"],
      definition: approval["definition"] || record["execution"]["definition"],
      policy: approval["policy"] || record["execution"]["policy"],
      permission_rule: approval["permission_rule"],
      original_args: approval["args"]
    }

    with :ok <- supported(record, approval, decision) do
      case decision do
        {:approve, nil} ->
          {:ok, :approve, Map.put(base, "decision", "approve"),
           Map.put(fields, :args, fields.original_args)}

        {:edit, args} ->
          with {:ok, args} <- edited_args(record, request, fields, args, tool, replay?),
               :ok <-
                 if(replay?, do: :ok, else: Frame.check_approval_edit(record, approval, args)) do
            if Record.digest(args) == Record.digest(fields.original_args) do
              {:ok, :approve, Map.put(base, "decision", "approve"),
               Map.put(fields, :args, fields.original_args)}
            else
              {:ok, :edit, Map.merge(base, %{"decision" => "approve", "args" => args}),
               Map.put(fields, :args, args)}
            end
          end

        {:deny, nil} ->
          {:ok, :deny, Map.put(base, "decision", "deny"), fields}

        {:deny, message} ->
          {:ok, :deny, Map.merge(base, %{"decision" => "deny", "message" => message}),
           Map.put(fields, :message, message)}
      end
    end
  end

  # What the stored record accepts, whatever the request struct claims.
  defp supported(record, approval, {:edit, _}),
    do: if(:edit in decisions(record, approval), do: :ok, else: {:error, :unsupported_decision})

  defp supported(_record, _approval, _decision), do: :ok

  defp edited_args(_record, _request, _fields, args, nil, true),
    do: ExAgent.Tool.JSON.normalize(args)

  defp edited_args(record, request, fields, args, tool, replay?) do
    schema = approval_schema(record, request)

    with true <- tool.name == fields.tool_name,
         {:ok, hash} <- Frame.fingerprint(tool, schema),
         true <- replay? or hash == schema do
      with {:ok, _} <- Tool.validate_args(tool, args),
           {:ok, args} <- ExAgent.Tool.JSON.normalize(args),
           :ok <- payload_limit(record, fields.run_id, args),
           :ok <- structural_edit_limit(record, request, args) do
        {:ok, args}
      else
        {:error, errors} -> {:error, {:invalid_args, errors}}
      end
    else
      _ -> {:error, :tool_mismatch}
    end
  end

  defp approval_schema(record, request),
    do: get_in(record, ["execution", "progress", "approvals", request.approval_id, "schema_hash"])

  defp structural_edit_limit(%{"record_version" => 2} = record, request, args) do
    approval = record["execution"]["progress"]["approvals"][request.approval_id]

    if Frame.valid_plan_edit10?(record, approval, args),
      do: :ok,
      else:
        ExAgent.Tool.JSON.error(
          "",
          "plan",
          "Edited arguments exceed the checklist or payload limits"
        )
  end

  defp structural_edit_limit(_, _, _), do: :ok

  defp payload_limit(record, run_id, args) do
    limit =
      case get_in(record, ["execution", "progress", "runtime"]) do
        %{"frame_version" => 3} = runtime ->
          get_in(Frame.node(runtime, run_id) || %{}, ["limits", "max_payload_bytes"])

        _ ->
          nil
      end

    if is_integer(limit) and Retention.bytes(args) > limit,
      do:
        ExAgent.Tool.JSON.error(
          "",
          "maxBytes",
          "Tool arguments exceed max_payload_bytes (#{limit} bytes)"
        ),
      else: :ok
  end

  defp normalize_decision(:approve), do: {:ok, {:approve, nil}}

  defp normalize_decision({:approve, [args: args]}) when is_map(args) and not is_struct(args),
    do: {:ok, {:edit, args}}

  defp normalize_decision(:deny), do: {:ok, {:deny, nil}}

  defp normalize_decision({:deny, [message: message]}) do
    if Approval.message?(message), do: {:ok, {:deny, message}}, else: {:error, :invalid_decision}
  end

  defp normalize_decision(:cancel), do: {:ok, :cancel}
  defp normalize_decision(_), do: {:error, :invalid_decision}

  @doc candidate_variants: [
         :mcp_input_responses,
         :mcp_input_required,
         :supplied_result_retention,
         :timer_due,
         :timer_input_not_supported
       ]
  @doc """
  Record the result of a deferred call listed by `pending/2`, without resuming
  the run. Supply `{:succeeded, value}` with JSON or declared multimodal
  `ExAgent.Tool.Content`, or `{:failed | :denied | :not_executed, content}`
  with JSON-portable content. An inadmissible representation returns
  `{:error, {:invalid_result, reason}}`.

  The candidate MCP input form accepts `{:input, input_responses}` with the
  form responses keyed by the peer's request IDs. A subsequent
  `ExAgent.resume/3` sends a new round of the original tool call. The journal
  keeps the prior round's confirmed input request. Only the peer can report
  success or failure for the remote call. A timer rejects this form with
  `{:error, {:invalid_result, :input_not_supported}}`. For an MCP input deferral, a supplied
  `{:succeeded, value}` or `{:failed, content}` returns
  `{:error, :mcp_input_required}`. To settle locally without sending another
  round, supply `{:denied, content}` or `{:not_executed, content}`.

  Options are `:actor`, `:authorize` and `:tool` (required: the tool that
  deferred, with the same name and schema fingerprint, or
  `{:error, :tool_mismatch}`) and `:diagnostics`. The authorizer receives the
  operation `:supply_result` with the result in `target.result`.

  The write is idempotent by the call's `:operation_id` and bound by record ID
  and `:deferred_hash`: another result for a resolved deferral returns
  `{:error, :decision_conflict}`. The command depends only on the deferral and
  the result, so repeating the same item and result replays the original
  receipt (`replayed: true`) even after other items of the inbox were decided;
  once a new run started on the record it returns `{:error, :stale_request}`,
  so inspect it with `get/2`. The Store accepts a timer's result only before
  `:wake_at`. At the timestamp a new result returns `{:error, :timer_due}`
  while the timer is still open. A pending run past its
  deadline returns `{:error, :expired}` (expire it first) and a run with
  nothing to supply `{:error, :invalid_transition}`.

  A run that `:cancel` or `:expire` left `:uncertain` because an external
  deferral was open still accepts its result as evidence, and then ends
  `:cancelled` or `:expired` with no `:continuation`. A result exceeding the
  tool's saved return slot or the projected checkpoint capacity of a resumable
  run returns `{:error, {:invalid_result, {:retention_limit_exceeded, details}}}`.
  The Store's hard journal limit reports `{:error, {:invalid_result, :record_limit}}`.
  Supply a smaller value or a result reference using the same pending call.
  The projection uses the saved batch before output hooks, other decisions
  or future model requests can change its size. For a pause without a saved
  custom writer limit the projection uses the Store limit.

  On the first resume, `after_tool_call` hooks transform the result before
  its schema is checked. A mismatch finalizes the confirmed result as a
  bounded `:tool_error`. The authorizer's target describes the stored
  deferral. A webhook is one more actor whose signature the host verifies.
  """
  @spec supply_result(Store.scoped(), DeferredCall.t(), supplied(), keyword()) ::
          {:ok, admin_reply()} | {:error, term()}
  def supply_result(%Store.Scope{} = store, %DeferredCall{} = call, {:input, responses}, opts) do
    {opts, tool} = supply_options!(opts)

    with :ok <- same_scope(store, call),
         {:ok, record} <- Store.load_record(store, :agent, call.id),
         :ok <- deferral_presentation(record, call),
         :ok <- supplied_tool(record, call, tool),
         effect = record["execution"]["effects"][call.deferral_id],
         :ok <- check_input_result(effect),
         true <- MCPInput.tool?(tool) or {:error, :tool_mismatch},
         {:ok, responses} <- MCPInput.answers(effect["outcome"]["data"]["meta"], responses),
         intent = effect["intent"],
         {:ok, actor_id} <-
           authorize(
             opts,
             :supply_result,
             supply_target(record, call, intent, %{status: :input, content: responses})
           ) do
      payload = %{
        "effect_id" => call.deferral_id,
        "deferred_hash" => call.deferred_hash,
        "input_responses" => responses
      }

      command(call.record_id, call.operation_id, "supply_input", actor_id, payload)
      |> then(&Store.transition(store, :agent, call.id, expected!(record, call), &1))
      |> reply(call.id, opts)
    end
  end

  def supply_result(%Store.Scope{} = store, %DeferredCall{} = call, supplied, opts) do
    {opts, tool} = supply_options!(opts)

    with :ok <- same_scope(store, call),
         {:ok, status, content} <- supplied_result(supplied, tool),
         {:ok, record} <- Store.load_record(store, :agent, call.id),
         :ok <- deferral_presentation(record, call),
         :ok <- supplied_tool(record, call, tool),
         :ok <-
           Deferral.allow_supplied_status(
             record["execution"]["effects"][call.deferral_id],
             Atom.to_string(status)
           ),
         {:ok, payload, part, intent} <-
           Deferral.supplied_payload(
             record,
             call.deferral_id,
             call.deferred_hash,
             status,
             content
           ),
         {:ok, actor_id} <-
           authorize(
             opts,
             :supply_result,
             supply_target(record, call, intent, %{status: part.status, content: part.content})
           ) do
      command = command(call.record_id, call.operation_id, "supply_result", actor_id, payload)

      case Store.transition(store, :agent, call.id, expected!(record, call), command) do
        {:error, :record_limit} -> {:error, {:invalid_result, :record_limit}}
        result -> reply(result, call.id, opts)
      end
    end
  end

  def supply_result(_, _, _, _), do: {:error, {:invalid_result, :unsupported_result}}

  defp supply_target(record, call, intent, result) do
    args = intent["payload"]["args"]

    fields =
      record
      |> tool_target_fields(intent)
      |> Map.merge(%{original_args: args, args: args, result: result})

    target(record, call.id, record["revision"], call.operation_id, fields)
  end

  defp tool_target_fields(record, intent) do
    execution = record["execution"]
    payload = intent["payload"]
    run_id = payload["run_id"]

    %{
      run_id: run_id,
      call_id: intent["call_id"],
      tool_name: payload["tool_name"],
      definition: definition_at(execution, run_id, "definition"),
      policy: definition_at(execution, run_id, "policy")
    }
  end

  defp definition_at(execution, run_id, key),
    do: Record.tree_children(execution)[run_id][key] || execution[key]

  defp check_input_result(%{"outcome" => %{"data" => %{"kind" => "timer"}}}),
    do: {:error, {:invalid_result, :input_not_supported}}

  defp check_input_result(_), do: :ok

  defp supplied_result({status, value}, tool) when status in @supplied_statuses do
    case supplied_content(status, value, tool) do
      {:ok, content} -> {:ok, status, content}
      {:error, reason} -> {:error, {:invalid_result, reason}}
    end
  end

  defp supplied_result(_, _), do: {:error, {:invalid_result, :unsupported_result}}

  defp supplied_content(:succeeded, %Tool.Content{} = value, tool),
    do: Tool.validate_result_payload(tool, value)

  defp supplied_content(:succeeded, value, %Tool{result_schema: schema}) when not is_nil(schema),
    do: Tool.JSON.result_data(value)

  defp supplied_content(_, value, _tool), do: Tool.JSON.normalize(value)

  defp deferral_presentation(record, call) do
    effect = record["execution"]["effects"][call.deferral_id]

    cond do
      replay?(record, call.operation_id) ->
        :ok

      record["record_id"] != call.record_id ->
        {:error, :record_mismatch}

      not Enum.any?(open_deferrals(record), fn {id, _} -> id == call.deferral_id end) ->
        if is_map(effect), do: {:error, :decision_conflict}, else: {:error, :stale_request}

      Deferral.hash(effect) != {:ok, call.deferred_hash} or
        effect["intent"]["call_id"] !== call.call_id or
          effect["intent"]["payload"]["tool_name"] !== call.tool_name ->
        {:error, :stale_request}

      true ->
        :ok
    end
  end

  defp supplied_tool(record, call, tool) do
    schema =
      get_in(record, [
        "execution",
        "effects",
        call.deferral_id,
        "intent",
        "payload",
        "schema_hash"
      ])

    if tool.name == call.tool_name and Frame.fingerprint_matches?(tool, schema),
      do: :ok,
      else: {:error, :tool_mismatch}
  end

  @doc false
  def wake_timer(%Store.Scope{} = store, %{id: id, record: record}, {at, effect_id, effect}, opts) do
    revision = record["revision"]
    operation_id = opts[:operation_id]
    intent = effect["intent"]

    fields =
      record
      |> tool_target_fields(intent)
      |> Map.merge(%{namespace: store.namespace, effect_id: effect_id, wake_at: at})

    with {:ok, hash} <- Deferral.hash(effect),
         {:ok, actor_id} <-
           authorize(opts, :wake_timer, target(record, id, revision, operation_id, fields)) do
      payload = %{"effect_id" => effect_id, "deferred_hash" => hash}

      command(record["record_id"], operation_id, "wake_timer", actor_id, payload)
      |> then(&Store.transition(store, :agent, id, revision, &1))
      |> reply(id, opts)
    end
  end

  @doc """
  Retry only the exact data transition from a failed runtime checkpoint. Store
  configuration is supplied separately and never appears in the data-only token.
  A committed/replayed claim or effect-intent receipt does not authorize dispatch;
  inspect/recover the current record explicitly before requesting a new resume.
  """
  def retry_checkpoint(store, token) do
    with true <- Record.exact?(token, ~w(token_version namespace id expected_revision command)),
         true <- token["token_version"] == 1 and token["namespace"] == store.namespace,
         true <- token["command"]["operation"] != "renew_lease",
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

  @doc """
  Revoke an expired claim. Unconfirmed effects remain uncertain.

  Supply these required options.

    * `:record_id` and `:revision` bind the operation to the lifetime and
      revision returned by `get/2`.
    * `:operation_id` is a caller-chosen UTF-8 string of 1 to 512 bytes that
      identifies this write within the record. Reuse it with the original
      options to recover the receipt if the reply is lost. Use a fresh ID for
      each distinct operation.
    * `:actor` is the caller identity passed to `:authorize`.
    * `:authorize` is an arity-three callback that receives the actor,
      `:recover`, and the stored target. Return `{:ok, actor_id}` to authorize.

  Set `diagnostics: true` to include the record and receipt. The reply reports
  `:uncertain` while an intent or callback is unconfirmed, `:expired` once
  a deadline has passed with nothing unconfirmed, `:pending` for an open
  deferred call before the deadline, and otherwise `:ready` with a continuation
  reference.
  """
  @spec recover(Store.scoped(), String.t(), keyword()) :: {:ok, admin_reply()} | {:error, term()}
  def recover(store, id, opts),
    do: administrative(store, id, :recover, opts, fn _ -> {:ok, %{}} end)

  @doc false
  def recover_candidate(store, id, record, opts) do
    # Recovery has already matched this journal to the candidate header.
    # The Store checks the current lease, revision and receipt under its CAS.
    opts = [record_id: record["record_id"], revision: record["revision"]] ++ opts

    submit_administrative(store, id, :recover, opts, record, %{}, fn _, _ -> :ok end)
  rescue
    _ -> {:error, :invalid_command}
  end

  @doc """
  Reconcile one uncertain tool effect using a host-confirmed outcome. The host must
  obtain the real external result (or prove non-execution); this API performs no
  external IO and does not roll back or retry the tool. Model recovery requires its
  explicit model-state/frame evidence and is not inferred from a tool outcome.
  Options are those of `recover/3`.

  Pass exactly `%{"status" => status, "data" => value}` with a JSON-portable
  value and a status of `"succeeded"`, `"tool_error"`, `"validation_error"`,
  `"denied"`, `"failed"` or `"not_executed"`. `"tool_error"` confirms a domain
  failure the model sees, like a tool's `{:tool_error, message}`. A supplied
  success is checked against the result schema bound to a new tool intent.
  A mismatch is recorded as a confirmed `"tool_error"`. With a tool-output
  guard the result stays at the raw boundary until resume can check it.
  The operation receipt
  binds the normalized proposal, including one rejected by the schema. A retry
  with the same binding replays the receipt while the effect is retained. A
  changed proposal under the same operation ID returns `{:error, :operation_conflict}`.
  A rejected value is never included in that error or stored as the result. An effect a
  cancellation left unconfirmed, including an external deferral, is reconciled
  the same way. Returns an `t:admin_reply/0`: `:ready` once nothing is
  unconfirmed, `:pending` while a deferred call of the batch is still open,
  `:cancelled` or `:expired` for a run that cancel or expire closed, and
  `:expired` for one past its deadline with nothing left open.
  Composition and Flow records return `{:error, :unsupported_operation}`.
  """
  def reconcile(store, id, effect_id, outcome, opts) do
    administrative(store, id, :reconcile, opts, fn record ->
      with false <- Retry.retired?(record["execution"], effect_id),
           {:ok, part, proposal} <- ToolRecovery.part(record, effect_id, outcome),
           {:ok, proposal_hash} <- Record.digest(proposal) do
        phase = ExAgent.Continuation.GuardrailEvidence.reconciled_phase(record["execution"])
        {:ok, stored_outcome} = Outcome.new(part, phase)

        {:ok,
         %{
           "effect_id" => effect_id,
           "outcome" => stored_outcome,
           "result" => Outcome.encode(part),
           "proposal_hash" => proposal_hash
         }}
      else
        _ -> {:error, :invalid_reconciliation}
      end
    end)
  end

  @doc validated_options: @reconcile_tool_options
  @doc """
  Look up a write's outcome through its tool's declared reconciler. An arity-two
  reconciler can read the result of a stored external deferral, including one
  left uncertain by cancellation or expiry.

  Supply the options of `recover/3` and the bound `:tool` from the host's
  current definition. Recover an expired claim first. The authorizer receives
  the effect and key under `:reconcile_tool` before the lookup starts. The
  lookup must be read-only and runs for at most the tool's timeout or five
  seconds by default. A confirmed outcome or certified non-execution is
  recorded under the same revision. An unknown result, a timeout or a crashed
  lookup returns `{:error, :execution_uncertain}` and leaves the journal
  unchanged. An invalid return yields `{:error, :invalid_reconciliation}`.
  Missing declared lookup support yields `{:error, :no_reconciler}`.

  A committed operation can be replayed with the same binding, operation ID and
  actor without repeating the lookup while the effect and receipt are retained.
  Concurrent authorized lookups can run before one wins the CAS. Resume applies
  the normal tool-result checks. A new write requires its own dispatch.
  """
  @spec reconcile_tool(Store.scoped(), String.t(), String.t(), keyword()) ::
          {:ok, admin_reply()} | {:error, term()}
  def reconcile_tool(store, id, effect_id, opts) do
    label = "Continuation.reconcile_tool"
    {allowed, required} = @reconcile_tool_options
    opts = Options.validate!(opts, label, allowed, required)
    diagnostics!(opts, label)
    tool = tool!(opts, label, true)

    if tool.reconcile == nil,
      do: {:error, :no_reconciler},
      else: reconcile_tool_bound(store, id, effect_id, tool, opts)
  end

  defp reconcile_tool_bound(store, id, effect_id, tool, opts) do
    with true <- binding?(opts) or {:error, :invalid_reconciliation},
         {:ok, record} <- Store.load_record(store, :agent, id),
         true <- record["record_id"] === opts[:record_id] or {:error, :record_mismatch},
         {:ok, binding} <- ToolRecovery.binding(record, effect_id),
         {:ok, actor_id} <-
           authorize(
             opts,
             :reconcile_tool,
             record
             |> target(id, opts[:revision], opts[:operation_id], effect_fields(record, binding))
             |> Map.put(:payload, binding)
           ) do
      revision = record["revision"]
      expected = opts[:revision]

      case record["receipts"][opts[:operation_id]] do
        nil when revision !== expected ->
          {:error, :conflict}

        nil ->
          with {:ok, evidence} <- ToolRecovery.lookup(record, effect_id, tool) do
            payload = Map.put(evidence, "binding", binding)

            command(opts[:record_id], opts[:operation_id], "reconcile_tool", actor_id, payload)
            |> then(&Store.transition(store, :agent, id, opts[:revision], &1))
            |> reply(id, opts)
          end

        receipt ->
          with {:ok, digest} <- Record.digest(binding),
               true <-
                 receipt["operation"] == "reconcile_tool" and
                   receipt["actor_id"] === actor_id and
                   receipt["revision"] === opts[:revision] + 1 and
                   receipt["recovery_target"] === digest do
            reply({:ok, %{record: record, receipt: receipt, replayed: true}}, id, opts)
          else
            _ -> {:error, :operation_conflict}
          end
      end
    end
  rescue
    _ -> {:error, :invalid_reconciliation}
  end

  defp administrative(store, id, operation, opts, payload) do
    {allowed, required} = Map.fetch!(@administrative_options, operation)
    label = "Continuation.#{operation}"
    opts = Options.validate!(opts, label, allowed, required)
    diagnostics!(opts, label)
    administrative_validated(store, id, operation, opts, payload)
  end

  defp administrative_validated(
         store,
         id,
         operation,
         opts,
         payload,
         validate \\ fn _, _ -> :ok end
       ) do
    with true <- binding?(opts),
         {:ok, record} <- Store.load_record(store, :agent, id),
         :ok <- administrative_kind(record, operation),
         {:ok, payload} <- payload.(record) do
      submit_administrative(store, id, operation, opts, record, payload, validate)
    else
      false -> {:error, invalid(operation)}
      {:error, _} = error -> error
    end
  rescue
    _ -> {:error, invalid(operation)}
  end

  defp submit_administrative(store, id, operation, opts, record, payload, validate) do
    with {:ok, actor_id} <-
           authorize(
             opts,
             operation,
             record
             |> target(id, opts[:revision], opts[:operation_id], effect_fields(record, payload))
             |> Map.put(:payload, payload)
           ),
         command =
           command(
             opts[:record_id],
             opts[:operation_id],
             Atom.to_string(operation),
             actor_id,
             payload
           ),
         :ok <- validate.(record, command) do
      Store.transition(store, :agent, id, opts[:revision], command)
      |> reply(id, opts)
    else
      false -> {:error, invalid(operation)}
      {:error, _} = error -> error
    end
  end

  defp administrative_kind(record, :reconcile) do
    alias ExAgent.Continuation.Capabilities
    Capabilities.check(:manual_reconcile, Capabilities.record_frame(record))
  end

  defp administrative_kind(
         %{"execution" => %{"progress" => %{"runtime" => %{"frame_version" => 10}}} = execution},
         :acknowledge_history
       ),
       do: if(Retry.summary(execution), do: :ok, else: {:error, :unsupported_operation})

  defp administrative_kind(_, _), do: :ok

  defp invalid(:reconcile), do: :invalid_reconciliation
  defp invalid(:reconcile_model), do: :invalid_model_reconciliation
  defp invalid(:retry_effect), do: :invalid_effect_retry

  defp invalid(operation) when operation in [:recover, :adopt, :acknowledge_history],
    do: :invalid_command

  defp effect_fields(record, %{"effect_id" => effect_id} = payload) do
    execution = record["execution"]

    case execution["effects"][effect_id] do
      %{"intent" => intent} ->
        {leaf_run_id, call_ref} = effect_identity(execution, effect_id, intent)
        tool? = intent["kind"] == "tool"

        %{
          run_id: intent["payload"]["run_id"] || execution["run_id"],
          leaf: effect_leaf(execution, leaf_run_id),
          call_id: intent["call_id"],
          call_ref: call_ref,
          tool_name: intent["payload"]["tool_name"],
          effect: if(tool?, do: ToolEvidence.effect_class(intent["payload"])),
          idempotency_key: intent["payload"]["idempotency_key"],
          result: if(tool?, do: payload["outcome"])
        }

      _ ->
        %{}
    end
  end

  defp effect_fields(record, %{"binding" => %{"effect_id" => effect_id}}),
    do: effect_fields(record, %{"effect_id" => effect_id})

  defp effect_fields(_, _), do: %{}

  @doc candidate_options: [:catalog], candidate_variants: [:catalog]
  @doc """
  Reconcile an uncertain Model request with host-confirmed effective (post-hook)
  response and portable model data. Evidence is `%{response: response,
  model_data: data}`. In an agent run, optional `:accounting` supplies
  already-qualified Usage maps for the exact ancestor IDs. Existing confirmed
  accounting is never repriced. A Composition or Flow records usage from the
  response on the request and its ancestors.

  Every tool call in the response must already have a distinct UTF-8 ID of
  1 to 512 bytes. Invalid IDs return `{:error, :invalid_model_reconciliation}`
  before the record is updated.
  The response must meet the same JSON portability checks as a new model checkpoint.
  It must carry `:stop` or `:tool_calls`. An incomplete response returns
  `{:error, {:incomplete_response, finish_reason}}` before the record is updated.
  Once an effect retry is authorized, its original effect ID returns
  `{:error, :invalid_model_reconciliation}`. Use the active attempt's effect ID
  when reconciling its response.

  In addition to the options of `recover/3`, pass the trusted target `:agent`
  and its `:continuation` references/model codec (both required). For a child
  or workflow step use that leaf's agent and its `:definition`, `:policy`,
  `:model_ref` and `:model_codec`. Resolve them from the effect's `:leaf` in
  `get/2`, or replace both binding options with the candidate `:catalog` option
  to resolve the exact saved leaf. A missing entry returns
  `{:error, {:definition_unavailable, ref}}`. For a workflow, first recover
  the expired claim. The reply stays
  `:uncertain` while any other effect is unconfirmed.
  A closed workflow rejects new reconciliation with `:invalid_transition`.
  The authorizer receives a portable proposal after its data checks and before
  the codec, Model's no-IO resume preflight, and output profile checks. An
  authorized proposal can still fail validation. The Store receipt confirms
  the write. No Model request or after-model hook is executed by this operation.
  When the root agent resumes, the buffered response passes its stream windows
  and the final value passes its output guard. Either veto closes the turn
  while preserving the provider outcome and usage.
  """
  @spec reconcile_model(Store.scoped(), String.t(), String.t(), map(), keyword()) ::
          {:ok, admin_reply()} | {:error, term()}
  def reconcile_model(store, id, effect_id, evidence, opts) do
    {allowed, required} = @administrative_options.reconcile_model
    label = "Continuation.reconcile_model"
    opts = Options.validate!(opts, label, allowed)
    catalog? = catalog_binding!(opts, label)

    unless catalog?, do: Options.validate!(opts, label, allowed, required)

    diagnostics!(opts, label)

    if catalog? or is_map(opts[:continuation]) do
      administrative_validated(
        store,
        id,
        :reconcile_model,
        opts,
        &ModelRecovery.payload(&1, effect_id, evidence),
        fn record, command -> ModelRecovery.validate(record, command["payload"], opts, store) end
      )
    else
      {:error, :invalid_model_reconciliation}
    end
  end

  @doc validated_options: @administrative_options.retry_effect,
       candidate_options: [:catalog],
       candidate_variants: [:catalog, :read_tool_retry, :trusted_model_preflight]
  @doc """
  Authorize a new linked attempt using a binding from `get/2`'s
  `:retryable_effects`. Supply `:operation_id`, `:actor` and `:authorize`.
  The binding supplies the record ID and revision. A persisted read reuses
  the original key without duplicate-risk acceptance. Verify a remote tool's
  read classification before authorizing it.

  A model effect or an agent write with manual recovery still requires
  `accept_duplicate_risk: true`. The key defaults to the one recorded on the
  original attempt. If it has no key, supply a nonsecret visible-ASCII
  `:idempotency_key` of at most 512 bytes. A supplied key must match any key
  already recorded. A malformed binding, key or acceptance returns
  `{:error, :invalid_effect_retry}`.

  The error does not say which check failed. The causes are a binding that
  does not match a retryable effect of the record, a missing
  `accept_duplicate_risk: true` for a model effect or unconfirmed write, a
  missing or malformed `:idempotency_key` when the original attempt recorded
  none, a key that differs from the recorded one, an effect that only accepts
  reconciliation, and an intent changed since `get/2`. For each refusal
  detected before the Store transition, `Logger.debug/1` names the failed
  check without option values. Enable debug logging for the calling process,
  for example with `Logger.put_process_level(self(), :debug)`.

  For a new model retry, pass `:agent` and its `:continuation` binding as
  for `reconcile_model/5`. Use the trusted definition, policy, model reference
  and codec for the effect's `:leaf` from `get/2`. After authorization, the
  codec and no-IO model preflight check the captured request with the proposed
  key. A rejection preserves the uncertain intent for reconciliation.
  A retry spends a new request. An exhausted persisted request limit on the
  run or one of its ancestors returns
  `{:error, {:usage_limit_exceeded, :requests, request_count}}`, even if
  WrapUp prepared the lost request.
  The preflight relies on the host's declared `:model_ref` for identity. Give
  each backend and configuration that must be distinguished its own versioned
  reference and resolve it with the trusted definition and codec.
  The candidate `:catalog` option supplies both values from the saved leaf.
  When supplying a catalogue, omit `:agent` and `:continuation`.
  Replaying a confirmed receipt works without the agent and codec.

  Resume needs a new claim and intent acknowledgement before dispatch.
  The original intent/outcome stays literally uncertain in historical evidence.
  External deduplication depends on the service. A manual write retry requires
  a context-aware tool. A write with a declared lookup uses `reconcile_tool/4`.

  Flow also supports this operation for recovered branch model intents. Pass
  the ready reply's reference to `ExAgent.Coordination.Flow.resume/3`. It sends
  the saved request through a new intent, with prior confirmed work restored.
  Composition and Flow support read tool retries in active leaf batches.
  """
  @spec retry_effect(Store.scoped(), String.t(), retry_binding(), keyword()) ::
          {:ok, admin_reply()} | {:error, term()}
  def retry_effect(store, id, binding, opts) do
    {allowed, required} = @administrative_options.retry_effect
    label = "Continuation.retry_effect"
    opts = Options.validate!(opts, label, allowed, required)
    catalog_binding!(opts, label)
    diagnostics!(opts, label)

    with true <- is_map(binding),
         {:ok, data} <- ExAgent.Tool.JSON.normalize(binding) do
      opts =
        opts
        |> Keyword.put(:record_id, data["record_id"])
        |> Keyword.put(:revision, data["revision"])

      administrative_validated(
        store,
        id,
        :retry_effect,
        opts,
        &Retry.command_payload(
          &1,
          data,
          opts[:idempotency_key],
          opts[:operation_id],
          opts[:accept_duplicate_risk]
        ),
        &Retry.preflight(&1, &2, opts, store)
      )
    else
      _ -> Retry.refuse(:binding)
    end
  end

  @doc false
  def effect_binding(%{"key" => [_, "agent", id]} = record, effect_id, opts, store) do
    runtime = %{store: store, id: id}

    case opts[:catalog] do
      nil ->
        case opts[:continuation] do
          %{} = config -> {:ok, opts[:agent], Map.merge(config, runtime)}
          _ -> {:error, :invalid_effect_retry}
        end

      value ->
        case Catalog.cast(value) do
          {:ok, catalog} ->
            leaf = effect_fields(record, %{"effect_id" => effect_id})[:leaf]

            with {:ok, entry} <- Catalog.resolve(catalog, leaf),
                 do: {:ok, entry.agent, Catalog.binding(entry, runtime)}

          :error ->
            raise CaseClauseError, term: value
        end
    end
  end

  defp catalog_binding!(opts, label) do
    catalog = opts[:catalog]

    Options.check!(is_nil(catalog) or is_struct(catalog, Catalog), label, :catalog, "a catalogue")

    Options.check!(
      not is_struct(opts[:agent], Catalog),
      label,
      :agent,
      "an ExAgent definition"
    )

    Options.check!(
      is_nil(catalog) or not Enum.any?(@effect_binding_options, &Keyword.has_key?(opts, &1)),
      label,
      :catalog,
      "omitted when supplying :agent or :continuation"
    )

    not is_nil(catalog)
  end

  @doc validated_options: @administrative_options.adopt
  @doc """
  Authorize a settled agent conversation to start its next turn under a
  specific catalogue definition. Supply the exact `:record_id`, `:revision`,
  `:operation_id`, `:actor`, `:authorize` and the target `:definition` reference.
  Stop the old owner and open a new one using the adopted binding.

  The `:adopt` receipt preserves the original snapshot and effect journal.
  Pending work, unresolved effects and unanswered tool batches refuse
  adoption. The Store enforces the adopted binding when the next turn starts.
  """
  @spec adopt(Store.scoped(), String.t(), Catalog.t(), keyword()) ::
          {:ok, admin_reply()} | {:error, term()}
  def adopt(store, id, %Catalog{} = catalog, opts) do
    {:ok, catalog} = Catalog.cast(catalog)
    {allowed, required} = @administrative_options.adopt
    label = "Continuation.adopt"
    opts = Options.validate!(opts, label, allowed, required)

    Options.check!(
      Record.reference?(opts[:definition]),
      label,
      :definition,
      "a versioned reference"
    )

    diagnostics!(opts, label)

    with {:ok, %{kind: :agent} = entry} <- Catalog.resolve(catalog, opts[:definition]) do
      administrative_validated(store, id, :adopt, opts, fn _ ->
        {:ok, Catalog.identity_data(entry)}
      end)
    else
      {:ok, _} -> {:error, {:definition_incompatible, :kind}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Explicitly allow later deletion/replacement of an exact terminal run's retained
  historical uncertainty. Requires the options of `recover/3`, the
  `:evidence_hash` from `get/2` and `allow_evidence_deletion: true`. This is not
  an assertion that the old external effect was reconciled and does not delete
  data. Without it, start/prune cannot silently discard evidence retired by a
  retry.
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

  defp command(record_id, operation_id, operation, actor_id, payload),
    do: %{
      "record_id" => record_id,
      "operation_id" => operation_id,
      "operation" => operation,
      "actor_id" => actor_id,
      "payload" => payload
    }

  defp reply({:ok, %{record: record, receipt: receipt, replayed: replayed}}, id, opts)
       when is_map(record) do
    state = status(record)

    reference =
      if receipt["revision"] == record["revision"],
        do: resumable_reference(record, id, state)

    reply = %{
      status: state,
      revision: receipt["revision"],
      replayed: replayed,
      continuation: reference,
      pending: pending_count(record)
    }

    {:ok,
     if(opts[:diagnostics] == true,
       do: Map.merge(reply, %{record: record, receipt: receipt}),
       else: reply
     )}
  end

  defp reply({:error, _} = error, _, _), do: error

  defp resumable_reference(record, id, state) when state in [:ready, :approved],
    do: Record.runtime_reference(record, id)

  defp resumable_reference(_, _, _), do: nil

  defp read_reference(record, id, kind, state)
       when kind in [:composition, :flow] and state in [:completed, :failed, :cancelled, :expired],
       do: Record.runtime_reference(record, id)

  defp read_reference(record, id, _, state), do: resumable_reference(record, id, state)

  defp binding?(opts),
    do:
      Record.text?(opts[:record_id]) and Record.text?(opts[:operation_id]) and
        Record.positive?(opts[:revision])

  defp same_scope(%Store.Scope{namespace: ns}, %{namespace: ns}), do: :ok
  defp same_scope(_, _), do: {:error, :stale_request}

  defp replay?(record, operation_id), do: Map.has_key?(record["receipts"], operation_id)

  # Each inbox item binds its own approval or deferral, so items read from one
  # revision can be decided in any order; the Store still compares revisions.
  defp expected(record, operation_id) do
    case record["receipts"][operation_id] do
      %{"revision" => revision} -> {:replay, revision - 1}
      nil -> :fresh
    end
  end

  defp expected!(record, call) do
    case expected(record, call.operation_id) do
      {:replay, revision} -> revision
      :fresh -> record["revision"]
    end
  end

  defp diagnostics!(opts, label),
    do: Options.check!(opts[:diagnostics] in [nil, true, false], label, :diagnostics, "a boolean")

  defp tool!(opts, label, required?, missing_hint \\ "") do
    tool = opts[:tool]

    cond do
      match?(%Tool{}, tool) ->
        tool

      is_nil(tool) and not required? ->
        nil

      is_nil(tool) ->
        raise ArgumentError, "missing required #{label} options: [:tool]#{missing_hint}"

      true ->
        Options.invalid!(label, :tool, "an ExAgent.Tool")
    end
  end

  defp target(record, id, revision, operation_id, fields \\ %{}) do
    e = record["execution"]

    Map.merge(
      %{
        id: id,
        record_id: record["record_id"],
        revision: revision,
        operation_id: operation_id,
        run_id: e["run_id"],
        call_id: nil,
        tool_name: nil,
        definition: e["definition"],
        policy: e["policy"],
        leaf: nil,
        permission_rule: nil,
        original_args: nil,
        args: nil,
        message: nil,
        result: nil,
        record: record
      },
      fields
    )
    |> Tree.put_delegation_path(e, fields[:run_id])
  end

  defp authorize(opts, operation, target) do
    case opts[:authorize] do
      fun when is_function(fun, 3) ->
        case fun.(opts[:actor], operation, target) do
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

  defp operation_id, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

  defp kind(%{"record_version" => 2} = record) do
    case record["execution"]["progress"]["runtime"]["frame_version"] do
      11 -> :flow
      _ -> :composition
    end
  end

  defp kind(_), do: :agent

  defp decisions(%{"record_version" => 2} = record, approval) do
    if Frame.plan_limits10(record, approval),
      do: [:approve, :edit, :deny],
      else: [:approve, :deny]
  end

  defp decisions(_, _), do: [:approve, :edit, :deny]

  @outcome_statuses ~w(succeeded tool_error validation_error denied failed not_executed unknown deferred)a

  defp effects(record) do
    e = record["execution"]

    for {id, effect} <- Enum.sort(e["effects"]) do
      intent = effect["intent"]
      payload = intent["payload"]
      outcome = effect["outcome"]
      tool? = intent["kind"] == "tool"

      {run_id, call_ref} = effect_identity(e, id, intent)

      %{
        effect_id: id,
        kind: if(tool?, do: :tool, else: :model),
        run_id: run_id,
        leaf: effect_leaf(e, run_id),
        call_id: intent["call_id"],
        call_ref: call_ref,
        tool_name: if(tool?, do: payload["tool_name"]),
        effect: if(tool?, do: ToolEvidence.effect_class(payload)),
        idempotency_key: if(tool?, do: payload["idempotency_key"]),
        phase: effect_phase(effect),
        state: effect_state(e, id, effect),
        status:
          if(outcome,
            do: Enum.find(@outcome_statuses, &(Atom.to_string(&1) == outcome["status"]))
          ),
        args_source: args_source(e, intent)
      }
    end
  end

  defp effect_identity(execution, id, %{"kind" => "tool"} = intent),
    do: ToolEvidence.effect_call_identity(execution, id, intent)

  defp effect_identity(execution, _id, intent),
    do: {intent["payload"]["run_id"] || execution["run_id"], nil}

  defp effect_leaf(execution, run_id) do
    root = execution["run_id"]
    children = Record.tree_children(execution)
    node = if run_id == root, do: execution, else: children[run_id]

    with %{"definition" => definition, "policy" => policy, "model_ref" => model_ref} <- node,
         path when is_list(path) <- effect_path(root, run_id, children, []) do
      leaf = %{
        path: path,
        definition: definition,
        policy: policy,
        model_ref: model_ref,
        output_ref: node["output_ref"]
      }

      handoffs =
        if path == [],
          do: HandoffJournal.policy_references(execution["progress"]["runtime"]),
          else: %{}

      if map_size(handoffs) == 0, do: leaf, else: Map.put(leaf, :handoff_policies, handoffs)
    else
      _ -> nil
    end
  end

  defp effect_path(root, root, _, path), do: path

  defp effect_path(root, run_id, children, path) do
    with {%{"parent_run_id" => parent} = child, remaining} <- Map.pop(children, run_id),
         segment when is_binary(segment) <-
           child["link"]["step_id"] || child["link"]["tool_name"] || child["call"]["tool_name"] do
      effect_path(root, parent, remaining, [segment | path])
    else
      _ -> nil
    end
  end

  defp effect_phase(%{"state" => "running"}), do: :intent

  defp effect_phase(%{"outcome" => %{"data" => %{"phase" => phase}}})
       when phase in ~w(raw deferred final),
       do: String.to_existing_atom(phase)

  defp effect_phase(_), do: :final

  defp effect_state(e, id, effect) do
    cond do
      Retry.plans(e)[id]["retry_version"] == 2 -> :confirmed
      Retry.retired?(e, id) -> :retired
      effect["state"] == "running" and e["state"] == "claimed" -> :running
      Retry.active_uncertain?(e, id, effect) -> :uncertain
      true -> :confirmed
    end
  end

  defp args_source(e, %{"kind" => "tool", "call_id" => call_id, "payload" => payload}) do
    if payload["phase"] == "dispatch" and is_binary(payload["model_request_id"]) do
      {:ok, hash} =
        Record.digest([payload["run_id"], payload["model_request_id"], "approval", call_id])

      approval = get_in(e, ["progress", "approvals", "approval-" <> hash])
      if is_map(approval) and Approval.edited?(approval), do: :reviewer, else: :model
    end
  end

  defp args_source(_, _), do: nil

  @doc """
  Delete eligible terminal records from one bounded page in the trusted namespace.
  Returns one `t:prune_result/0` per considered record and the next cursor.
  Active and `:uncertain` runs are retained. A cancelled run or an expired
  workflow with only unconfirmed model intents is eligible unless a retry's
  historical uncertainty is still retained. Stop admissions and writers
  before using this to remove a namespace, since writes are per record.
  `before` is an exclusive UTC-millisecond retention cutoff. Actor is host supplied.
  Each delete uses an operation ID that is free in the scanned revision. Options
  are `:limit` (1–100, default 50) and `:after` (the previous page's cursor), as
  in `list_runs/2`. Resume with the same cutoff and actor. An unknown option
  or an invalid value raises `ArgumentError`.

  If queue delivery starts a run when its ID is absent, keep its terminal record
  through the last possible redelivery or manual retry. To prune earlier, first
  retire the queue reference durably and drain deliveries already admitted.
  """
  @spec prune_page(Store.scoped(), non_neg_integer(), String.t(), keyword()) ::
          {:ok, Store.page(prune_result())} | {:error, term()}
  def prune_page(store, before, actor_id, opts \\ []) do
    opts = Cursor.options!(opts, "Continuation.prune_page")

    with true <- Record.timestamp?(before) and Record.text?(actor_id),
         {:ok, %{items: records, cursor: cursor}} <-
           Store.scan_records(store, opts, {:continuation_prune_v1, before, actor_id}) do
      items =
        for %{"key" => [_, "agent", id]} = record <- records do
          command = %{
            "record_id" => record["record_id"],
            "operation" => "delete",
            "operation_id" => prune_operation_id(record),
            "actor_id" => actor_id,
            "payload" => %{"before" => before}
          }

          outcome =
            case Store.transition(store, :agent, id, record["revision"], command) do
              {:ok, _receipt} -> :deleted
              {:error, _} = error -> error
            end

          %{id: id, outcome: outcome}
        end

      {:ok, %{items: items, cursor: cursor}}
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
