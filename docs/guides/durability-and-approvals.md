# Durability and human approvals

Saving a conversation and resuming a paused execution solve different problems.
Choose the boundary first; then supply the Store and trusted host configuration
that boundary needs.

## Choose what must survive

| Need | Mechanism | Application responsibility |
|---|---|---|
| A later follow-up with the same messages | Serialized history | Save history and retain the model state your adapter needs. |
| A restarted Server or Session | Confirmed snapshot | Supply the trusted agent/policy template and Store. |
| Approval or restart at an admitted execution boundary | Persisted continuation record | Supply versioned bindings, authorization, codecs and explicit recovery. |
| An uncertain payment, write or remote request | External reconciliation | Establish the real outcome before deciding what may execute next. |

None of these makes an arbitrary external effect transactional or exactly once.

## Add a conversation checkpoint

```elixir
{:ok, server} = ExAgent.AgentSupervisor.start_agent(
  agent: ExAgent.new(model: "test"),
  agent_id: "docs-checkpoint",
  namespace: "docs-workspace",
  store: :ets
)

{:ok, result} = ExAgent.Server.chat(server, "Hello!")
:ok = ExAgent.Server.checkpoint(server)
result.output
```

Each node has its own ETS owner and snapshots; connecting nodes does not
replicate those snapshots. ETS is ephemeral: losing its table owner or the VM
loses the data. For durable storage, your application brings `ecto_sql`,
`postgrex` and a supervised Repo. Call `ExAgent.Store.Postgres.migrate(MyApp.Repo)`
from a versioned Ecto migration with migration locking enabled, or from a
single release task before starting the replicas. Concurrent first calls can
return `unique_violation`. Once creation has committed, repeating the call is
safe. Configure the server with `store: {ExAgent.Store.Postgres, MyApp.Repo}`. See the
[SQL and migration contract](migration.md).

For a custom backend, implement the snapshot callbacks of `ExAgent.Store` and
use the ID each callback receives verbatim as its identifier. A scoped store
encodes the namespace in that ID. Atomic continuations need the bundled ETS or
PostgreSQL adapter: their record reducer, receipts and compare-and-set rules are
internal. A custom Store reports `continuation: :none`, so continuations refuse
it before any model or tool call.

Snapshots contain portable history, usage and metadata. The live model, tools,
credentials and closures come from the trusted template on restart. Strings can
still contain secrets introduced by your application; JSON portability is not
secret detection.

Since 3.0.0, a tool returning `nil` stores JSON `null`
in the history. Older writers stored the text `"nil"` for both a missing value
and that literal string. The loader preserves those strings because their
original value cannot be inferred. When
upgrading workers gradually, keep a run with a new null result on updated
workers for each subsequent checkpoint and resume.

## Handle a failed save

The operation whose save is unconfirmed returns
`{:error, %ExAgent.CheckpointError{}}`, while the runtime keeps the new state in
memory. Until a save is confirmed, every further mutation returns
`{:error, :checkpoint_pending}` and calls no model, tool or change function.
`Server.checkpoint/2` and `Session.checkpoint/2` retry **storage only**: they
return `:ok` once the pending revision is saved, or the new
`{:error, %ExAgent.CheckpointError{}}`. They do not call the model, tool or
state-change function again.

`health/1` of both processes reports `:persistence` with one shape,
`%{mode: mode, status: status, revision: revision, error: error}`. `mode` is
`:disabled` without a Store, `:snapshot` for snapshots and `:atomic` for a
Server continuation. `status` is `:confirmed` or `:unconfirmed`, and `error`
is `nil` or a JSON-safe projection of the last failed save. Events with a
`persistence` payload use the same map.

The bundled ETS and Postgres stores check that their reader accepts the
serialized candidate before replacing an agent or session checkpoint. A codec
rejection leaves the previous stored revision available for restart. While
the session is still alive, correct a failing policy snapshot callback and
call `Session.checkpoint/2` to save the pending revision. The callback must
return a positive integer version and portable JSON data. For snapshots
already overwritten by an older release, recovery requires a readable copy.

Restore accepts absence as a new conversation, but rejects corrupt, future or
mismatched snapshots. Treat that error as a recovery decision rather than
silently starting empty.

## Configure an agent continuation

An agent run persists its continuation when it receives `continuation: config`,
a map with only these keys:

| Key | Value |
| --- | --- |
| `:store` | A `Store.scoped/2` descriptor for the bundled ETS or PostgreSQL adapter. |
| `:id` | The execution ID, a UTF-8 string. |
| `:durability` | `:ephemeral` or `:durable`, matching the Store's capability. |
| `:definition`, `:policy`, `:model_ref` | `%{"id" => id, "version" => version}` references of the trusted template. |
| `:model_codec` | `%{dump: fun/1, load: fun/2}` for the model's portable state. |
| `:expires_at` | Required; `nil` or a timestamp after which the record expires. |
| `:lease_ms` | Positive claim lease in milliseconds. |
| `:deadline_at`, `:active_time_limit_ms` | Optional wall-clock deadline and active-time budget. |
| `:max_checkpoint_bytes` | Optional record limit, from 1 byte through the default maximum. |
| `:rehydrate_tools` | Optional `fun/1` that receives a map of the restored tool names to schema hashes and returns the tool list. |

Any other key, a codec map with other keys, or a value of the wrong type
returns `:invalid_continuation_configuration` before the run reads or writes
the Store. A Store without atomic continuations, or with another durability,
returns `:unsupported_store_capability`.
`ExAgent.Server` builds the configuration of its own runs: its
`:continuation` start option takes the same map without `:store` and `:id`,
which come from the Server's `:store` and `:agent_id`. Supplying either key, or
a key the Server sets for its runs, raises `ArgumentError` for `:continuation`.

## Use persisted approval

ExAgent checks the names and schemas of the agent's declared tools before
opening a continuation. If this check fails, correct the definition and retry
with the same ID.

For a local browser walkthrough with LiveView, Oban and PostgreSQL, run
`bash examples/approval_demo/run.sh` from the checkout. The
[restart walkthrough](https://github.com/akorda-software/exagent/tree/main/examples/approval_demo)
includes prerequisites and expected results.

Since 3.0.0, authorize access to the execution, then call
`ExAgent.Continuation.pending_approvals(store, id)`. Each request carries the
tool name and arguments to review. Keep it in trusted server state. On a click,
pass the **same** request to
`ExAgent.Continuation.decide(store, request, :approve, actor: actor, authorize: authorize)`.
When this decision makes the current revision ready, the success map contains
`:continuation`, directly usable with the trusted template and resume options. A partial decision leaves
the status pending. Reload outstanding requests after each decision.

Build decision and recovery options with `Keyword.merge(defaults, overrides)`.
Administrative calls reject malformed lists and unknown or duplicate keys
before loading the record or calling the authorizer.

`Server.decide/3` returns `{:error, :result_unconfirmed}` if the call exits before
the reply, and the decision may already be stored. For a lost acknowledgement,
repeat the exact decision with the original binding, actor and operation ID.
If those are unavailable, read `get/2` or `pending_approvals/2` before deciding again.

Call `ExAgent.resume/3` or `ExAgent.resume_stream/3` only when the reply
contains a continuation reference. With valid configuration, a missing
reference yields `:continuation_conflict` before the model or tools are called.
If `on_max_steps: :final` blocks a restored agent tool batch, resume returns
`{:max_steps_exceeded, limit}` as the run error reason before claiming the
record or reserving active time. Correct the agent and reuse the same reference.

Tool names must be unique in the trusted agent and in the list returned by
`:rehydrate_tools`. Duplicate names return `{:duplicate_tool_name, name}`
as the run error reason before claiming the agent's continuation.
Each selected tool must also provide a callback with the arity declared by
`:takes_ctx` and valid execution controls. If the run error reason is
`{:invalid_tool_callable, name}` or `{:invalid_tool_control, name, field}`,
correct the definition and reuse the reference.

Rehydrated tools only complete the restored work: the approved tool batch,
or a persisted model retry, which is sent again with its original tools,
settings and message projection. Every later request starts again from the
agent's inventory (its `:tools` and its capabilities' `tools/1`) and from the
run's settings stored in the record. The `model_settings` given to `resume`
do not replace those settings, but a `before_model_request` hook can still
change each request's settings.

Model responses for persisted continuations must be JSON-portable after hooks run.
Use JSON values in tool arguments and a single spelling for each object key.
A response that fails this check returns `:invalid_checkpoint_response` before
its tools can run and leaves the model attempt open for recovery. Raw argument
strings can still reach the model's corrective retry if their JSON is malformed.

The [job integration recipe](recipes/continuation-jobs.md#run-the-example)
includes commands for an installed dependency and a source checkout. It runs with
TestModel and ETS, so it needs no Oban, database or credentials.

The demonstrated sequence is:

1. Run a trusted template with a scoped Store and stable execution ID.
2. Pause before a tool that requires approval; its effect has not executed.
3. Read the pending tool requests using `ExAgent.Continuation.pending_approvals/2`.
4. Authenticate the actor and persist the exact decision with `decide/4`.
5. If the reply has a continuation, enqueue a wake-up. With a shared PostgreSQL Repo,
   commit both writes together as shown in [Queue delivery](recipes/framework-integrations.md#queue-delivery).
6. Inspect the same record, then resume its approved cursor with the trusted template.

An approval binds the record lifetime, revision, approval ID and payload hash.
The host's `authorize` callback establishes authority; the prompt cannot approve
itself. A decision changes data and does not execute the tool. While the record
exists, a duplicate job reads its current state. Once a terminal record is
pruned, the queue recipe treats its ID as new and can repeat earlier effects.
Keep the record through the last possible delivery, including manual retries.
To prune earlier, retire the queue reference in durable host state and let
deliveries already admitted finish before deleting the record.
`Continuation.prune_page/4` chooses a delete ID unused in the revision it
reads. If another writer changes the record before deletion, inspect the
per-record result and scan again for the current revision.

## Recover uncertainty explicitly

### Find work across runs

Since 3.0.0, an operator authorized for a namespace can call
`ExAgent.Continuation.list_runs(store, %{status: :pending, limit: 20})` to
discover agent executions waiting for human decisions. Use `:uncertain` to
find executions awaiting reconciliation. The result is
`{:ok, %{runs: summaries, cursor: next}}`. Each summary carries the logical
ID, current status, revision, update time in UTC milliseconds, and the
number of outstanding approvals. Follow a non-nil cursor by passing
`after: next` with the same filter, including when the returned list is empty.
Keep cursors in trusted host state because the underlying Store can use a
physical storage key as its cursor. Pass the complete value back, including
when it exceeds 4,096 bytes. Applications that accept client-supplied cursors
must apply their own input policy before invoking the Store.

PostgreSQL reads keys in physical page order and omits the bodies of canonical
rows belonging to other namespaces from the database reply. Keys from other
namespaces still count toward the page limit. Matching rows go through the
usual identity and record validation.

Multiple operators can discover the same work. After selecting an ID, load
fresh requests with `pending_approvals/2` or inspect `get/2` for the current
recovery evidence. Use `:executing` to find claimed records with an unresolved
intent or an admitted host callback whose outcome is unconfirmed. This includes
Flow selection and merge and durable tool preparation and wrapping. The status
can outlive a worker, and the callback may still have been waiting for its
admission acknowledgement. An expired lease can appear as `:claimed` or
`:executing` until the host explicitly recovers it.

While a run is `:executing`, inspect its intents in the record's
`execution.effects`. After recovering the claim, read `get/2` again.
An `:uncertain` agent run can now offer retry bindings for the new revision.
A model intent needs its saved request data to appear in `:retryable_effects`.
The retry decision still checks authorization, expiry and capacity.

### Reconcile an effect

After owner loss, recover an expired claim with `ExAgent.Continuation.recover/3`.
When `ExAgent.Continuation.get/2` reports `:uncertain`, inspect the unresolved
effect's intent or callback phase in the record. For a `"tool"` intent, match its
effect ID to an authoritative external receipt. Have an authorized
caller submit that effect ID and the verified outcome, such as
`%{"status" => "succeeded", "data" => receipt_value}`, to
`ExAgent.Continuation.reconcile/5`. Leave the effect uncertain while evidence
is missing. When the returned record's execution state is `"ready"`, the host
chooses whether to resume using its record ID and revision. The model receives
the reconciled tool result and can still finish successfully after a tool
failure. To stop after a confirmed failure, call
`ExAgent.Continuation.decide(store, id, :cancel, opts)` with the ready revision,
a new operation ID and authorization to cancel. The active-time budget still
applies and resume can return `:deadline_exceeded` before another request.
If a restored batch stops before dispatch, its error history preserves confirmed
tool returns when the batch fits the history limit. Consult the stored receipts
with `ExAgent.Continuation.get/2` if the limit leaves the batch out of the partial.

For `Composition` and `Flow` executions, `recover/3` revokes an expired claim
and `get/2` exposes the stored evidence. When recovery leaves the record
`:uncertain`, resuming the execution and calling `reconcile/5`,
`reconcile_model/5` or `retry_effect/4` are unavailable for that record.
Keep the record and use external receipts to resolve the effect in the host
application before admitting new work that could repeat it.

For a `"model"` intent in an agent run, use `ExAgent.Continuation.reconcile_model/5` with the
effect ID, the revision just read, and the trusted agent and continuation
configuration. Supply the complete effective response after model hooks and the
portable model state from the codec for that request. The response must meet
the same JSON portability checks as a new checkpoint. Each tool call in the
response must have a distinct UTF-8 ID of 1 to 512 bytes. If only streamed
deltas are available, leave the request uncertain. Once the record is `"ready"`,
resuming uses the saved outcomes of previously confirmed tools.

The host model codec's `dump` callback returns `{:ok, json_data}` or
`{:error, reason}`. The caller receives explicit dump errors and JSON
validation errors. A malformed return, exception, throw or exit reports
`:model_state_not_persistable`. The `load` callback must return
`{:ok, model_struct}`. A failed load reports `:model_state_not_restorable`,
including when the callback returns its own error. On server startup this
reason is wrapped in `{:restore_failed, reason}`. Correct the codec before
retrying with the saved record.

Model reconciliation checks the proposal's data and portability, then calls
the authorizer with that proposal. Codec and adapter validation run after
authorization. An authorized proposal can still fail those checks. Use the
successful Store receipt to confirm that the record was updated.

Authorizing an effect retry retires the original effect ID. Reconcile a
response or tool receipt against the attempt that produced it. Evidence
for the retired attempt cannot replace the authorized retry. If an older
release already confirmed a retired model attempt, use `get/2` to inspect
the stored receipt and history before resuming. Repeating that reconciliation
now returns `:invalid_model_reconciliation`.

For the OpenAI and OpenRouter Chat tool profiles, resume checks the effective
endpoint even when the first request left no response. The destination can
change when the provider default changes. Deduplication depends on how the
receiving service handles the idempotency key.

If the reconciliation acknowledgement is lost, read `ExAgent.Continuation.get/2`
and check the effect and its operation receipt. An immediate repeat with the
same inputs can replay the receipt. Once the run has advanced, the repeat can
return `:operation_conflict` even though the record contains the earlier receipt.

Changing an agent's instructions, tools, policy, mapping or codec
requires an appropriate version/binding change. Reusing an ID under changed code
does not prove the old boundary still authorizes it.

Checkpoint retry tokens authorize the exact data transition only. A storage ACK
does not authorize new model/tool IO. Resume validates current authority and
bindings, and completed steps are data rather than replay instructions.

PostgreSQL persists confirmed records across VM restarts. Applications own database
availability, backup/restore, effect reconciliation and deployment coordination;
the Store does not provide arbitrary cluster failover or external-effect rollback.

API: `ExAgent.Store`,
`ExAgent.Continuation`,
`ExAgent.CheckpointError`,
`ExAgent.resume/3`.
