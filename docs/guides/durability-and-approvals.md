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

Open `examples/durable_approval.livemd` in Livebook and evaluate all cells.
The scripted model pauses for approval. The notebook stores the reviewer's
edited title, kills the Server and resumes the same run in a new Server. Its
independent publication log shows one effect after a duplicate delivery,
and its ETS Budget shows the fixture charges before and after recovery.
[Open the notebook source](https://github.com/akorda-software/exagent/blob/main/examples/durable_approval.livemd)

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
`postgrex` and a supervised Repo. Install the unified ExAgent schema in a
versioned Ecto migration and configure the server with
`store: {ExAgent.Store.Postgres, MyApp.Repo}`.
[SQL and migration contract](migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

For PostgreSQL write-heavy workloads, you can opt into immutable storage
segments for C7 and standalone snapshots. Enable `segments: true` on the
Store. Each saved revision can reuse history, image,
ledger, and receipt bytes already held by that document. An encoded
history has a stable first fragment, so adding accepted public rows in
`finish` can reuse the first stored message.
[Migration](migration.md#optional-postgresql-segments) · [Load measurements](observability.md#optional-segmented-store)

In an offline PostgreSQL 17.4 probe, 64 paused cancellations per layout
retired a provisional turn after 200 accepted messages. Reusing the
validated history removed one decode under the CAS. The median CAS p95
was 43.26 ms inline and 40.19 ms segmented (before: 49.21 and 47.58 ms).
The control without retirement moved from 45.22 to 37.25 ms inline and
from 48.71 to 37.49 ms segmented. The targeted CAS wrote 491,603 B inline
and 8,253 B segmented per operation in both revisions.

To supervise a separate ETS inventory, add `{ExAgent.Store.ETS, name: MyApp.Snapshots}`
to your children and use `{ExAgent.Store.ETS, MyApp.Snapshots}` as the Store.
Call `ExAgent.Store.list_agent_snapshots(store)` with the resolved Store tuple
or a scoped descriptor. It returns `{:ok, snapshots}` with logical IDs for the
requested namespace. An empty successful list confirms that it has no agent
snapshots. A backend failure or unreadable snapshot returns `{:error, reason}`.
Valid continuation records belong to the continuation inventory.

### Browse conversation headers

Use the namespace from the authorized host scope. This API lists standalone
agent snapshots. Servers with `:continuation` write C7 records, so their
conversations are absent even when the run has completed. Each header contains
the logical agent ID, snapshot revision and UTC store update time. Load the
body when a reader opens the conversation.

```elixir
alias ExAgent.Store
store = Store.scoped(:ets, "docs-workspace")
{:ok, %{items: headers, cursor: cursor}} = Store.list_agent_headers(store, limit: 20)
if cursor, do: Store.list_agent_headers(store, limit: 20, after: cursor)
for %{agent_id: id} <- Enum.take(headers, 1), do: Store.load_agent_snapshot(store, id)
```

Keep each opaque cursor with the same store descriptor and namespace. The
default page size is 50, with an allowed range of 1–100. A nil cursor ends the
scan. It seeks by physical ID in ascending byte order, so deleting the boundary
row still allows the next page. A scan across requests sees concurrent updates
and can miss a new ID inserted before the cursor. A cursor grants no access.
On `{:error, reason}`, report the failed read. A malformed cursor returns
`:invalid_scan`. Page options are keywords and invalid options raise
`ArgumentError`. Custom adapters may implement the optional
`list_agent_headers/4` callback. Unmanaged ETS tables and adapters without it
return `:unsupported_store_capability`.

The supervised ETS owner updates a private ordered index when it accepts a
snapshot mutation. Write through the Store API. PostgreSQL maintains its
projection on the same database row, including writes from the older SQL
adapter. Its page query selects only the key, revision and timestamp, with one
lookahead row. Full snapshot inventories and point reads decode the snapshot
and verify its ID.
Apply [unified migration 1](migration.md#postgresql-snapshot-headers) before
using the page API on an existing table.

For chats with continuations, list the host's conversation rows filtered by the
authorized namespace. Store the chat ID and listing fields such as the title
on that row. Check ownership again on open and restore the Server with that
namespace and ID. The [generated Phoenix chat](recipes/framework-integrations.md#generate-a-phoenix-chat)
uses this pattern. Use `Continuation.list_runs/2` for an operator's run listing.

With eight snapshots each containing a 512 × 512 grayscale PNG, requesting
two headers transferred 201 bytes of PostgreSQL result fields, including the
lookahead, compared with 2,811,064 bytes for the full inventory. The fresh
reader retained 4,352 bytes versus 2,839,584 on PostgreSQL and 6,112 versus
2,839,472 on ETS. These figures count process memory plus distinct referenced
off-heap binaries after GC with the result live. They exclude database and ETS
storage, peak memory and transport framing. Reproduce with
`EXAGENT_HEADER_PROBE=1 mix test test/exagent/store/headers_test.exs` and the
test Repo connected to a local PostgreSQL database.

### Implement a custom snapshot Store

Implement the snapshot callbacks of `ExAgent.Store` and configure
`store: {MyStore, config}`. A scoped Store encodes the namespace in the ID.
Keep that ID verbatim when saving or loading. Round-trip Server snapshots with
`ExAgent.Server.Snapshot.serialize/1` and `ExAgent.Server.Snapshot.deserialize/1`.
Use `ExAgent.Session.Snapshot.serialize/1` and `ExAgent.Session.Snapshot.deserialize/1`
for the optional Session callbacks. The matching `validate/2` checks a snapshot
against its storage ID.

Use the bundled ETS or PostgreSQL adapter for atomic continuations.
Use `ExAgent.Continuation.get/3` with `diagnostics: true` for an authorized
read of the journal body. Its schema is internal.

Snapshots contain portable history, usage and metadata. The live model, tools,
credentials and closures come from the trusted template on restart. Strings can
still contain secrets introduced by your application; JSON portability is not
secret detection.

A tool returning `nil` stores JSON `null` in the history.

### Test a custom Store

Add `use ExAgent.Store.ContractCase` after `use ExUnit.Case` and any
`@moduletag` declarations. Return an empty, unscoped Store descriptor
as `:store` from the case's setup.

```elixir
defmodule MyApp.SnapshotContractTest do
  use ExUnit.Case, async: true
  use ExAgent.Store.ContractCase

  setup do
    name = __MODULE__.Snapshots
    start_supervised!({ExAgent.Store.ETS, name: name})
    {:ok, store: {ExAgent.Store.ETS, name}}
  end
end
```

For your adapter, start its test backend in setup and return
`{:ok, store: {MyApp.Store, config}}`. Allocate isolated storage per test and
release it with ExUnit supervision or `on_exit/1`. The same descriptor must
be usable by the test process and its concurrent tasks.

The suite checks snapshot contents, inventory, explicit deletion and namespace
isolation. It exercises stale and divergent revisions and exact retries
for agents and Sessions when the Store advertises `snapshot_cas: true`.
The agent tests also exercise concurrent collisions. Setup rejects an
atomic continuation declaration without the required callbacks. The suite
checks Session deletion when its callback is present. Header pagination runs when
`ExAgent.Store.list_agent_headers/2` supports the descriptor. A descriptor
without header pagination returns `{:error, :unsupported_store_capability}`.

For `list_agent_headers/4`, filter the stored physical IDs with
`Store.agent_key_in_namespace?(physical_id, namespace)`. Pass the ID
supplied to the snapshot callbacks before adding a backend-specific prefix.
Use `nil` to select unscoped keys. Sort and seek by the physical ID.

Test backend-specific TTL and failure recovery with your adapter's own tests.
Atomic C7 continuations use the bundled ETS or PostgreSQL adapter and their
separate suites.

## Handle a failed save

ETS and PostgreSQL advertise `snapshot_cas: true` for agent and session
snapshots. A save creates an absent key, advances the stored revision by one,
or acknowledges identical bytes. A competing revision returns
`{:error, :superseded}`. Snapshot mode detects this at save time, after any
model or tool effects. Restore the winning state and reconcile those effects
before deciding whether to submit new work.

The operation whose save is unconfirmed returns
`{:error, %ExAgent.CheckpointError{}}`, while the runtime keeps the new state in
memory. Until a save is confirmed, the runtime fences mutations with
`{:error, :checkpoint_pending}`.
`Server.checkpoint/2` and `Session.checkpoint/2` retry **storage only**: they
return `:ok` once the pending revision is saved, or the new
`{:error, %ExAgent.CheckpointError{}}`. They do not call the model, tool or
state-change function again.

A C7 Server can resume a newer exact ready revision of the same run
when the Store has fenced the Writer attempt behind the pending checkpoint.
The owner restores the confirmed journal and uses its recorded outcomes.
If the initial request commit or first claim lost its acknowledgement, pass
the exact ready revision to `Server.resume/3`. The owner verifies the
initial save receipt or the claim's journal position before acquiring a
fresh claim.

For a C7 PostgreSQL checkpoint with cause `{:store_migration_required, 4}`,
apply unified migration 1 and rebuild existing run headers before calling
`Server.checkpoint/2`. Server health and terminal events report the bounded
diagnostic `%{type: "store_migration_required", version: 4}`.
[Run header migration](migration.md#postgresql-continuation-run-headers)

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

## Erase a conversation and its branches

Authorize the request in the host and use the conversation's scoped Store.
Quiesce host writers for the family. Page through the inventory before
erasure to collect every conversation ID and the associated store references.

```elixir
alias ExAgent.Retention

{:ok, page} = Retention.inventory(store, id: conversation_id, limit: 50)
family_ids = for {:conversation, id} <- page.items, do: id
```

Repeat with `after: page.cursor` until the cursor is `nil`. Restart from the
first page if the inventory changes. Keep the requested ID and all
`{:conversation, id}` rows across the pages for host cleanup.
Map retained run, externally managed job and result references to the
authorized backends you pass to `erase/3`.

```elixir
{:ok, receipt} = Retention.erase(store, conversation_id, owners: remote_owner_pids)
```

The Store erases the whole family from any member ID. Add the relevant
`:jobs`, `:memory`, `:result_store` and `:eval` mappings to the call.
The `:jobs` receipt lists outcomes for the associations passed by the host.
The Store fence deletes internal follow-ups across the family and reports
their sorted IDs in the candidate `:follow_ups` entry. For two pending
follow-ups and no host job associations, the receipt includes these entries.

```elixir
Keyword.take(receipt, [:jobs, :follow_ups])
# => [jobs: [], follow_ups: [first_follow_up_id, second_follow_up_id]]
```

Check the per-store receipt for retained work, then retry after reconciliation.
After the primary Store confirms deletion, remove the host's conversation
rows for the collected IDs within the same owner scope. Use the retained
provider references for any provider-side deletion.
In a generated PostgreSQL host, supervised maintenance removes expired
finite tombstones while retained effects and permanent seals keep their fences.
See `ExAgent.Store.Postgres.Maintenance` for the child spec, sweep intervals
and failure telemetry.
[Erasure options and receipt](migration.md#erase-a-conversation-by-subject)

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
| `:lease_ms` | Positive recovery window in milliseconds. The live writer renews the claim about halfway through each window. |
| `:deadline_at`, `:active_time_limit_ms` | Optional UTC deadline and active-time budget. These limit execution time. |
| `:max_checkpoint_bytes` | Optional record limit, from 1 byte through the default maximum. |
| `:rehydrate_tools` | Optional `fun/1` that receives a map of the restored tool names to schema hashes and returns the tool list. |
| `:retain_failed_turn` | Candidate boolean, default `false`. Retain the failed root turn's available bodies within the checkpoint limit for authorized Eval capture. |

Any other key, a codec map with other keys, or a value of the wrong type
returns `:invalid_continuation_configuration` before the run reads or writes
the Store. A Store without atomic continuations, or with another durability,
returns `:unsupported_store_capability`.
`ExAgent.Server` builds the configuration of its own runs: its
`:continuation` start option takes the same map without `:store` and `:id`,
which come from the Server's `:store` and `:agent_id`. Supplying either key, or
a key the Server sets for its runs, raises `ArgumentError` for `:continuation`.
A `:model_codec` map missing `:dump` or `:load` names the missing key in that
error.

For Eval capture, `:retain_failed_turn` keeps the already journaled prompt,
model replies and tool returns in the failed record's diagnostic body. The
accepted conversation still rolls back. A withheld return or stream veto
keeps no rejected body. Restarting the owner preserves stored diagnostics.
A confirmed new turn replaces the previous execution journal. Erasing the
subject removes the journal once its effects can be cleared.
[Capture a persisted turn](testing.md#capture-a-persisted-turn-for-ci)

Agent, Flow, Composition and durable Jobs renew while the current owner holds
the claim. Renewals stop at the earlier of `:deadline_at` and `:expires_at`.
The first heartbeat is scheduled up to an eighth of the window before the
midpoint, based on the claim identity. After the first confirmed renewal,
the writer schedules each heartbeat at the midpoint of the new window.
Choose a window that covers Store latency and runtime scheduling delays.
The generated Phoenix chat uses 30,000 ms. A model request can run longer
while the writer keeps renewing. Use `:deadline_at` or the run's `:deadline`
to set a wall-clock limit.

The writer retries a renewal that the Store confirms did not commit, using
the same epoch and last confirmed horizon. Retries stop when that horizon
expires. An ambiguous acknowledgement stops renewal immediately.
`:continuation_lease_expired` means the current claim lost its lease.
`:continuation_lease_unconfirmed` means the writer could not confirm a
renewal and stopped using its claim. Both give
`hint: :recover_continuation_lease` on the `RunError`. Read `:lease_until`
with `Continuation.get/2` or `Server.continuation/2`. It is the stored
horizon in UTC milliseconds, or `nil` without a claim. The Store decides
when it has elapsed on its own clock. Recover then and reconcile any open effects.
For an interrupted Server turn, an operator can use `Server.abort/2` after
the stored horizon. A tool or other unconfirmed effect can still need
reconciliation before the queue can advance.
[Cancel and checkpoint](runtime-and-events.md#cancel-and-checkpoint)

PostgreSQL writes a compact lease row under the journal lock. In a local
PostgreSQL 17.4 probe, each of 500 active writers persisted 196 B of JSON
in one lease row per heartbeat. The journal, fragments and receipts
retained their bytes. With a pool of 32, the first burst took about 91 ms
at p95 and wrote 366–503 kB of WAL. The warm burst took 41–52 ms at p95
and wrote 120–178 kB.
[Integrated load repeat](observability.md#continuation-lease-renewals)

In the wave 26 offline budget comparison, 32 pooled connections handled
both checkpoints and reservations. At 64 simultaneous `Server.resume/3`
calls, p95 was 565–585 ms without budget and 583–610 ms with budget.
At 256 it was 2.47–2.57 s without budget and 2.46 s with budget, with
`queue_target: 1_000` in both arms. At 50 ms one burst at 256 dropped 66
checkpoint checkouts without budget. A pilot also dropped checkouts
with budget. [Per-attempt measurements](models-and-limits.md#reserve-a-shared-spend-budget)

If a limit, deadline or provider quota refuses the first request of a claimed
agent, inspect `RunError.reason` and `error.partial.continuation`. The record
stays claimed even with an empty effects journal. Instructions, model
preflight, capability hooks and host codecs can already have run. Reconcile
their effects before explicitly recovering the expired lease and deciding
whether to resume.

A confirmed fatal tool failure can close the root agent turn and release
its lease before returning. The Store records `:failed` with the existing
effect evidence. An unresolved effect or an open deferral still needs the
ordinary recovery path.

For a workflow step, only the sequence owner or the registered live Flow
branch for the current attempt can certify its admission refusal. The
Writer also checks the step cursor, earlier effects and worker drain.

### Reset history after a failed turn

`Server.reset/2` clears the conversation and the opt-in
`failure_evidence` body. The execution journal can still contain prompts and
tool returns in model request data and arguments in tool intents. C7 keeps
that evidence until the next confirmed turn replaces the journal or the
record is erased. Effects awaiting reconciliation or acknowledgement can
prevent either operation. Read the journal only with host-authorized diagnostics.

```elixir
:ok = ExAgent.Server.reset(server)
{:ok, %{record: record}} = ExAgent.Server.continuation(server, diagnostics: true)
Map.has_key?(record["execution"]["progress"], "failure_evidence")
# => false
```

### Bind guardrails to a continuation

Put pure decision functions in each agent's `:capabilities`. C7 binds the
origin's stream, tool and output guards to the continuation's `:policy` ID and
version, ordered guardrail stages and names, and stream limits. A destination's rules
use its `Handoff.new/1` policy reference when supplied. Stream, tool and output
checks from earlier phases still apply in order. Give changed callback
code or captured settings a new policy version. Resume a pending run
with the definitions and policies that created it. A mismatch returns
`:continuation_guardrail_policy_changed` before a claim or a model codec call.

Use `Continuation.get/2` to choose what to load in a resume worker. The
details contain the saved `:definition`, `:policy` and `:handoff_policies`
from one revision. Each configuration reference has string keys `"id"`
and `"version"`.
`:handoff_policies` maps guarded destination paths such as `"returns"` or
`"returns/refunds"` to their references. It is empty for runs without
bound destination rules. For `:ready` and `:approved` the same read supplies
the exact resume reference as `:continuation`. Completed, failed, cancelled
and expired workflows also have a reference for a terminal read.
`Server.continuation/2` exposes the same details for its agent runs.

Keep the configured agent, its destination policies and the matching
continuation binding in a trusted catalogue.
[Deploy with open continuations](#deploy-with-open-continuations)

An approved tool edit goes through schema validation and the tool-input
guard before the dispatch intent. A veto creates a `:not_executed` return.
For output guards on tools, C7 records the raw effect before the result hooks.
It certifies the checked return in the finalization CAS. If the guard trips,
the public receipt keeps the effect status and shows a fixed notice with
`content_withheld: true`. Reconciliation and deferral
supply confirm the effect and leave its returned data subject to the guard.
For a supplied result, the first claim after its own receipt can run the
result hooks before the guard.

Recovery can recheck a retained raw value when the run has no result hooks.
If a hook's checked result is unavailable, the receipt stays confirmed and
the run fails with `:continuation_guardrail_control_unconfirmed`. An already
finalized guard verdict is recovered from the journal.

The final output check receives the value after validation. `finish`
certifies the decision and, on success, saves any bounded accepted chat row
in the same revision. A settled veto ends the run with status `:failed`.
The snapshot retains the previously accepted history and the journal
retains the confirmed effects. If another effect is uncertain or deferred,
resolve it before the failed run can close. A lost `finish` acknowledgement
can be recovered by retrying that exact checkpoint.

A stream veto closes its owned model intent in the same `finish` CAS that
saves the failed state and qualified usage. The record stores a certificate
and preserves earlier confirmed tool effects. It keeps the prior accepted
conversation history. The certificate contains a window hash and policy
evidence. An interrupted run before that CAS follows the usual model
reconciliation path. The application can still see reviewed text in live
events up to the point of the veto.

### Recover a persisted handoff

A catalog-enabled Frame 3 keeps the authorized transfer and its batch
evidence under the same run identity. The handoff transition binds the
destination's policy and audio grant. The input certificate covers the
bounded view, including any selected clips. If the transition committed,
recovery reuses that view and decision. An input
veto closes the run as `:failed` without a destination request and with
the source batch's confirmed receipts intact. A pure input check can run
again if its transition never committed.

Recover an expired owner and resume the same run. Resolve pending
decisions or uncertain calls before resuming the original batch. An
interrupted result hook in a transfer batch can fail with
`:continuation_handoff_control_unconfirmed`. The record keeps the confirmed
raw effect and the recovery path never calls that tool or hook again.

The origin and each destination use the run's trusted model codec, with
their own model templates. Keep those templates and the catalog available
for active records. Grant changes reject resume as catalog changes. The
journal retains the view's audio bytes for recovery, subject to checkpoint
size limits and host storage retention. On a resumed Server, later turns
still start from the origin's saved model state. Existing Frame 3 handoffs retain their saved
policy on read. When the Server uses a definition catalogue, adopting settled
history under a new definition is an authorized operation. The optional
segmented PostgreSQL store uses the same transition and receipt.
[Handoff setup](coordination.md#let-a-model-hand-off-the-turn)

## Use persisted approval

Run `EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/supervised_approval.exs`
from the checkout. The example builds a Test model codec, submits a keyed
turn, and reactivates the conversation before reading the receipt and review
inbox. It approves the call, resumes the reserved run and prints both IDs.
[Example source](https://github.com/akorda-software/exagent/blob/main/examples/supervised_approval.exs)

A tool marked with `requires_approval: true` pauses for review even when
the run's permissions allow the call. A deny still prevents dispatch. Restore
the same tool definition and review flag to resume the approved call.

The run retains its original permission floor, including
[argument rules](tools-and-output.md#match-permissions-against-tool-arguments).
The resume worker applies the floor even when its options omit `:permissions`.
If an explicit permission rule requested approval, the inbox item and its
`:approval_requested` event entry carry the same `:permission_rule` reference.
Use `ExAgent.Permissions.match_rule/3` to correlate the reference with the
trusted policy. The event carries the reference without the arguments or
patterns. Older requests and approvals triggered by a default or the tool
itself can have an empty rule reference.

ExAgent checks the names and schemas of the agent's declared tools before
opening a continuation. If this check fails, correct the definition and retry
with the same ID.

For versioned agents and standalone tools that survive a restart, commit the
approval and queue wake in the same host Repo transaction. Save the
`:continuation` from the decision reply in the job and pass that reference to
`Server.resume/3` after commit. A delivery with a stale reference fails with
`:continuation_conflict` before dispatching the approved work. A persisted
deadline can expire an approval before the
job ID expires. MCP rejects a tool that requires a deferral inbox before it
asks the operator for approval. See the
[durable Oban job API](recipes/continuation-jobs.md#durable-background-agents-and-tools-with-oban).

For a local browser walkthrough with LiveView, Oban and PostgreSQL, run
`bash examples/approval_demo/run.sh` from the checkout. It edits one call,
denies another with a message and supplies a deferred result after a restart.
The
[restart walkthrough](https://github.com/akorda-software/exagent/tree/main/examples/approval_demo)
includes prerequisites and expected results.

Authorize access to the execution, then call
`ExAgent.Continuation.pending(store, id)`, the run's review inbox. It returns
`%ExAgent.Continuation.ApprovalRequest{}` items for undecided tool calls and
`%ExAgent.Continuation.DeferredCall{}` items for deferred ones (see
[Defer a tool call](#defer-a-tool-call)), all read from one revision. Each
request carries the tool name and arguments to review. Keep it in trusted
server state. On a click, pass the **same** request to
`ExAgent.Continuation.decide(store, request, decision, actor: actor, authorize: authorize)`.
The items of one read can be decided in any order; the run becomes ready when
every item is resolved.

```elixir
alias ExAgent.{Continuation, Store}

config = %{
  store: Store.scoped({Store.ETS, :approvals}, "workspace-a"),
  id: "order-42",
  durability: :ephemeral,
  expires_at: nil,
  lease_ms: 30_000,
  definition: %{"id" => "support", "version" => "1"},
  policy: %{"id" => "support", "version" => "1"},
  model_ref: %{"id" => "support-model", "version" => "1"},
  model_codec: codec
}

# A `requires_approval: true` tool pauses the run before it executes.
{:ok, %{status: :paused}} = ExAgent.run(agent, "Refund order 42", continuation: config)
{:ok, [request]} = Continuation.pending(config.store, "order-42")

# Return {:ok, actor_id} to record the decision; anything else is unauthorized.
authorize = fn actor, _operation, _target -> {:ok, actor} end

{:ok, %{status: :approved, continuation: ref}} =
  Continuation.decide(config.store, request, :approve, actor: "alice", authorize: authorize)

{:ok, %ExAgent.Result{status: :succeeded}} = ExAgent.resume(agent, ref, continuation: config)
```

The authorizer receives the host's `:actor`, the operation (`:approve`,
`:edit`, `:deny`, `:cancel`, `:supply_result`, ...) and a target that
describes the stored run and item (`:run_id`, `:call_id`, `:tool_name`,
`:original_args`, `:args`, ...). The target is read from the record, never
from fields of the request, so a policy can trust it.

Every administrative call returns the same reply,
`%{status, revision, replayed, continuation, pending}`. When the write made the
current revision ready, `:continuation` is the reference to resume with the
trusted template and resume options. It replaces the reference from the pause.
`:pending` counts the items still open.
Pass the full v1 reference to resume. A stale or invalid reference gives
`:continuation_conflict`. A matching revision whose state cannot resume gives
`{:continuation_not_ready, status}`.
Pass `diagnostics: true` to also receive the stored `:record` and `:receipt`,
whose fields are not a compatibility contract. Read evidence from `get/2`
instead: its `:effects` list one typed entry per journaled effect, without
arguments.

Administrative calls raise `ArgumentError` for malformed lists and unknown,
duplicate or missing keys before loading the record or calling the authorizer.

`Server.pending/1` and `Server.decide/4` read and decide the inbox of a
Server's own continuation. `Server.decide/4` returns
`{:error, :result_unconfirmed}` if the call exits before the reply, and the
decision may already be stored. For a lost acknowledgement, repeat the same
request and decision: the Store replays the original receipt
(`replayed: true`). If the request is unavailable, read `get/2` or `pending/2`
before deciding again.

The host can enable OpenTelemetry links between confirmed pauses and the next
attempt. The pause CAS records two validated span identifiers. The resumed
worker uses its own tracing context. [Trace configuration](observability.md#link-paused-and-resumed-attempts)

### Review decisions

A request's `:decisions` lists what it accepts:

| Decision | Effect |
| --- | --- |
| `:approve` | The call runs with the model's arguments. |
| `{:approve, args: map}` | The call runs once with the accepted arguments. Pass the offered `ExAgent.Tool` as `tool:` or supply `catalog:`. |
| `:deny`, `{:deny, message: text}` | The call returns `:denied` with the message (1 to 4096 bytes; by default "The reviewer denied this tool call.") and the model continues. |
| `:cancel` | Stops the run, like `decide(store, id, :cancel, opts)`. |

`:cancel` applies to the run, so `:decisions` does not list it and every
request accepts it while its approval is still in the current run. The
per-call decisions are `[:approve, :edit, :deny]` for agent runs and for a
Composition or Flow step's Plan checklist when the step has neither a tool-input
guardrail nor a capability exporting `before_tool_call/3`. With either check,
the reviewer can approve the persisted, prepared arguments or deny the call.
A preparation veto prevents the approval request. Resume dispatches approved
arguments without repeating the hook. Other workflow approvals offer
`[:approve, :deny]`. The stored record decides,
whatever a request struct claims. Another decision returns
`{:error, :unsupported_decision}`.
An edit must use a tool with the request's name and schema fingerprint
(`{:error, :tool_mismatch}`) and arguments that pass its validation and the
run's `max_payload_bytes` (`{:error, {:invalid_args, errors}}`); nothing is
written in either case. The model's tool call in the history is not
rewritten: the model sees the result of the edited call. The authorizer
receives `:edit` instead of `:approve`, with `:original_args` and `:args` in
its target, so a policy can approve without allowing edits.
An edit that reaches a different winning rule leaves the request pending
and returns `{:error, {:permission_rule_changed, %{permission_rule: rule}}}`.
The diagnostic names the edited rule, or `nil` for a default. Review the
original call or request a new submission under the effective rule.
In a root C7 run with a tool-input guard, approval records the reviewed
arguments. Resume checks those exact arguments before writing the intent.

A denial is per call. To stop the whole run, use `:cancel`. A request that no
longer matches the record returns `{:error, :stale_request}`, including a
`:cancel` through a request read in an earlier run. One from another record
lifetime returns `{:error, :record_mismatch}` and an item already decided
`{:error, :decision_conflict}`. A decision past the run's deadline returns
`{:error, :expired}`, and one on a run that is no longer pending
`{:error, :invalid_transition}`.

### Automate a persisted approval

A host worker can review a pending `ApprovalRequest` using
`ExAgent.Judge.Approval`. The same classifier can construct a live callback
with `ExAgent.Judge.approver(classifier: classifier)` or a live output
validator with `ExAgent.Judge.output_validator(classifier: classifier)`.
Use `"allow"` and `"deny"` labels and optionally `"ask"` for abstention.

```elixir
alias ExAgent.Judge.Approval

authority = [actor: reviewer, authorize: &MyApp.Approvals.authorize/3, catalog: catalog]

with {:ok, review} <-
       Approval.review(store, request, authority ++ [classifier: classifier, version: "2"]),
     {:ok, reply} <- Approval.commit(store, review, authority) do
  reply.continuation
end
```

The authorizer handles `:review` before inference and `:approve` or
`:deny` at the decision CAS. Return the same reviewer ID both times.
Supply the catalogue for the deployed definition versions at both stages.
An unavailable or incompatible version leaves the request pending.
The reviewer sees the stored tool name and arguments. It uses a separate
usage budget for inference. `Approval.usage/1` exposes the qualified review
usage. Text judges take `:model` and `:policy` in place of `:classifier`.

Keep the request and review server-side. If acknowledgement of the commit
is lost, retry `commit/3` with the same review or check the Store with
`evidence/2`. A review error or abstention leaves the request available
for a host decision. Resolve an unconfirmed inference explicitly before
starting another review. Run at most one reviewer per pending item.
The ordinary resume path uses the confirmed approval and its original
arguments, or returns the fixed denial message. Reviewer explanations
stay outside the journal.

### Defer a tool call

Set `requires_deferral: true` on a tool whose callback needs an inbox for
its result. ExAgent checks the selected tool after validating its arguments
and before approval, dispatch intent and callback. A root agent, Server
or delegated child with a Frame3 continuation can execute it. A volatile run
or a Composition/Flow leaf rejects it with `{:tool_requires_deferral, name}`
and a `:not_executed` return. A Server snapshot store alone is insufficient.
The same check applies when consuming a stream.
PostgreSQL checks the timer index before starting a root with a declared
deferral tool and before dispatching such a tool. When the journal confirms
that a delegated tool was refused before dispatch, the parent receives the
bounded rejection cause in `RunError.reason`, such as
`{:store_migration_required, 7}`. Apply unified migration 1 to enable deferral
tools. [PostgreSQL timer setup](migration.md#schedule-durable-timer-deferrals)

A tool whose work continues outside the run (a render job, a form a person
fills in) returns `{:defer, meta}` or `{:defer, meta, kind: :input}`. A durable
agent run pauses; `pending/2` lists the call as a `%DeferredCall{}` with the
tool name, arguments and `meta` (for the host, never the model). When the
result arrives, record it without running the callable again:

```elixir
ExAgent.Continuation.supply_result(store, call, {:succeeded, %{"url" => url}},
  actor: actor,
  authorize: authorize,
  tool: tool
)
```

The status is `:succeeded`, `:failed`, `:denied` or `:not_executed`. For
a declared multimodal tool, a successful value can be `%Tool.Content{}`.
Resume with the reply's `:continuation`. A result schema is checked after
the resume's result hooks. A mismatch gives the model a fixed `:tool_error`
and keeps the effect confirmed. A different result for the same call returns
`{:error, :decision_conflict}`; repeating the same item and result replays
the original receipt, even after other items of the inbox were decided.
A result past the run's deadline returns `{:error, :expired}`.
`Server.supply_result/4` does the same for a Server's continuation.

An oversized value returns
`{:error, {:invalid_result, {:retention_limit_exceeded, details}}}` with
`details.boundary` set to `:tool_return` or `:checkpoint`. An overflow of
the journal's hard limit returns `{:error, {:invalid_result, :record_limit}}`.
The request remains pending at the same revision. Supply a smaller value or
a reference the tool can consume. For the checkpoint estimate the Store uses
the paused writer's limit, the persisted batch and the writer's next model
outcome reservation. The estimate precedes result hooks, context preparation
and future replies. A resumed writer still applies its own limits as it
advances. For older pauses saved without a writer limit, the return slot
and the Store limit apply when supplying the result.

A delegated Frame3 approval or deferral appears in the root inbox. Keep the
item for the root conversation and use its `:definition` to resolve the
child's tool. The candidate `:delegation_path` lists each parent invocation
and child run from the root to the requesting agent. The authorizer receives
the path from the stored record, and Recovery supplies the child's definition
and policy for `:wake_timer`. After the last decision, resume the root
reference to continue the same child. The runtime checks the delegation
against current permissions and the stored approval and call binding before
advancing the child. A revoked delegation with an unfinished child fails
with `:execution_uncertain`. The child's committed returns and model replies
remain available after an owner loss, and unconfirmed dispatches require
reconciliation.

A deferred call in a batch whose other call ended uncertain is listed by
`pending/2` once that call is reconciled: the reconcile reply reports
`:pending` and the supplied result makes the run ready.

The default `kind: :external` means the outside work may have effects:
cancelling or expiring the run leaves it `:uncertain`, and a supplied result
still confirms it. The run then ends `:cancelled` or `:expired`, with no
continuation and no effect retry; it never becomes ready again. Past the run's
deadline, resolving the last uncertainty with nothing left open also ends the
run `:expired`. `kind: :input`
only waits for data, so cancelling ends cleanly.
`kind: :timer` waits for a host result until its UTC millisecond `:wake_at`.
It requires `requires_deferral: true`. Either order of the timer options is
valid. The conversation remains paused while the timer waits.
`Server.chat/3` returns `{:error, :continuation_pending}` during that wait.
Cancelling closes the local wait. When the timer elapses and the run resumes,
the model receives a `:not_executed` result with the text “The deferred timer elapsed.”
Send a regular typed result for an early signal. A timer rejects an MCP input payload with
`{:error, {:invalid_result, :input_not_supported}}`.

With the default `requires_deferral: false`, a callback can still return an
external or input deferral dynamically. If its run cannot accept that return,
the effect is already unconfirmed and needs reconciliation. A volatile run
reports `{:deferral_unsupported, name}` and `:unknown`.

A Frame 3 child records a declared rejection as a confirmed `:not_executed`
receipt with a `pre_dispatch` intent payload. The enclosing delegation can
still return `:execution_uncertain` because Frame 3 cannot certify a failed
child terminal. Frame 10/11 workflow leaves persist the rejection as a host
decision. Reading their failed workflow again yields `{:workflow_failed,
portable_error}` with the code `"tool_requires_deferral"`.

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
3. Read the pending tool requests using `ExAgent.Continuation.pending/2`.
4. Authenticate the actor and persist the exact decision with `decide/4`.
5. If the reply has a continuation, enqueue a wake-up. With a shared PostgreSQL Repo,
   commit both writes together as shown in [Queue delivery](recipes/framework-integrations.md#queue-delivery).
6. Inspect the same record, then resume its approved cursor with the trusted template.

An approval binds the record lifetime, approval ID and payload hash.
The host's `authorize` callback establishes authority; the prompt cannot approve
itself. A decision changes data and does not execute the tool. While the record
exists, a duplicate job reads its current state. Once a terminal record is
pruned, the queue recipe treats its ID as new and can repeat earlier effects.
Keep the record through the last possible delivery, including manual retries.
To prune earlier, retire the queue reference in durable host state and let
deliveries already admitted finish before deleting the record.
`Continuation.prune_page/4` chooses a delete ID unused in the revision it
reads. If another writer changes the record before deletion, inspect the
per-record outcome in `:items` and scan again for the current revision.
Resume a prune page with the same cutoff and actor.

### Schedule a reminder without pausing the chat

For conversations with C7 enabled, add candidate `ExAgent.Tool.FollowUp` tools
to the agent definition. Supervise Recovery alongside the Conversations
manager. The tools and the manager use the same scoped Store.
[Generated Phoenix chat](recipes/framework-integrations.md#schedule-follow-ups-in-the-generated-chat)

```elixir
tools = ExAgent.Tool.FollowUp.tools(store, max_pending: 8)

{ExAgent.Continuation.Recovery,
 store: store,
 actor: :system,
 authorize: &MyApp.Agents.authorize/3,
 follow_ups: [conversations: MyApp.Conversations]}
```

Authorize `:deliver_follow_up` for the system actor and the current
conversation identified by the target's `:namespace` and `:id`. Use
`:run_options` within `:follow_ups` to supply trusted per-turn dependencies
or permissions. PostgreSQL needs [unified migration 1](migration.md#enable-scheduled-follow-ups).
With ETS, pending jobs survive conversation owner restarts while the Store
owner lives.

`schedule_follow_up` takes an ISO 8601 `due_at` with an offset and a
`topic`. The default window is one second to 30 days from the Store clock.
`list_follow_ups` and `cancel_follow_up` are scoped to the current conversation.
Use `ExAgent.Jobs.Durable.FollowUps.list/2` from the host to inspect the
pending jobs and their `retry_at` values. Scheduling from a turn opened by
a job notice requires `:allow_chaining`. This includes notices from
scheduled follow-ups and background Jobs, including resumed turns.

The conversation accepts other turns while a follow-up waits. A due job
opens a new turn once the conversation is idle and uses its usual tenant
Budget. Recovery restores a stopped owner with `create: false` and can
retry submission until the Store commits the turn start. Concurrent or
late submissions of the same reference open at most one turn. Configure
`:on_ready` and authorize `:resume` to resume a committed start that lost
its owner before dispatch. Any subsequent uncertain effect follows C7
reconciliation.

The new turn receives a `%ExAgent.Message.Part.JobNotice{follow_up: topic}`.
The candidate `:follow_up` field is `String.t() | nil`. It contains the
saved topic for a scheduled follow-up and is `nil` on other job notices.
Append a callback like this to the `Models.Test` script at the request that
will receive the notice.

```elixir
alias ExAgent.Message.Part.JobNotice

follow_up_reply = fn messages, _params ->
  %JobNotice{follow_up: topic} =
    Enum.find(List.last(messages).parts, &is_struct(&1, JobNotice))

  "Reminder: #{topic}"
end

model = %ExAgent.Models.Test{script: [follow_up_reply]}
```

If a follow-up fails before dispatch, for example when the tenant Budget
is exhausted, the Server publishes `:run_failed`, settles the turn and
accepts user sends. The follow-up has been consumed. For a failed model
request with an unconfirmed result, the Server stays blocked. The host can
reconcile it through C7 or abandon that turn with
`Server.abort_run(server, run_id)` and send a new user turn. Read the
`run_id` from the failure event or `Server.continuation/1`. If a tool
effect is still unconfirmed, reconcile it before sending again.

Use `Server.abort(server, cancel_follow_ups: true)` to cancel current work
and clear the conversation's pending jobs. The host can clear pending
jobs even with the owner stopped using `ExAgent.Jobs.Durable.FollowUps.cancel_all/2`.
`Retention.inventory/2` includes the pending references as `{:job, id}`.
Subject erasure returns IDs removed across the family in `receipt[:follow_ups]`.

#### Schedule reminders with a host queue

In the tool, insert a host Oban job with `scheduled_at: due_at` and return
a successful “Reminder scheduled” result after the insert is confirmed.
Save the original due time, conversation ID and namespace in the job.
Deduplicate the insert with the durable tool's `ctx.idempotency_key` so its
reconciler can find the scheduled job by that key.

At delivery, reauthorize the target against the host's current conversation
row. The example gives the job one day from its original due time to submit
the same logical turn.

```elixir
key = {namespace, conversation_id}
admission_key = {due_at_ms + :timer.hours(24), "reminder/#{job.id}"}
opts = Keyword.put(MyApp.Agents.run_options(namespace, :turn), :idempotency_key, admission_key)

ExAgent.Conversations.call(
  MyApp.Agents.Conversations,
  key,
  &ExAgent.Server.send_message(&1, reminder_prompt, opts),
  create: false
)
```

Reuse that key and input on Oban retries. A confirmed admission completes
the delivery. Snooze a temporarily blocked conversation within the same
window. Cancel delivery if the authorized conversation was erased. If its
admission is still unconfirmed when the key expires, reconcile it through
the host. A C7 timer is for a result or deadline within the current turn. Use
an Oban reminder for a new turn at a calendar time. Use
`ExAgent.Jobs.Durable` for independent agent work on its own continuation and
read `Job.retry_at` to know when the waiting job is eligible to resume.
[Queue delivery](recipes/framework-integrations.md#queue-delivery)

## Recover uncertainty explicitly

### Find work across runs

An operator authorized for a namespace can call
`ExAgent.Continuation.list_runs(store, status: :pending, limit: 20)` to
discover agent executions waiting for human decisions. Use `:uncertain` to
find executions awaiting reconciliation. The result is
`{:ok, %{items: summaries, cursor: next}}`. Each summary carries the logical
ID, current status, revision, update time in UTC milliseconds, and the
number of open approvals and deferred calls (`:pending`). There is one
header for the current execution of each logical ID in the namespace.
Successive chat turns reuse the conversation ID and replace its current
execution. `Continuation.get(store, id)` returns that execution's `:run_id`.
For an audit history of confirmed turns, record each confirmed terminal in
the host using the namespace, logical ID and run ID.

A record status (`:pending`, `:ready`, `:completed`, `:failed`, `:denied`, `:expired`,
`:cancelled` and others) describes the stored record's lifecycle; a run's outcome
is the `ExAgent.Result` status, `:succeeded`, `:paused`, `:failed` or `:cancelled`.
Follow a non-nil cursor by passing
`after: next` with the same filter, including when the returned list is empty.
`list_runs/2` and `prune_page/4` take keyword options (`:limit` 1–100, `:after`,
and `:status` for `list_runs/2`) and raise `ArgumentError` for an unknown key or
an invalid value.
Keep opaque cursors in host state. Pass the complete value to the same
Store, namespace and query. The page size may change. A malformed or
mismatched cursor returns `{:error, :invalid_scan}`.

PostgreSQL applies the limit within the namespace in physical key order.
Standalone snapshots and status filtering can produce an empty page with
a next cursor. ETS and PostgreSQL read the versioned header committed at
each C7 revision. ETS readers skip a key deleted during the scan and can
read while the writer is busy. The LiveDashboard run list uses the same page.
PostgreSQL writes and pages report `{:store_migration_required, 4}` when the
SQL 4 header column or index is missing. Apply unified migration 1 and rebuild
existing headers. A page reports `:run_header_missing` when an existing
journal needs its header rebuilt.
[Run header migration](migration.md#postgresql-continuation-run-headers)

In private PostgreSQL 17.4 on 2026-11-26, a page of 16 from 48 runs with
128 KiB of snapshot payload per run returned the following. Both paths used
the same key range and one lookahead row. Latency is end-to-end p95 over 40
warm pages per path, including the schema check for header pages.
Bytes and buffer counts describe the page query.

| Layout | Bytes per page, journal → header | p95 ms, journal → header | Shared buffer hits, journal → header |
|---|---:|---:|---:|
| Inline | 2,254,608 → 2,618 | 37.925 → 2.702 | 338 → 2 |
| Segmented v3 | 2,255,152 → 2,601 | 39.362 → 4.012 | 1,190 → 40 |

The November 26 rerun measured a header page p95 of 1.24 ms inline and
1.35 ms with segments. The selected bytes and shared buffer hits matched the
table.

The buffer counts come from a warm `EXPLAIN (ANALYZE, BUFFERS, SERIALIZE BINARY)`
page and include result serialization. From a source checkout, reproduce
against a disposable PostgreSQL 17+ on loopback with
`EXAGENT_OFFLINE=1 MIX_ENV=test EXAGENT_PG_PORT=<port> mix run test/support/continuation_header_probe.exs`.

Multiple operators can discover the same work. After selecting an ID, load
fresh requests with `pending/2` or inspect `get/2` for the current
recovery evidence. Use `ExAgent.Continuation.get/3` with `diagnostics: true` to include the
raw stored body under `:record`. `Server.continuation/2` has the same option.
Point reads, decisions and restoration validate the journal. Use Doctor's
explicit `--check-run-headers` to verify the projection against stored journals.
Doctor reports the namespace and logical ID of the first journal missing a
header.
Use `:executing` to find claimed records with an unresolved
intent or an admitted host callback whose outcome is unconfirmed. This includes
Flow selection and merge and durable tool preparation and wrapping. The status
can outlive a worker, and the callback may still have been waiting for its
admission acknowledgement. An expired lease can appear as `:claimed` or
`:executing` until the host explicitly recovers it.

While a run is `:executing`, inspect its intents in the `:effects` of
`get/2`. After recovering the claim, read `get/2` again.
An `:uncertain` agent run, Composition or Flow can offer retry bindings for the
new revision.
A model intent needs its saved request data to appear in `:retryable_effects`.
The retry decision checks authorization, the captured request, expiry and capacity.

### Deploy with open continuations

Keep old and current definitions available in the trusted application.
Use a new reference when changing an agent's tools, policy, model or
callable behavior. Each binding supplies `:definition`, `:policy`,
`:model_ref` and `:model_codec`.

```elixir
catalog = ExAgent.Catalog.new([
  {old_binding.definition, old_agent, old_binding},
  {current_binding.definition, current_agent, current_binding}
])

runtime = %{store: store, id: ref.id, durability: :durable, lease_ms: 30_000, expires_at: nil}
ExAgent.resume(catalog, ref, continuation: runtime)
```

Pass the exact continuation reference returned by approval or authorized
recovery. Resume verifies it and selects an entry using the saved definition,
policy, model and handoff policy references. The usual frame and tool checks
still apply. An absent entry reports `{:definition_unavailable, ref}`. A
changed binding reports `{:definition_incompatible, field}`.
`ExAgent.resume_stream/3` accepts the same catalogue. Configure a Server
with its current agent and continuation and pass the catalogue as
`:catalog` to restore previous open versions. Pass
`catalog: catalog` to `Continuation.decide/4` to verify the saved leaf and
tool before committing an approval or edit. An unavailable old version
leaves the approval pending. Authorized cancellation remains available.
The Server's configured `:catalog` takes precedence for approvals and edits.
Pass `:catalog` to `Judge.Approval.review/3` and `commit/3` to validate the
same saved definition in automatic reviews.

For model reconciliation or retry, pass `catalog: catalog` in place of
`:agent` and `:continuation`. The operation resolves the effect's saved leaf.
Custom Recovery policies can return the same option for either action.
Use the same catalogue as `:delegate_definitions` for static workflow
delegates or as the worker's `:catalog` for durable Jobs.

Before deploying, use `Catalog.fingerprint/1` to derive an agent reference
from its definition and binding. In a generated chat, record the active
reference with `mix exagent.catalog.lock` and verify it with the generated
test or Doctor's `--check-catalog-lock`. Keep earlier locked versions in
the catalogue. The generated Oban worker eventually cancels deliveries
whose versions remain absent and keeps the C7 approval available.
[Deployment steps](migration.md#lock-durable-agent-definitions-before-deployment)

After stopping admissions to a version, call
`Continuation.census(scopes, include_closed: true)` with the trusted chat,
workflow and Jobs scopes. Use `Jobs.Durable.store/1` to get each Jobs scope.
`:groups` counts records by kind, definition, policy and model, with a
`:statuses` breakdown. A record contributes once to each distinct group.
The scan reads journal headers and can see writes between pages. Check queued
Jobs that have yet to create a journal. A nonzero `:unclassified` count
means a custom Store supplied summaries without saved version references
and the groups have incomplete coverage. On a bundled Store,
`:run_header_missing` calls for a backfill. Use Doctor's
`--check-catalog` to identify missing bindings.
[Run header migration](migration.md#postgresql-continuation-run-headers)

For settled chat history, stop the old owner and read the current
`:record_id` and `:revision` from `Continuation.get/2`. Authorize adoption
with the same actor and operation ID rules as other administrative decisions.

```elixir
Continuation.adopt(store, id, catalog,
  definition: current_binding.definition,
  record_id: saved.record_id,
  revision: saved.revision,
  operation_id: adoption_id,
  actor: actor,
  authorize: &MyApp.Authorization.authorize/3
)
```

The authorizer receives `:adopt` and the requested binding. The receipt
retains the original snapshot and effect journal, and the census now counts
the adopted binding. Open a fresh Server using the adopted configuration and
`:catalog`. Startup reports a missing catalogue as
`{:error, {:restore_failed, {:adopted_definition_requires, :catalog}}}`.
Its next turn starts with accepted history and the new model. Pending work,
unresolved effects and unanswered tool batches must be settled first.

### Supervise recovery for a namespace

Add `ExAgent.Continuation.Recovery` to the host's supervision tree after the
Store. Supply the trusted scoped Store and the host's continuation authorizer.
The default policy revokes expired claims and makes one decision per visit.
This example uses the default model behavior and supplies a trusted lookup
for tools that declare a reconciler.

```elixir
child =
  {ExAgent.Continuation.Recovery,
   store: store,
   actor: :system,
   authorize: authorize,
   policy:
     ExAgent.Continuation.Recovery.Policy.default(
       resolve_tool: &MyApp.Tools.resolve_recovery_tool/1
     )}
```

The worker visits one page of uncertain runs, expired claims and elapsed
timer deferrals per interval. The Store seeks candidates by scope and
effective horizon using its own clock. The worker reads their current
journals. The Store rechecks the horizon during the authorized CAS.
Each mutation binds the exact run revision, action and recovery policy
version. Replicas can observe the same work and replay a confirmed receipt.
To supervise several namespaces with one worker, pass the unscoped Store
and `namespaces: ["tenant-a", "tenant-b"]` or a zero-arity function
returning trusted namespaces. It visits one page in each namespace per
rotation and keeps their positions independently. Size the interval for
the number of namespaces and pages it needs to visit. PostgreSQL needs
the recovery index included in unified migration 1. ETS maintains the index
under its owner. If a PostgreSQL table has pending timers and lacks the
SQL 7 index from unified migration 1, sweep reports `%{reason: :store_migration_required, version: 7}`
in `:issues` and continues recovering other candidates in the namespace.
[Store migration](migration.md#index-postgresql-recovery-candidates)

Version 1 of the default policy closes model-only uncertainty as
`:cancelled`, preserving its intent and unknown usage. Use `model: :leave`
for review or `model: {:retry, resolver}` to accept possible duplicate
provider spend for one linked retry. A declared read gets at most one
linked retry. A write needs a declared reconciler, a matching tool returned
by the resolver, and an outcome confirmed by the external service. Other
effects stay in the recovery inbox. Pass a catalogue in place of either
resolver to select the saved effect's definition. Resolver functions receive
the trusted `:namespace` and the saved `:effect` metadata. For custom
decisions, pass `policy: Policy.new(reference, decide)`. A custom policy can
also supply confirmed model evidence.

Set `:on_ready` to schedule conversation resumes. On a later pass Recovery
can find a ready revision produced by recovery, reconciliation, an
authorized linked retry or an elapsed timer. It also finds a committed
initial Frame3 agent request before its first claim. It calls the host authorizer
with `:resume` before passing the exact reference to `:on_ready`. Return `:ok`
after confirming delivery, `:leave` for operator review, or an error to
report an unconfirmed wake. The reference can be delivered again after a
failed wake or restart while that revision is ready. Deduplicate by
reference and let `Server.resume/3` recheck it at the claim.
[Generated chat configuration](recipes/framework-integrations.md#resume-recovered-conversations)

For a timer, authorize `:wake_timer` to commit the local result. When
that result completes the inbox, the sweep with the fresh commit
acknowledgement can attempt delivery. A later pass can retry delivery of
the same ready revision from its receipt.
[Timer setup](migration.md#schedule-durable-timer-deferrals)

For Oban jobs, configure the worker's
[`recovery/2`](recipes/continuation-jobs.md#recover-a-job-after-node-loss) to
let a redelivery apply the policy and resume at the confirmed cursor.
`Recovery.sweep/2` counts fresh mutations as `:applied`, including timer
wakeups. Receipt replays count as `:replayed`. With `:on_ready`, delivery
counts separately as `:woken`, `:left` or `:rejected`.
The `[:exagent, :continuation, :recovery]` event carries an operation and
status without application content.

The wave 26 offline recovery probe used three replicas, 10,000 claims
and 100 expired leases on PostgreSQL 17.4. Across 600 pages of 50, each
page averaged 55.1 SQL statements. The p50 and p95 page times were 30.3
and 49.7 ms, and the sweep took 8.27 s. It applied 100 recoveries and
replayed 108 receipts. Each expired claim had one confirmed recovery receipt.

### Reconcile an effect

After owner loss, recover an expired claim with `ExAgent.Continuation.recover/3`.
Check `:lease_until` and pass `:record_id` and `:revision` from `get/2`, along
with `:operation_id`, `:actor` and `:authorize`. Choose a stable operation ID for each write and
reuse it with the original revision if the reply is lost. Set
`diagnostics: true` to include the record and receipt.
It reports `:uncertain` while an effect is unconfirmed, otherwise `:expired`
past the run's deadline, `:pending` while a deferred call is open, or `:ready`.
If the runtime observes a kill of a heap-capped write, it can release the
claim as `:uncertain` after its workers drain. The effect still needs
reconciliation. Read `:lease_until` to tell whether the writer released the claim.
When `ExAgent.Continuation.get/2` reports `:uncertain`, inspect the unresolved
effect in `:effects` (`state: :uncertain`). For a tool intent, match its
effect ID to an authoritative external receipt. Have an authorized
caller submit that effect ID and the verified outcome, such as
`%{"status" => "succeeded", "data" => receipt_value}`, to
`ExAgent.Continuation.reconcile/5`. Leave the effect uncertain while evidence
is missing. Retry with the same operation ID, expected revision and normalized
outcome to reproduce the stored receipt. A different proposal returns
`{:error, :operation_conflict}`, including when both values fail the same
schema. The error carries no proposed value. When the reply's status is
`:ready`, the host chooses whether to
resume with its `:continuation`. A reply of `:pending` means a deferred call of
the batch is still open (supply it from `pending/2`), and `:cancelled` or
`:expired` that cancel, expire or the run's deadline already closed it. The model receives
the reconciled tool result and can still finish successfully after a tool
failure. To stop after a confirmed failure, call
`ExAgent.Continuation.decide(store, id, :cancel, opts)` with the ready revision,
a new operation ID and authorization to cancel. The active-time budget still
applies and resume can return `:deadline_exceeded` before another request.
If a restored batch stops before dispatch, its error history preserves confirmed
tool returns when the batch fits the history limit. Consult the stored receipts
with `ExAgent.Continuation.get/2` if the limit leaves the batch out of the partial.

When only model requests are unconfirmed, an authorized operator can
close the run with `decide/4` and `:cancel`. This works on a claimed or
recovered run. A Server's `abort_run/3` also closes that turn and advances
the queue. If an operator closes a live Server claim with `decide/4`, the
Server observes the closing receipt and publishes the confirmed outcome.
After a cancellation left a Server blocked, an external `reconcile/5` that
settles it releases the queue and publishes the settled cancellation.
Earlier accepted messages remain. The journal retains the
model intent with unknown cost while it describes the cancelled turn.
A subsequent turn uses the ordinary C7 receipt retention below.

Composition and Flow can also close with `:expire` after their deadline.
Recover any claim first. Closed workflows keep the uncertain intents and
confirmed steps until pruning. Uncertain tools and admitted host callbacks
keep a run blocked. For an agent, supply external deferrals or reconcile
tools with verified outcomes. Workflows can use a declared write lookup or
retry a declared read in the active leaf. Unconfirmed host callbacks still
require host recovery.

`reconcile/5` returns `{:error, :unsupported_operation}` for either workflow.

`retry_effect/4` accepts recovered agent and Flow branch model bindings and
requires `accept_duplicate_risk: true`. For a new model retry, pass the trusted
leaf agent as `:agent` and its versioned configuration and codec as
`:continuation`, as for `reconcile_model/5`. After authorization, ExAgent
checks the stored request with the proposed key before committing. A rejected
retry leaves the original intent available for reconciliation.
The preflight relies on the host's declared `:model_ref` for model identity.
Use distinct versioned references for backend configurations that recovery
must distinguish.
Composition and Flow tool retries return
`{:error, :unsupported_operation}` for a valid effect binding. Malformed
bindings or missing acceptance on a supported effect return

`retry_effect/4` accepts recovered Flow branch model bindings and requires
`accept_duplicate_risk: true` for those requests. Malformed bindings or
missing acceptance on an effect that requires it return

`{:error, :invalid_effect_retry}`.

For a model intent in an agent run or a recovered workflow, use
`ExAgent.Continuation.reconcile_model/5` with the effect ID and current
record binding. Supply the complete effective response after model hooks
and the portable model state from the codec for that request. Resolve
the trusted agent and codec using the effect's `:leaf` from `get/2`. It
contains the stored `:definition`, `:policy`, `:model_ref`, the optional
`:output_ref` and the path through steps and delegation tools. The
authorizer receives the same leaf in `target.leaf`. Provide workflow usage
on the response itself. It needs a `:stop` or `:tool_calls` finish and distinct UTF-8 IDs of
1 to 512 bytes for its tool calls. If only streamed deltas are available,
leave the request uncertain.

Reconciliation of a workflow confirms that request on its existing ledger
entry. Resume uses the saved response and previously confirmed effects.
Other open intents keep the workflow `:uncertain`. A new reconciliation
against a cancelled or expired workflow returns `:invalid_transition`.
[Recovery example](coordination.md#recover-a-workflow-after-an-owner-crash)

The host model codec's `dump` callback returns `{:ok, json_data}` or
`{:error, reason}`. The caller receives explicit dump errors and JSON
validation errors. A malformed return, exception, throw or exit reports
`:model_state_not_persistable`. A Fallback codec failure can also name the
group or incompatible leaf in `{:model_state_not_persistable, module}`.
Use `ExAgent.Models.Fallback.codec/1` to combine the candidates' codecs.
The `load` callback must return
`{:ok, model_struct}`. A failed load reports `:model_state_not_restorable`,
including when the callback returns its own error. On server startup this
reason is wrapped in `{:restore_failed, reason}`. Correct the codec before
retrying with the saved record.

Model reconciliation checks the proposal's data and portability, then calls
the authorizer with that proposal. Codec and adapter validation run after
authorization. An authorized proposal can still fail those checks. Use the
successful Store receipt to confirm that the record was updated.

On root agent resume, a guarded reconciled answer passes buffered stream
windows and the final value passes the output guard. The Server withholds
the pending response from its history. A veto closes the turn and keeps the
confirmed provider outcome and usage in the journal.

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

A record holds up to 1024 receipts per run. When an agent run starts, the
record keeps only the last receipt of each of the 64 most recent earlier runs
and rejects their run and continuation IDs. A lost reply of a write from an
earlier run therefore returns `:conflict` instead of a replay: read `get/2` to
see what committed.

Changing an agent's instructions, tools, policy, mapping or codec
requires an appropriate version/binding change. Reusing an ID under changed code
does not prove the old boundary still authorizes it.

Checkpoint retry tokens authorize the exact data transition only. A storage ACK
does not authorize new model/tool IO. Resume validates current authority and
bindings, and completed steps are data rather than replay instructions.

### Recover a declared tool effect

Use `get/2` after recovering the claim. Its `:effects` list gives each tool's
`:effect` and first dispatch key. A declared read has a `:retryable_effects`
binding. Pass it to `Continuation.retry_effect/4` with a new operation ID,
the actor and the authorizer. Then resume using the returned reference once
the record is ready. The resumed read uses the same arguments and key,
subject to current permissions and budgets. The journal keeps the original
attempt and its unknown usage. A newly admitted retry counts as a tool call.

For a write with `reconcile:`, resolve the tool from the host definition
identified by the effect's leaf. Call `Continuation.reconcile_tool/4` with
the effect ID and the options of `recover/3` plus `tool: bound_tool`.
The authorizer receives `:reconcile_tool` and the exact tool and key before
the lookup starts. The callback takes that key and returns
`{:confirmed, %{"status" => "succeeded", "data" => value}}`,
`:not_executed`, or `:unknown`. A service-certified non-execution becomes a
tool result. A missing receipt remains uncertain unless the service can
prove that no write occurred.

A write can declare an arity-two reconciler for a stored external deferral.
Pass its effect ID to the same operation. After authorization, the callback
receives the original key and the metadata read from that deferral. The
Store compares its hash with the pending deferral before accepting the result.
[MCP task recovery](mcp.md#reconcile-an-mcp-task-in-c7)

Resume consumes the confirmed result under the ordinary result schema and
guardrails. An unknown result or a failed lookup leaves the record unchanged.
Reuse the same operation ID, revision and actor to replay a confirmed receipt
without another lookup. See `ExAgent.Continuation.reconcile_tool/4`.

PostgreSQL persists confirmed records across VM restarts. Applications own database
availability, backup/restore, effect reconciliation and deployment coordination;
the Store does not provide arbitrary cluster failover or external-effect rollback.

API: `ExAgent.Store`,
`ExAgent.Continuation`,
`ExAgent.CheckpointError`,
`ExAgent.resume/3`.
