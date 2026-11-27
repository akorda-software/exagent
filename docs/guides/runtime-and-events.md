# Runtime, streaming and events

Use `ExAgent.Server` when a conversation needs a supervised owner. It preserves
history, threads a stateful model across turns, accumulates usage and emits
events. A one-shot `ExAgent.run/3` remains useful inside scripts and jobs.

## Start a conversation

```elixir
{:ok, server} = ExAgent.AgentSupervisor.start_agent(
  agent: ExAgent.new(model: "test", instructions: "Be concise."),
  agent_id: "docs-conversation",
  namespace: "docs-workspace",
  pubsub: :local,
  max_pending: 2
)

{:ok, first} = ExAgent.Server.chat(server, "Hello!")
{:ok, second} = ExAgent.Server.chat(server, "Continue.")
%{first: first.output, second: second.output}
```

The application chooses a stable ID and obtains the namespace from authenticated
application state. Do not derive authority from model text or convert arbitrary
tenant names to atoms. An unkeyed `chat/3` waits for the result. A fresh chat
returns `{:error, :busy}` while another run is active.
Server and Session validate their startup options before starting a process.
A malformed list, an unknown or duplicate key, or an invalid value raises
`ArgumentError` naming the key, never its value.
`{:error, {:restore_failed, reason}}` is reserved for data: a Store load
failure or a stored snapshot that cannot be restored.

When either runtime uses a Store, pass metadata that encodes as a JSON object,
such as `metadata: %{team: "support"}`. The runtime encodes it once in the
caller, before starting the process and reading the Store. A scalar, an array
or a value that Jason cannot encode raises `ArgumentError` for `:metadata`.
Snapshots use the resulting object, including Server continuation snapshots.
PubSub events carry the original host value. Storeless runtimes accept any map
as event metadata without encoding it.

Calls that end without a reply share one vocabulary across Server, Session,
Jobs, `BoundedProcessor.shutdown/2` and the ReqLLM maintenance child:

| Reply | Meaning |
| --- | --- |
| `{:error, :unavailable}` | The command could not be dispatched, or the owner explicitly discarded it unread. |
| `{:error, {:delivery_unconfirmed, request_id}}` | An admission was sent without its acknowledgement; the ID was fixed before sending. |
| `{:error, :result_unconfirmed}` | A request was sent and its effect may have happened. |

For commands, remote PID and name lookups run on the owning node before dispatch, bounded by
five seconds and the caller’s remaining timeout. A command is sent to the
resolved PID. Losing the connection after dispatch leaves the result unconfirmed.
Reads with no effect, such as `Jobs.status/2`, report any missing reply as
`{:error, :unavailable}`.

`chat/3` and `resume/3` return `{:error, :result_unconfirmed}` if the call exits
without a reply. The turn may still be running or have completed. For `chat/3`, supply and
keep a `:request_id` to correlate events, and check events or history before
sending again. Pass the reference from the approved decision to
`Server.resume/3`. It uses the stored request ID and checks the record lifetime,
run and revision. Preserve that reference when deferring delivery to a worker.
After a lost reply, check that run with `Continuation.get/2` before retrying
its exact reference. Recover an expired claim through the operator workflow.
[Continuation recovery](durability-and-approvals.md#recover-uncertainty-explicitly)

For lazy local activation, supervise a named conversation manager and use a key
from the application's trusted namespace and stable agent ID.

```elixir
children = [
  {ExAgent.Conversations, name: MyApp.Chats,
   server: fn _key -> [agent: ExAgent.new(model: "test"), store: :ets] end}
]

# After the application supervisor starts these children
key = {"docs-workspace", "docs-conversation"}
ExAgent.Conversations.call(MyApp.Chats, key, &ExAgent.Server.chat(&1, "Hello!"))
```

The manager looks up an initialized owner first. Cold callers for the same
key share one activation on the node. `max_activations:` sets the number of
distinct cold keys it can activate at once (16 by default, in `1..1024`).
A new key at capacity returns `{:error, {:start_failed, :activation_capacity}}`.
`max_activation_waiters:` caps the waiting callers for one key, including
the first caller (128 by default, in `1..1024`). At that limit, the
manager immediately returns `{:error, {:start_failed, :activation_queue_full}}`.
An initialized owner remains available at either limit.

Each caller has one `timeout:` (5,000 ms by default) for owner lookup and
waiting for activation. `call/4` spends the remaining time if it waits for a
superseded owner or retries on a replacement. The Server operation inside
the callback uses its own timeout. An expired `ensure/3` releases any wait
slot and returns `{:error, :result_unconfirmed}`. A cold request needs time
left on its deadline to enter activation.
Use `whereis/2` to check if the owner finished starting. After a lost
startup acknowledgement, the manager keeps the activation reserved while the
supervisor may still initialize it. New activations consult the registry,
including owners still restoring on a connected node.

`factory_timeout:` gives the manager its own deadline to prepare Server
options (5,000 ms by default, in `1..4294967295`). It stops that worker and
releases the cold slot. Callers still waiting receive
`{:error, {:start_failed, :factory_timeout}}`. The deadline ends before
Server initialization and Store restore. `call/4` reports
`{:error, :unavailable}` for unconfirmed activation because it has yet to
invoke the callback. It propagates the typed `:start_failed` receipts.

A crashed or evicted owner is restored on the next activation. Pass
`create: false` to use an existing owner or restore from the Store.
If a shared restore finds no state, only callers that allow creation
continue to a creation attempt. The factory can also be
`{module, function, args}`, with the key prepended to the arguments. Its
namespace and ID must match the key.
Start the manager with a local registered atom `:name` and a `:server`
factory. Invalid startup options raise `ArgumentError` in the caller.

Use one Server operation per `call/4` callback. It can retry once after
non-delivery or a pre-execution fence. Reconcile an unconfirmed reply or a
snapshot conflict before issuing another operation.

The manager defaults to 15 minutes before eviction and 15 seconds before OTP
hibernation. Standalone Servers default to infinite idle and hibernation
timeouts. A finite `idle_timeout` requires a Store. Eviction waits for an idle
or paused Server with confirmed persistence, no queued or active work, and no
attachments. It emits `:server_stopped` with reason `:idle` and exits with
`{:shutdown, :idle}`. A request already in the owner's mailbox when the idle
deadline passes is read first. A fenced owner emits the same event with
`:superseded`. `ExAgent.Conversations.stop/3` stops the active worker and
replies `{:error, :result_unconfirmed}` to a waiting `chat/3` or `resume/3`
caller. It emits `:server_request_cancelled` for the active turn and each
queued turn, then emits `:server_stopped` and exits. The exit reason defaults
to `{:shutdown, :stopped}` and accepts the `:reason` option. The next owner
restores the last confirmed snapshot or continuation for the active turn.
The active event has unconfirmed persistence because stop interrupts the
worker without recording a cancellation for that turn.

`:ok` confirms the owner exited and resolved all queued cancellations with
live keys. If a cancellation remains unconfirmed, the owner still exits and
the queued event carries `payload.persistence.status: :unconfirmed`. The
stop returns `{:error, :result_unconfirmed}`. Use
`Conversations.call/4` with `Server.receipt/3` and the original key to
look up the receipt after reopening. Same-key retries preserve the original
admission and never dispatch discarded work.

On termination the owner explicitly acknowledges the calls still unread in
its mailbox. These return `{:error, :unavailable}` and
`ExAgent.Conversations.call/4` can retry once on a new owner. If a command
only observes the owner's death after dispatch, it keeps its unconfirmed
receipt regardless of the exit reason. For `Server.steer_run/3`, a lost
handle lookup returns `:unavailable` because no correction was sent.

The generated LiveView gets a key and expiry when the form is submitted.
Its browser hook saves the pair in `sessionStorage` for this tab and
conversation before dispatching the message. The stored pair contains no
prompt. An unconfirmed reply also puts the pair in the chat URL.
On remount, Send stays disabled until the hook checks storage and the view
recovers any pending admission. The view checks `Server.receipt/2` and can
use a retained root terminal after the receipt expires. It matches the
owner emitter, conversation and request ID. If no evidence is available,
the view keeps Send disabled and shows the ID for reconciliation.
Use `Server.attach(pid, self())` to keep a viewer's conversation active and
`Server.detach(pid, self())` when the viewer leaves. A viewer's death releases
its attachment. Each owner admits up to 1024 distinct viewers. Runtime.info
reports elapsed milliseconds since activity and the current attachment count.
`Conversations.stop/3`, `Server.attach/3`, `Server.detach/3` and
`Server.ack_events/4` share a relative `:timeout`. Pass milliseconds
in `0..4_294_967_295` or `:infinity`. The default is 5,000 ms
for lookup and confirmation together. A missing owner or an expired
lookup returns `{:error, :unavailable}`. A dispatched control may
still take effect after `{:error, :result_unconfirmed}`. This is a
caller wait. The run retains its own execution deadline.
`Conversations.call/4` returns uncertainty to the caller without
resending. A generated chat displays a reconnect notice.
Reading the projection or history leaves the idle deadline intact.

For a cluster, start the manager with `registry: :global` on each node. An
owner then has one name across the connected nodes: `ensure/3` on any node
returns it wherever it runs, or starts one on the calling node. The registry is
best effort, since during a netsplit each side can activate the same
conversation. The Store arbitrates, so a cluster registry requires Server options
with a `:continuation` of `durability: :durable` on a Store whose
`ExAgent.Store.capabilities/1` is `%{continuation: :atomic, durability:
:durable}`; `ensure/3` raises `ArgumentError` otherwise. Each turn is then
confirmed by at most one owner: the other gets `{:error, :superseded}` before
any model or tool IO and stops. When the partition heals, `:global` keeps the
owner on the node whose name sorts first. The other one finishes its current
run, cancels its queued requests with reason `"superseded"`, emits
`:server_stopped` with `:superseded` and exits with `{:shutdown, :superseded}`.
`call/4` retries on the owner that was kept, and on a restored one if the
stopped owner had confirmed turns the kept one had not seen. Another registry
plugs in as a `{module, opts}` adapter of `ExAgent.Conversations.Registry`.

To name a Server directly under AgentSupervisor, add
`{Registry, keys: :unique, name: MyApp.Conversations}` to your application's
supervision tree. Pass `name: {:via, Registry, {MyApp.Conversations, {namespace, id}}}`
to `start_agent/1` and use that via tuple when calling `Server.chat/3`.
A second start with the same registered name returns `{:error, {:already_started, pid}}`
while the owner is running. The registry enforces one owner for that name on the local node.

If you omit `:agent_id`, the child specification creates one. A replacement
started from that specification keeps the ID and event topic, gets a fresh
`emitter_id`, and can restore its last confirmed state from the Store.
Each `AgentSupervisor.start_agent/1` call builds a new specification. Supply
a stable `:agent_id` when starting the conversation again after a deployment
or an explicit stop.

The supervisor child ID is `{:exagent_server, key}`, where `key` is
`:agent_id`, `:name` or a unique reference, in that order. In ExUnit you
can give the child a test-local ID with
`start_supervised!({ExAgent.Server, options}, id: :chat)` and stop it with
`stop_supervised!(:chat)`. Keep the same `:agent_id` to reopen the conversation.

The Server rejects a malformed prompt before starting or queuing the request.
Handle `{:error, :invalid_prompt}` or `{:error, {:invalid_prompt_part, index}}`
at submission. The index starts at zero.

`Server.chat/3` accepts a caller wait of `:infinity` or an integer from zero
through 4,294,967,295 milliseconds. Other values raise `ArgumentError` before
admission. A valid wait can expire while the Server continues the turn.
Use the supplied request ID to check its events before submitting it again.

Each Server function accepts only the options that apply to it and raises
`ArgumentError` for any other key before contacting the Server:

| Function | Options besides the run options |
| --- | --- |
| `chat/3` | `:timeout` (`:infinity`), `:request_id`, `:message_history` |
| `send_message/3` | `:timeout` (5000 ms), `:request_id`, `:message_history`, `:idempotency_key`, `:queue` (`true`) |
| `steer/3` | `:timeout` (5000 ms), `:request_id`, `:message_history`, `:idempotency_key` |
| `resume(server, reference, opts)` | `:timeout` (`:infinity`) |
| `abort/2`, `abort_run/3`, `set_model/3`, `reset/2` | only `:timeout` (5000 ms) |
| `checkpoint/2` | only `:timeout` (`:infinity`) |

The run options are `:deps`, `:model_settings`, `:stream_text`,
`:tool_call_deltas`, `:child_events`, `:estimate_cost`, `:deadline`,
`:max_concurrent_requests`, `:max_concurrent_tools`, `:permissions`,
`:approve`, `:observability`, `:trace_context` and `:usage_limits`. Pass the
ready reference returned by the approval or deferred result decision to
`Server.resume/3`. Its limits intersect with the agent's and the saved C7
limits. Use the `:approve` callback for volatile turns. C7 records approval
through `Server.decide/4`.

Asynchronous submissions reply with an admission receipt before the turn
finishes. A C7 Server claims keyed receipts in the scoped Store before dispatch.
An unkeyed asynchronous submission can also read the C7 fence while paused,
blocked or reset-required if `:idle_timeout` is infinite. Resume uses the persisted history and
rejects `:message_history`, `:request_id` and `:idempotency_key`.

### Drain a conversation manager

Call `ExAgent.Conversations.drain(MyApp.Chats, timeout: 30_000)` while the
Store and conversation manager are still running. The drain closes admission
on this node. The manager returns `{:error, :unavailable}` for new requests
so callers can use their normal retry path. An active turn runs to its usual
persistence boundary. The owner cancels queued turns through their original
admission receipts and exits.
A confirmed C7 checkpoint releases the run claim so another replica can
restore immediately. A paused or uncertain turn keeps its recorded status.

`:ok` confirms the local owner exits and cleanup. The drain continues after a
caller timeout. Call `drain/2` again to await the same drain. A failed cleanup
also returns `{:error, :result_unconfirmed}`. Inspect the original key after
reopening to resolve a queued cancellation. Use normal continuation recovery
for an unconfirmed C7 checkpoint. Start a new manager to reopen admission locally.

Use the drain before the supervisor stops during deployment. It covers
owners supervised by the local manager, including when the registry is shared.

In a two-node offline PostgreSQL 17.4 probe, draining 1,000 owners with
100 active model calls took 317 ms. The harness released the models
25 ms after admission closed. The second node adopted the 1,000 keys in
890 ms with 16 concurrent activations and confirmed the 100 queued
cancellation receipts.

## Read a conversation window

Server and Session queries accept `timeout:` (5000 ms by default). Match
`{:ok, value}` on success. Owner loss and timeout return `{:error, :unavailable}`.
Continuation queries also report their Store or configuration errors.
A read through `Conversations.call/4` returns the same timeout result when a
cluster registry locates the owner on another node.

```elixir
{:ok, page} = ExAgent.Server.history_page(server, projection: :visible_text, limit: 40)
if page.before do
  ExAgent.Server.history_page(server, projection: :visible_text, before: page.before)
end
ExAgent.Server.history_page(server, projection: :visible_text, since: page.head)
```

A page is chronological. Use `start` to index rows. The default `:messages`
projection returns canonical message terms. `:visible_text` returns strings,
`nil` for hidden positions and `:omitted` for a single oversized item. The
`:chat` projection also includes `{:job_notice, %ExAgent.Message.Part.JobNotice{}}`
for job activity. The `:max_bytes` budget measures uncompressed external-term bytes of the items list.
Binary slices in history and buffered events are detached before retention, so
local pages and replay readers can keep a slice without pinning its source
buffer. Check `page.output_guarded?` before rendering a live or replayed delta.
Structured output, including tool mode, a stream or final-output guardrail,
or any output validator sets this flag. The visible page publishes the
successful final value and hides rejected, retried and imported candidates.
This applies through `Conversations.call/4` and to a Session participant's Server. A Session
that stores answers in shared state can copy `result.output` after success.
For guarded structured output, the visible row contains the JSON
encoding of the accepted value. It shares the terminal event's projection,
including declared encoders on embedded structs. The encoded value must fit
the run's `max_payload_bytes` and the owner's `max_history_bytes`. Values
outside those limits or without a valid UTF-8 text or JSON representation are
hidden. With a Store, the same snapshot stores bounded accepted values and
the presentation policy. C7 confirms them with its terminal checkpoint,
including for a guarded root run started directly with `ExAgent.run/3`.
The writer can omit the display values to fit its checkpoint limits. A
protected conversation or a nonempty snapshot with an unknown policy hides
assistant rows without acceptance evidence, including when the new definition
uses plain text. Reset adopts the active policy with an empty history.
Evicting older accepted rows or changing an existing projection expires
previous history cursors.

After a failed snapshot save, a successful `Server.checkpoint/2` makes the
validated value visible and expires cursors that might already cover that
row. Read the page again after confirmation.
A stale cursor returns `{:error, :cursor_expired}`. Read the latest window and
replace displayed rows. If an increment starts beyond your previous total,
it covers only the newest bounded window and likewise replaces the display.

## Fork and regenerate conversations

Use a root run ID from an accepted turn to choose the end of a branch.
`Conversations.fork/3` takes a live Server address or a cold
`{scoped_store, source_id}` reference. Use a fresh destination ID in the
same namespace and Store. A conversation manager can restore the branch with
`create: false`.

```elixir
{:ok, branch} = ExAgent.Conversations.fork(source, new_id, at: accepted_run_id)
{:ok, owner} =
  ExAgent.Conversations.ensure(MyApp.Conversations, {branch.namespace, branch.id}, create: false)
```

The branch has its own usage and C7 journal. Its `forked_from` snapshot
metadata records the source ID and turn reference. Tool calls and their
settled results remain historical messages. Signed Claude and encrypted
Responses reasoning are retired. If the prefix contains open effects or
deferred work, the Store returns `{:error, :open_effects}`. A subsequent
open turn can stay with the source when the selected prefix ends earlier.
For a snapshot-only conversation, a later settled turn can include an
earlier failed tool's historical `:unknown` return. The branch carries that
record of uncertainty in its messages and starts fresh work from the fork.

Use `Server.regenerate/2` to fork immediately before the latest user turn and
admit its prompt on the new owner. Supply `:prompt` for a replacement or
`:at` for an explicit user turn. Supply the host's normal run options,
including an admission key to reconcile an unconfirmed send. The returned
receipt identifies the branch and the new run. An unavailable manager
is refused before creating a branch. A confirmed admission refusal
discards the branch when its seed is eligible for release. If a branch
is retained, the error wraps the reason in `{:branch_created, branch, reason}`.
Read the branch by its original destination ID after an unconfirmed fork
or admission.

One retention subject can have up to 64 branches. Both calls return
`{:error, :fork_limit}` when the family is full. To release a slot, quiesce
an unused branch across all nodes and call `Conversations.discard_fork(store, id)`.
It removes the initial seed and seals the ID if no admissions or owner exist
and each inventory reference is still present elsewhere in the family.
If the branch has run or holds the family's only copy of a reference, it
remains retained. Inventory and erasure from any retained member include
the original and all retained branches. The application owns its
conversation rows and dependent stores.

## Server states

### Inspect running processes

Authorize the operator in the host application before exposing runtime data.
The namespace filter selects rows within that authorization scope. Process
IDs can also be queried directly.

```elixir
{:ok, rows} = ExAgent.Runtime.list(kind: :server, namespace: "support", node: node())
for %{pid: pid} <- rows, do: ExAgent.Runtime.info(pid, events: 10)
```

Listing defaults to 500 rows (maximum 10,000). Listings and in-memory detail
reads default to a one-second `:timeout`. Use the returned event cursor as `:after` for the
next page (at most 256 events). On `{:error, {:cursor_expired, head}}`, mark
the gap and restart the view. Sessions support the same bounded `:event_buffer`
options as Servers and default to disabled. Jobs may set `:namespace` at startup.
Usage retains its accounting quality. Idle time and attachment count are
`nil` until the host runtime measures them.

Fetch `ExAgent.Runtime.pending(pid)` for the open detail only; this reads the
Server's Store. Each item includes the same execution revision's `expires_at`
(Unix milliseconds or `nil`), the conversation `:id`, the held call's opaque
`:call_ref`, a fresh per-read `:operation_id` and accepted decisions, with
`:redacted` arguments. Only trusted host configuration may set
`content: {:redact, {module, function, extra_args}}`. The MFA runs on the
target node and its output is visible to the operator. Exceptions yield
`:redaction_failed`. Never accept a callback from a dashboard request.
Load the original decision target from the trusted `Server.pending/2` or
`Continuation.pending/2` API.

The separate `exagent_dashboard` package mounts these queries as a Phoenix
LiveDashboard page with `additional_pages: [exagent: ExAgent.Dashboard]`.
Mount it behind operator authentication. The read-only page follows the
content-free event projection by cursor and fetches pending items on demand.
Pass `{ExAgent.Dashboard, config: :operations}` to select an entry under
`config :exagent_dashboard, :pages` on the server. The browser session gets
the entry name. Its `:content` option applies to pending arguments.
Enable `:conversations` for saved headers or `:continuations` for outcomes
that can require reconciliation. Each inventory checks its configured
namespace callback on every read and resets pagination when the resolved
Store or namespace changes. Refreshes share a one-second read budget. The
Usage tab shows the provenance of included tokens and marks missing usage
as unknown.

OTP status and formatted crash state summarize private values. Server, Session
and Jobs states inspect as `#ExAgent.Server.State<...>` with identifiers and
status only, so stacktrace arguments in crash reports stay summarized too. An
unknown call returns `{:error, :unsupported_request}` (Session:
`{:error, :invalid_command}`) instead of crashing. Keep application secrets out
of identifiers, names and diagnostic key names. Privileged `:sys.get_state/1`,
process tracing and application APIs can read raw content.

A continuation-backed Server whose base snapshot has changed returns
`{:error, :superseded}` before dispatch. A snapshot-only Server discovers a
conflict at checkpoint and returns a `CheckpointError` with that reason and
the turn outcome. The active turn emits its terminal event and each queued
request emits `:server_request_cancelled` with its request ID and reason
`"superseded"`. Monitor the Server for `{:shutdown, :superseded}`; a fresh
Server restores the winner. A snapshot advanced only by the Server's own
interrupted attempt (same record, run and attempt) is adopted instead.
A paused, blocked or reset-required Server with queued turns rereads the fence
every `idle_timeout`, even while attached. Without an idle timeout it reads the
fence before queuing `send_message/3` or `steer/3`, and a superseded owner
answers `{:error, :superseded}` instead of admitting a turn that cannot start.

`Server.health/1` reports one status:

| Status | Meaning | Leaves it |
| --- | --- | --- |
| `:idle` | No run is active; queued turns start in order. | a submission |
| `:running` | One owned worker runs. `chat/3`, `set_model/3` and `reset/2` return `{:error, :busy}`; `send_message/3` and `steer/3` queue. | the run's terminal |
| `:paused` | A durable continuation waits for a decision or a deferred result. | Decide or supply the result, then resume. A confirmed cancellation releases the turn or blocks for reconciliation. |
| `:blocked` | The durable continuation needs recovery. Its record is claimed or uncertain or its save is unconfirmed. | Confirm the pending checkpoint, reconcile an outstanding effect or resume a ready record. |
| `:reset_required` | A terminal record has an unanswered tool batch in its stored history. | `reset/2` clears the history. |

In `:paused`, `:blocked` and `:reset_required`, `chat/3` and
`set_model/3` return `{:error, :continuation_pending}` and queued turns wait;
`reset/2` returns the same error in `:paused` and `:blocked`. An unconfirmed
save blocks mutations until `checkpoint/2` confirms it. Removing a queued
turn by receipt remains available.
To require an idle owner for a new asynchronous submission, pass `queue: false`
to `send_message/3`. It uses the same admission rules as `chat/3`.

## Subscribe before asynchronous admission

The selective `receive` below suits a short-lived caller on the topic bus.
Use a demand attachment for a long-lived GenServer or LiveView so a burst
leaves one ready notice per reader. [Demand reads](#read-conversation-events-on-demand)

```elixir
alias ExAgent.{Event, PubSub, Server}

pubsub = PubSub.normalize(:local)
namespace = "docs-workspace"
conversation_id = "docs-conversation"
topic = Event.agent_topic(conversation_id, namespace)

with :ok <- PubSub.subscribe(pubsub, topic),
     {:ok, %{request_id: request_id, run_id: run_id}} <-
       Server.send_message(server, "Continue asynchronously.", stream_text: true) do
  receive do
    {:exagent_event, %Event{namespace: ^namespace, agent_id: ^conversation_id,
      request_id: ^request_id, run_id: ^run_id, type: type, payload: payload}}
    when type in [:run_finished, :run_failed, :run_paused, :server_request_cancelled] ->
      {type, payload}
  after
    2000 -> {:error, :event_not_observed}
  end
end
```

Match the namespace, conversation and receipt IDs for the authenticated screen or job. On
`:run_paused`, this attempt has stopped and `payload.continuation` identifies
the saved execution. Load its pending approvals from the authorized store.
Resuming can emit further events with the same request ID. If the receive
times out, check the Server or stored state before deciding whether to retry.

On `:tool_call_finished`, `payload.status` is the tool return's effect status.
`payload.content_withheld` identifies a receipt whose return is withheld by
tool-output policy. `payload.usage` carries the reported usage when available.
With `:unknown`, the effect may have happened. Check the external receipt
before retrying. [Reconcile a persisted effect](durability-and-approvals.md#reconcile-an-effect)

To correlate a new request with your own system, pass a UTF-8 `:request_id`
of 1 to 512 bytes. An invalid ID returns `{:error, :invalid_request_id}`
at admission. Omit the option or pass `nil` or `false` to generate an ID.
Different conversations may reuse a request ID. Within one conversation, use
a distinct ID for each submission you need to track separately.

### Recover a turn admission after losing the reply

Mint one key per logical turn. Save it with the input before sending. The key
pairs an immutable UTC expiry in milliseconds with a client ID of 1–512
UTF-8 bytes. `Server.new_admission_key()` uses 15 minutes. Pass an integer
TTL to `Server.new_admission_key/1` to set a different window. The Server
derives the request ID from the key when omitted. If your host supplies an
ID for correlation, save it too. This example uses a host-generated ID.

```elixir
turn = %{
  key: ExAgent.Server.new_admission_key(60_000),
  request_id: request_id,
  input: "Summarize the incident"
}
```

Use the saved turn for the first submission and every retry.

```elixir
alias ExAgent.{Conversations, Server}

submit = fn server ->
  Server.send_message(server, turn.input,
    queue: false, idempotency_key: turn.key, request_id: turn.request_id)
end

case Conversations.call(manager, conversation, submit) do
  {:error, {:delivery_unconfirmed, _attempt_id}} ->
    Conversations.call(manager, conversation, &Server.receipt(&1, turn.key))

  reply ->
    reply
end
```

`send_message/3` and `steer/3` return `{:ok, %{status: :admitted, run_id: run,
request_id: request}}` for a fresh admission. Add `idempotency_key:` to make
that receipt recoverable. A same-key retry also returns a retained
`:cancelled_before_start` receipt. Follow the run ID in events or in the C7
execution. Queue and cancellation events carry the reserved
ID in `run_id` and `root_run_id`, including cancellation before dispatch.
The fingerprint covers the admission mode, exact supplied prompt and explicit
run options in key order. Timeout, tracing, observability, request ID and the
admission key are excluded. Rebuilding a closure or using a new pid in `:deps`
can change the fingerprint. `chat/3` waits for the run outcome.

`send_message/3`, `steer/3` and `receipt/3` accept `timeout:` in milliseconds
(default 5,000). This bounds the wait for admission or lookup, including Store
IO. The run's `:deadline` governs execution independently. An unavailable
receipt lookup returns `{:error, :unavailable}`. Use the same key when lookup
becomes possible.

On `{:error, {:delivery_unconfirmed, request_id}}`, look up the original key.
Use the receipt's `request_id` and `run_id` to follow the admitted turn. A retry
that omits `request_id` can report a fresh ID in this error. A Store admission
can lose its acknowledgement even when the Server replies. Loss of a
synchronous `chat/3` result returns `{:error, :result_unconfirmed}`.

Within the same namespace and agent ID, a changed fingerprint returns
`{:error, :idempotency_conflict}`. A lookup with no live receipt in the C7
Store returns `{:error, :not_found}`. A lookup and a still-pending submission
can race. Retry against the same retained Store with the original key, input,
mode and run options. Reuse a host-supplied request ID.
Once the expiry passes, even a first submission returns
`{:error, :idempotency_expired}`.
Reconcile with the application's evidence before issuing a new key.
`:max_admission_receipts` bounds entries per conversation (default 256, range
1–256). Size this window for recent chat keys plus the Jobs notice keys that
are still live. For example, 65 recent user turns with one notice each use
130 slots. Shorter client windows leave room for more traffic. New keys return
`{:error, :receipt_limit}` when every slot is live. Retries by existing key
still resolve at capacity when the resend passes `:max_input_bytes`. That
limit includes the prompt and request options, including `:request_id`.
Use `Server.receipt/2` to look up the key without resending the input.
The expiry for a new receipt can be at most 4,381,367,295 milliseconds ahead of
the admission clock. C7 uses the Store clock. A later expiry returns
`{:error, :idempotency_expiry_out_of_range}`. Existing receipts keep their
recorded expiry. Successful new admissions, queued cancellations and expiry responses
atomically advance the clock watermark and reclaim expired entries. The
watermark also applies if the clock moves backwards.

In an offline PostgreSQL 17.4 probe with 32 conversations and a pool of 16,
an indexed cancellation wrote 398 B of JSON with either 1 or 128 live
receipts per conversation (previously 478 B and 37,308 B). The median
p95 for abort and receipt lookup was 5.37/0.80 ms with one live receipt
and 2.90/1.02 ms with 128, compared with 5.48/0.84 and 13.22/4.66 ms.
[PostgreSQL receipt migration](migration.md#postgresql-turn-admission-receipts)

Without a continuation, receipts live in the Server process, including when a
snapshot Store saves history. A missing process-local receipt returns
`{:error, :receipt_not_durable}`. Reusing the key after owner replacement can
execute the turn again. Reconcile any unconfirmed turn before resubmitting.

With C7, ETS or PostgreSQL claims the scoped intent before queueing or starting
the worker. Only the fresh claimant may dispatch that run ID. Loss of the owner
after this commit can leave an admitted turn with no C7 execution, including
queued turns whose cancellation was never confirmed. Restart and receipt
lookup never execute that intent. Check
the C7 run, events or external evidence to reconcile execution. ETS requires
its table owner to survive. PostgreSQL uses one bounded `admission:` row in the
existing snapshots table per conversation. Keep it through the retry window,
including conversation resets and administrative cleanup.

Use `Jobs.notification_key(job)` for a finished in-memory job or
`{:ok, key} = Jobs.Durable.notification_key(handle, job_id)` for a durable
notice. The respective expiries are one day after completion or one day after
the durable job ID expires. The horizon includes the longest lifetime minted
by `Jobs.Durable.new_id/1` plus that extra day. Query the **destination** Server.
This confirms admission of the notice independently of the job's execution.

A terminal event's `payload.persistence` and the `:persistence` field of a successful health read share one shape,
`%{mode: mode, status: status, revision: revision, error: error}`. `mode` is
`:disabled` for process-local evidence, `:snapshot` for a snapshot and
`:atomic` for a Store transition. `status` is `:confirmed` or `:unconfirmed`.
`revision` identifies the confirmation source. For a keyed cancellation
before start, it is the admission receipt revision. `error` describes a failed save as
`%{type: :checkpoint, operation: operation, reason: reason, revision: revision}`.
The payload reports the end of that attempt. By the time you read
`Server.health/1`, the next queued request may already be running.

`send_message/3` acknowledges queue admission. Queued work lives in the Server.
The Server admits up to `max_pending` queued requests, then returns
`{:error, :queue_full}`.
Server requests reject unknown and duplicate option keys before admission.
`send_message/3` and `steer/3` return
`{:error, {:delivery_unconfirmed, request_id}}` when the admission call exits
without a reply. The ID is the one you supplied or the one generated before
sending, so it matches the turn's events if it runs. Check correlated events or
confirmed state before resending.
When a request enters the queue, subscribers receive `:server_request_queued`
with its `request_id`, the reserved `run_id` and `payload.position` (`:back` for
`send_message/3`, `:front` for `steer/3`). The same `request_id` and `run_id`
identify the run when it starts. After reconnecting, replay the missed events with
`Server.events_since/2` (below) or read `Server.history/1`,
`Server.health/1` or confirmed Store data.

For Phoenix, use `{ExAgent.PubSub.Phoenix, MyApp.PubSub}` after your application
starts that PubSub. [Framework recipes](recipes/framework-integrations.md)
show the authenticated host boundary for LiveView and Oban.

On a Session topic, filter by `event.participant_id` to follow a particular
member. For example, a turn taken by participant `7` that hands control to
participant `"7"` emits `:shared_state_updated` with ID `7`, followed by
`:session_turn_changed` with ID `"7"`. Both events refer to the same
checkpoint revision. Join and leave events identify the affected member.
Lifecycle events leave this field `nil`, including `:session_started`,
whose payload names the first participant. When exporting events to JSON,
use integer or UTF-8 string IDs to preserve their identity across runtimes.

For a successful terminal, read displayable strings from `payload.output_text`
and structured values from `payload.output`. Accepted Ecto output becomes
JSON using its custom Jason encoder or, by default, its Ecto embedded dump.
The embedded dump uses the run's payload byte limit.
`Server.chat/3` still returns the struct. A failed projection leaves
`%{serialization_error: true}` in `payload.output` and `nil` in `payload.output_text`.
A failed conversion of history, pending response or usage leaves that field `nil`.
`payload.persistence` describes the checkpoint.

If event broadcasting fails, the Server or Session logs a warning and
continues. If the bus restarted, subscribe again and refresh the authorized
conversation state to catch up on missed events.

If a turn needs event delivery, wait for `PubSub.subscribe/2` to return
`:ok` before submitting it. An error of the form
`{:error, {:pubsub_subscription_unconfirmed, operation, module}}` means the registration
may already have changed. With Local or Phoenix, once the bus is available,
confirm `unsubscribe/2` for that topic from the subscribing process, subscribe
once if still needed, and refresh the conversation from its authorized state.

When a process switches conversations, call `PubSub.unsubscribe(pubsub, old_topic)`
before subscribing to the new topic. Local and Phoenix remove all of the caller's
registrations for the old topic. Continue checking the active namespace and
conversation ID when handling messages already in the mailbox.

## Correct a live run

Use the root `run_id` from `:run_started` when a user wants to change the
work in progress. `Server.steer/3` queues a separate priority turn.
`Server.steer_run/3` waits for the current run to apply the correction.
For example, a UI can start this task on a user action and keep consuming events:

```elixir
correct = fn server, %ExAgent.Event{type: :run_started, parent_run_id: nil, run_id: id}, text ->
  Task.async(fn -> ExAgent.Server.steer_run(server, id, text) end)
end
```

The task returns `{:ok, %{step: step, correction_id: id}}` after the run
adds the input to canonical history and emits `:steering_applied` with the
same receipt. Each fresh model step takes one FIFO batch before its request
hooks. Tool calls and their results stay together. A correction arriving
after the batch was taken waits for the next step. If the run finishes first,
the caller receives `{:error, :run_not_active}`.

Each batch forms one request with a user part per correction. Input
guardrails check each part in order. A trip or a history overflow fails the
run and refuses the whole batch with the same reason. A successful receipt
confirms the input to the step. Hooks can project it, answer the request or
fail, and the provider can reject it. The original prompt stays in
`RunContext.prompt` and the corrections are in `RunContext.messages`.
Place compaction before Plan to keep the whole latest user request pinned
while compacting older turns. Plan then appends its current checklist to the
projection. The transcript keeps all applied user parts in order.

The mailbox admits eight outstanding corrections, including a batch
undergoing checks. Each must be nonempty UTF-8 text, up to 16 KiB and the
run's payload limit. A Server also checks its external-term input limit.
An invalid value gives `:invalid_prompt`, excess bytes give
`{:input_too_large, %{bytes: bytes, limit: limit}}`, and saturation gives
`:queue_full`, each in an error tuple. An interrupted application can return
`:result_unconfirmed`. Check events and history before resubmitting.

Overflow recovery keeps accepted corrections in the projected history across
subsequent tool rounds. A terminal usage report after streamed content
preserves the bounded text and thinking in `RunError.partial.pending_response`.

Direct runs and streams can pass `on_steering: fn handle -> send(ui, {:steering, handle}) end`.
Call `ExAgent.Steering.correct(handle, text)` from an independent process.
Keep enumerating the stream while awaiting the receipt. In delegation, each
handle addresses exactly one run. The parent waits for the child tool's return
before its next batch. Pass `:on_steering` to `run_child/4` to receive a
separate child handle. The Server API addresses its root.

Continuation runs, streams, resumes and Servers reject live steering with
`{:unsupported, :continuation_steering}`. Composition, Flow and durable
delegation exclude `:on_steering` from their leaf options.

## Event envelope, content and replay

Events use envelope `version: 2`. Besides the correlation fields, each event
carries the lineage of its run: `run_id`, `root_run_id` and `parent_run_id`.
A Server run is a root, so `root_run_id == run_id` and `parent_run_id` is
`nil`; Session and queue events outside a run leave them `nil`. Ignore event
types you do not know: new types are additive.

A run publishes the same elements as `ExAgent.run_stream/3`, projected to JSON
by `ExAgent.Event.payload/2`: `:run_started` (with the prompt),
`:run_step_started`, `:text_delta` and `:thinking_delta` (only with
`stream_text: true`, and buffered for replay even without `:pubsub`), `:tool_call_delta` (only with `tool_call_deltas: true`),
`:commentary_delta` (assistant narration), `:output_partial`
(a provisional structured output), `:model_response`,
`:tool_call_started` (`tool`, `call_ref`, `args`, `args_source`),
`:tool_call_finished` (`tool`, `call_ref`, `status`, `content`, `content_withheld`,
`usage`, `duration_ms`), `:tool_data`
(transient data is published but not buffered),
`:approval_requested` and `:run_step_finished` (`step`, `outcome`), then one
terminal: `:run_finished`, `:run_paused` or `:run_failed`. A terminal result
carries `new_messages`, never the whole history: read it with
`Server.history/1`. Publishing is synchronous: the run waits while the Server
broadcasts each event.

Use `:commentary_delta` for optional progress. Answer drafts and structured
previews use `:text_delta`. The generated chat uses answer text on remount.
[Assistant narration](models-and-limits.md#read-assistant-narration)

A `:run_finished` event for a tool output includes the selected branch in
`payload.output_name`. It uses the name declared by the output tool.
`Event.strip_content/1` keeps this field even when it clears `payload.output`.

A model-directed transfer publishes `:run_handoff` after the source step
closes. The specialist's events continue on the same run ID. The terminal
can carry `handoff_target`. [Model-directed transfer](coordination.md#let-a-model-hand-off-the-turn)

Tool observations use the declared name in `tool` and the fixed
`"unknown_tool"` marker for an undeclared name. A preview fragment without
a name has `tool: nil`. Match `call_ref` across tool events, pending items,
handoffs and observability. It identifies one invocation in one model
request, even if later requests reuse the provider ID. It is stable across
a persisted resume. Use trusted message parts and continuation APIs for
the original provider IDs. [Historical references](migration.md#correlate-tool-invocations)

Events carry content (prompts, deltas, responses, tool arguments and results,
outputs and citations) because they serve your own UI. Within this boundary,
`Jason.encode!/1` serializes the event with its projected payload.
`:run_finished` provides an optional `payload.citations` array for the
accepted output. [Citation ranges](models-and-limits.md#read-citations-from-a-response)
Before sending an event to logs or an external bus, pass it through
`ExAgent.Event.strip_content/1`, which sets every content field to `nil` and
empties the payload of an unknown type. An error's `reason` (in `:run_failed`,
`:server_request_cancelled`, a nested outcome and `persistence.error`) is the UI
projection and can keep application strings, so `strip_content/1` replaces it
with the error's bounded `diagnostic` (`%{type: ...}`).

Export selects the fields declared for the event type, including nested result,
error and persistence fields. It recognizes atom and string payload keys. Usage
keeps known numeric token dimensions and their accounting availability. A manual
event without an emitter has a `nil` cursor.

The export also clears the free-form envelope `metadata` on every event.
If a consumer needs host fields, select their exact top-level keys. Each
selected value travels in full, including nested values.

```elixir
alias ExAgent.Event

event = Event.new(type: :run_started, seq: 0, metadata: %{"release" => "v3", private: "draft"})
true = Event.strip_content(event).metadata == %{}
true = Event.strip_content(event, metadata_keys: ["release"]).metadata == %{"release" => "v3"}
```

`Runtime.info/2` uses the default projection. Its explicit content redactor can
transform metadata for a trusted operator. Framework telemetry and default OTel
spans use their own documented fields and omit free-form event metadata.

The Server keeps its latest events in a bounded buffer, set with the start
option `event_buffer: [max_events: 1024, max_bytes: 524_288]` (the default;
bytes are the Erlang external size of each event) or `event_buffer: false`.
A Server without `:pubsub` still buffers its events, including `:text_delta`,
unless buffering is disabled.

`events_since/3` reads in `seq` order and returns the cursor for the next
read. A `nil` cursor starts at the oldest retained event. When combining replay
with direct PubSub, subscribe before reading and use `Event.after?/2` to
discard duplicates. The topic bus has no mailbox bound for its listeners.

Server and Session start with a compact event list and build a sequence
index when the buffer first exceeds 32 retained events. Deep pages then
seek from the cursor across gaps in the retained sequences.
[Load measurements](observability.md#offline-load-measurements)

### Read conversation events on demand

After authorizing the conversation, attach to its Server before taking the
initial history snapshot. The reader passes the reference as `notice:`. The
example applies one page from a Test model and acknowledges its cursor.

```elixir
alias ExAgent.Server

agent = ExAgent.new(model: %ExAgent.Models.Test{label: "Ready"})
{:ok, server} = Server.start_link(agent: agent)
:ok = Server.attach(server, self(), delivery: :demand)
{:ok, page} = Server.history_page(server, projection: :chat, include_draft: true)
{:ok, _receipt} = Server.send_message(server, "Start", stream_text: true)

receive do
  {:exagent_events_ready, ^server, notice} ->
    with {:ok, %{items: items, cursor: cursor}} <-
           Server.events_since(server, page.event_cursor, notice: notice),
         view = %{items: items, cursor: cursor},
         :ok <- Server.ack_events(server, notice, view.cursor) do
      {:ok, view}
    end
after
  2000 -> {:error, :event_not_observed}
end
```

In a LiveView or GenServer, keep the last applied cursor. If a read times out,
retry with the same notice and cursor. Once the batch applies, acknowledge the
new cursor with `Server.ack_events/4`. If the ACK reply is lost, retry just the
same acknowledgement. A valid ACK sends another notice if events remain, or
arms the reader for new activity. `:stale_notice` means that reference is
obsolete or belongs to another reader.

The default demand batch holds 64 events and up to 256 KiB of uncompressed
ETF items. An event that cannot fit even in an empty batch returns
`{:error, {:event_too_large, required_bytes}}`. Retry the same notice with a
larger limit or take a new history page. Use `Server.detach/2` when switching
conversations, and match notices against the current owner's PID.

A cursor from another owner, ahead of the head or behind the retention floor
returns `{:error, {:cursor_expired, current}}`. Read
`Server.history_page(server, projection: :chat, include_draft: true)`.
Apply it and acknowledge the outstanding notice with the page's
`event_cursor`. The snapshot includes the active root's visible answer and
narration, even when some deltas have expired. For guarded output, only
deltas marked `stream_checked?: true` are visible in the draft. The final
guard controls the accepted transcript. Each provisional channel
becomes `:omitted` after 1 MiB. The
page recovers the visible transcript and current owner status. An idle owner
can follow a failed turn with an expired terminal. Event replay can recover
terminal envelopes and their failure reasons only while they remain buffered.

If you need to look up a turn later, assign its `:request_id` at submission.
In a host worker, save a display-safe summary of the confirmed `Server.chat/3`
reply in your application database. For async turns, save the observed root
terminal from a host event consumer as it arrives. Use the authenticated scope,
conversation ID and request ID as the upsert key. A missed event or lost
reply leaves the per-request outcome unknown until you reconcile it.

Query `Server.pending/1` for current approval requests and `Server.receipt/2`
with any unresolved admission key. For a Jobs notification, obtain the key
from `Jobs.notification_key/1` or `Jobs.Durable.notification_key/2`. The
`:chat` page projects its `JobNotice` as activity. A missing receipt leaves
admission unresolved. An acknowledged receipt proves admission, which can
precede execution or completion.

## Stream a one-shot run

```elixir
agent = ExAgent.new(model: %ExAgent.Models.Test{label: "Hello from Elixir"})

ExAgent.run_stream(agent, "Hello!")
|> Enum.reduce(nil, fn
  {:text_delta, %{text: text}}, nil ->
    IO.write(text)
    nil

  {type, _} = terminal, nil when type in [:result, :error] ->
    terminal

  _element, nil ->
    nil
end)
# Prints "Hello from Elixir" as the deltas arrive.
# Returns {:result, result} or {:error, error}.
```

The stream yields typed `{type, data}` elements and ends with exactly one
terminal, `{:result, result}` (also for a durable pause) or
`{:error, %ExAgent.RunError{}}`:

| Element | Data |
| --- | --- |
| `:run_started` | `run_id`, `root_run_id`, `parent_run_id`, `attempt_id` |
| `:run_step_started` | `step` |
| `:steering_applied` | `step`, `correction_id` |
| `:run_handoff` | `step`, `from` (previous destination or nil), `to`, `call_ref` |
| `:text_delta`, `:commentary_delta`, `:thinking_delta` | `step`, `text` |
| `:tool_call_delta` | `step`, `index`, `tool`, `fragment` (only with `tool_call_deltas: true`) |
| `:output_partial` | `step`, `output` (a provisional string-keyed map or Ecto struct) |
| `:model_response` | `step`, `response` (the accepted response) |
| `:tool_call_started` | `step`, `tool`, `call_ref`, `call` (validated and authorized), `args_source` (`:model` or `:reviewer`) |
| `:tool_call_finished` | `step`, `tool`, `call_ref`, `return`, `duration_ms`, `duration_measured` |
| `:tool_data` | `step`, `call_ref`, `tool`, `part_id`, `name`, `data`, `transient` |
| `:approval_requested` | `continuation`, `pending` (item identifiers and optional `permission_rule`) |
| `:run_step_finished` | `step`, `outcome`: `:continued`, `:retry`, `:succeeded`, `:paused` or `:failed` |
| `{:child, lineage, element}` | a child's element, with `child_events: :all` |

Nested `Tool.CodeMode` calls add candidate fields `program_call_ref`,
`program_step` (the one-based index in the program) and `effect` to the
usual tool start and finish elements and their Server event payloads.
The existing `step` identifies the model round. The extra fields survive
content stripping. [Tool programs](tools-and-output.md#follow-the-step-receipts)

Structured streams sample completed JSON fields from the first offered output
call that starts sending arguments, or from text in native and prompted modes.
An incomplete field waits for its value and delimiter. JSON Schema drafts
contain only completed members and pass local validation with `required`
disabled. In Ecto drafts, missing fields keep their struct defaults and
present fields, including embeds, are cast. Output functions, changeset
validations, host validators and guardrails run on the complete candidate.
Render them as drafts. A retry starts a new step and can replace the draft.
Only `{:result, %{status: :succeeded, output: output}}` delivers accepted output.

Each request samples the first fragment, then every 16 fragments or 1 KiB of
new JSON, and flushes pending data before the model response. It emits up to
32 distinct updates (consecutive duplicates are suppressed). Processing stops
at 4,096 fragments or the smaller of 64 KiB and `:max_payload_bytes`. The
same byte limit applies to each draft and to the complete JSON event
payload, including its step. An oversized projection suppresses that sample.
Required virtual fields advertised by the output schema participate in the
partial cast. For plain Ecto structs the JSON projection includes changed
virtual values. A provider that delivers a whole
call can yield a single preview. An adapter without argument fragments can
yield none. The Server event projects the draft to JSON and
`Event.strip_content/1` clears its `:output`.

A tool streams progress or UI data with `ExAgent.RunContext.emit/4`; it never
enters the history or the result:

```elixir
Tool.new(name: "search", call: fn ctx, %{"q" => q} ->
  :ok = ExAgent.RunContext.emit(ctx, "status", %{phase: "querying"}, id: "status")
  rows = MyApp.search(q)
  :ok = ExAgent.RunContext.emit(ctx, "status", %{phase: "done", count: length(rows)}, id: "status")
  rows
end)
```

Emissions with the same `id:` update one UI part; `transient: true` keeps one
out of a Server's replay buffer. A call can emit 256 times; later emissions
return `{:error, :tool_data_limit}` and the call goes on. Delivery is
synchronous, so a slow consumer spends the tool's timeout.

With `child_events: :all`, children started with `ExAgent.run_child/4` (and
the delegation tools built on it) forward progress as
`{:child, %{run_id: id, parent_run_id: parent_id, root_run_id: root_id}, element}`.
A grandchild arrives once, with its own lineage. A Server publishes the same
progress with the child's lineage in the event envelope. The stream's
`:result` or `:error` closes the root. Each `run_child/4` returns its own
outcome directly to the caller inside the run.

A C7 Server also emits the candidate child lifecycle for a delegation built
with `:continuation`. Use `child_events: :all` on the turn or resume.
The child start carries its lineage, and `:child_run_stopped` carries the
observed status. Child drafts and step events stay within the durable child.
The events describe live attempts in the owner's bounded event buffer.
[Durable delegation](coordination.md#bind-a-durable-delegate)

Keep a catch-all clause for future element types. Every started root step
finishes once before the terminal, also on failure and pause. If the root
worker is killed, the stream ends with the error terminal alone.
Deltas can span tool and corrective-output requests; they are provisional until
the final validated result. A tool may already have performed its action
before the first delta arrives. If you stop reading, check the outcome with
the system that performed the action before retrying. Enumerating the same
stream again starts a fresh run and can repeat the action. Halting closes
owned resources. Resume or halt a suspended stream continuation from the
process that started enumeration. Either instruction raises `ArgumentError`
from another process. With a persisted continuation, halting during a model request
can leave its outcome uncertain. See [Reconcile an effect](durability-and-approvals.md#reconcile-an-effect).

Delivery is synchronous backpressure. The run and each of its tool tasks hand
over one element and wait until you demand the next, so a slow consumer slows
the run instead of filling a buffer. The stream releases its worker and
guardian before your reducer receives the terminal event. Suspending on an
element keeps the stream open for further demand.
If the guardian is unresponsive, cleanup can delay delivery of the terminal
while the owner waits up to one second before forcing shutdown.

Per model request, commentary, answer text and thinking share a limit of
4,096 fragments. Cumulative usage updates replace the previous snapshot.
Usage updates and tool argument previews are outside that fragment count.
The stream acknowledges each accepted fragment before delivery. If the worker
exits, the guardian reconstructs the acknowledged prefix in
`RunError.partial.pending_response`. A supplied `on_progress` callback receives
complete binary prefixes as the stream advances.
Custom streaming adapters should honor the request deadline and release their
resources when enumeration halts.
[Offline stream measurements](observability.md#model-attempt-and-stream-load)

With a stream guard, the first published draft also waits for review.
In the offline 1,024 B window probe, a 32 B delta arrived every step
with a 2 ms pause every eight deltas. The median first delta took about
9 ms longer to reach publication. [Guarded load](observability.md#reviewed-stream-load)

### Track a delegation in the stream

Use `call_ref` to track the root tool invocation and the tool return's
`status` to close it. The same reference is present on start and finish.
A provider can reuse its own call ID across model requests. This reducer
consumes the events from the [Plan example](coordination.md#delegate-an-attachment-and-track-it-in-plan).

```elixir
Enum.reduce(events, %{}, fn
  {:tool_call_started, %{call_ref: ref, call: %{tool_name: "inspect_chart"}}}, calls ->
    Map.put(calls, ref, :running)

  {:tool_call_finished, %{call_ref: ref, return: %{tool_name: "inspect_chart"} = result}}, calls ->
    Map.put(calls, ref, result.status)

  {:error, _}, calls ->
    Map.new(calls, fn
      {ref, :running} -> {ref, :interrupted}
      closed -> closed
    end)

  _event, calls ->
    calls
end)
```

A tool can call several children. If the UI needs separate receipts, emit a
`:tool_data` update for each outcome when `run_child/4` returns.

### Cancel a Mix batch with Ctrl-C

Run the offline recipe from the checkout on POSIX with Python 3.

```bash
EXAGENT_OFFLINE=1 MIX_ENV=test python3 examples/cancellable_batch.py \
  --output /tmp/research-batch.json --timeout 30000 --stall
```

Press Ctrl-C after `second waiting for model`. The launcher gives Mix its own
session and forwards terminal SIGINT as SIGUSR2. Elixir's `System.trap_signal/2`
handles `:sigusr2`. Its handler sends a cancellation message to the task caller.

A supervised task owns stream enumeration. The caller can stop that owner
while a request is waiting for its next element. Both the caller and every
run use the same absolute monotonic deadline. Ctrl-C exits 130 and deadline
expiry exits 124. Stream ownership cancels outstanding local work. External
effects may already have happened.

Each successful terminal contributes one row. The caller stages the output in
the destination directory, checks cancellation and deadline, then commits
with a rename. A cancellation or deadline observed before commit preserves
the previous file. Remove `--stall` to publish both rows. The Mix script is
`examples/cancellable_batch.exs`.

## Run work in the background

For a job that survives a deployment or node restart, use
[durable Oban jobs](recipes/continuation-jobs.md#durable-background-agents-and-tools-with-oban).
The process-backed API below is for volatile jobs.

A long tool call blocks the run and is killed by its timeout. `ExAgent.Jobs`
runs it as a supervised background job. Once the store acknowledges the
start, the model receives a job ID and can keep working or answer the user.

Supervise a distinct Jobs process per application scope. Use the same process
for submissions and queries. This example uses the process for the authorized
support scope. Give each scope its own child ID and process name.

```elixir
alias ExAgent.{Conversations, Jobs, Tool}
require Logger

key = {namespace, conversation_id}
jobs = MyApp.SupportJobs
jobs_child = Supervisor.child_spec({Jobs, name: jobs, namespace: namespace}, id: jobs)

research =
  Jobs.agent_tool(
    jobs: jobs,
    name: "research",
    description: "Research a topic in depth. Takes minutes.",
    agent: research_agent,
    notify: fn job, _ctx ->
      destination = Conversations.via(MyApp.Chats, key)

      with {:error, reason} <- Jobs.notify_server(destination, job) do
        category = if is_atom(reason), do: reason, else: :admission_error
        Logger.warning("Notification for job #{job.id} returned #{category}")
      end
    end
  )

crawl_tool = Tool.new(
  name: "crawl",
  parameters_json_schema: %{type: "object"},
  takes_ctx: true,
  call: fn ctx, args -> ctx.deps.crawl.(args) end
)

crawl = Jobs.background(crawl_tool, jobs: jobs, notify: nil)
agent = ExAgent.new(model: model, tools: [research, crawl | Jobs.tools(jobs, max_wait_seconds: 15)])
```

Set `takes_ctx: true` on `Tool.new/1` for a callback that takes context and
arguments. Pass the tool to `Jobs.background/2`. `Jobs.tools/2` adds
`job_status`, `wait_job` and `cancel_job`. The example caps each model wait at
15 seconds. Host waits in both backends take an integer in
`1..4_294_962_295` milliseconds. Use `status/2` for a single observation.
Both backends return a `%ExAgent.Jobs.Job{}` for a confirmed state.
Volatile snapshots include timestamps. Durable snapshots include the
persisted notice state in `:notification`.

`Jobs.cancel/3` takes a relative `timeout:` for the local store control.
The default is 5,000 ms, including lookup. A timed-out lookup returns
`:unavailable`. If a dispatched cancellation loses its acknowledgement,
it returns `:result_unconfirmed`. Check the same job with `Jobs.status/2`.

`job_status` and `wait_job` return the same JSON fields in both backends.
A confirmed snapshot includes `job_id`, `name` and `status`, with any
available `result`, `error` and `notification`. A query without a confirmed
snapshot has `status: "unknown"` and includes the requested `job_id`, a
stable `code` and a short `message`. Match `code` for decisions such as
`"not_found"` or `"unavailable"`. A durable wait without a read in budget
can also return `"timeout"`.

`Conversations.via/2` addresses the active owner. Use `Conversations.ensure/2`
first if delivery should reactivate an evicted conversation. `Jobs.notify_server/2`
submits a turn with the job ID as its `request_id`. The run receives a
`%ExAgent.Message.Part.JobNotice{job_id: id, status: status, tool_name: name}`.
The candidate `:follow_up` field is `String.t() | nil`. It is the saved
topic on a scheduled follow-up and `nil` on other job notices. For example,
use this `Models.Test` callback at the request opened by a job notice.

```elixir
alias ExAgent.Message.Part.JobNotice

model = %ExAgent.Models.Test{
  script: [
    fn messages, _params ->
      case Enum.find(List.last(messages).parts, &is_struct(&1, JobNotice)) do
        %JobNotice{follow_up: topic} when is_binary(topic) -> "Reminder: #{topic}"
        %JobNotice{job_id: id} -> "Job #{id} has settled."
      end
    end
  ]
}
```

[Schedule a follow-up](durability-and-approvals.md#schedule-a-reminder-without-pausing-the-chat)

The model can call `job_status` with `%{"job_id" => id}` to fetch the retained
result or diagnostic from the scoped Jobs process. `wait_job` can also read the
result while the configured notice starts its own turn and appears as activity
in the chat. Choose query-only delivery with `notify: nil` or by omitting
`:notify`. A durable worker selects query-only delivery by resolving its Server
destination to `nil`.

Keep the `:notify` callback short and handle delivery errors inside it: Jobs
discards its return value. A job with `:notify` reserves a notification slot at
admission, so a start can return `{:error, :busy}` while notification slots are
full. On `{:error, :queue_full}` the Server refused the turn; resend when it has
room. On `{:error, {:delivery_unconfirmed, job_id}}` the turn may still run, so
query `Server.receipt(server, Jobs.notification_key(job))` within the retry window.

A submission that returns `"unknown"` keeps its job ID: the job can still start
after the call timed out, so check `job_status` or the host's business record
before resubmitting. If a background agent pauses for approval, its job ends
`"failed"`; [review and resume the pending run](durability-and-approvals.md#use-persisted-approval)
with the child's store and execution ID.

Jobs are volatile and bounded (`:max_running`, `:max_finished`,
`:max_result_bytes`, `:timeout`) and are lost on restart. A job runs outside the
run that started it: that run's deadline, usage limits and cancellation do not
apply. Permissions control submission and model queries independently. A query
returns job output as ordinary untrusted tool data. For a
dashboard, `Jobs.list(jobs, status: :running, limit: 10)` returns
`{:ok, jobs}` with up to ten active jobs, newest first, or `{:error, :unavailable}`. `ExAgent.Jobs` documents every return
value, the timeout and result-encoding rules, and failure texts.

## Cancel and checkpoint

Keep the `run_id` from an admission receipt to cancel that specific turn.
Use the same command with the ID from a `:run_started` event or a
paused continuation reference.

```elixir
ExAgent.Server.abort_run(server, receipt.run_id)
```

`Server.turns/2` reads a running, paused or blocked turn and the queue in
dispatch order, up to `:max_pending` plus one. It returns `run_id`,
`request_id`, `admission_key` when available, and `status` for each turn.
Authorize the conversation before reading it. A queued turn with
`:cancellation_unconfirmed` is held from dispatch. The queue is local to
the owner. Keep the key to read a retained receipt after reconnecting.
An interrupted C7 turn appears as `:blocked` after a new owner restores
the conversation. Use its original run ID to cancel the observed claim.
Fresh submissions to a blocked owner return `{:error, :continuation_pending}`.
An unconfirmed checkpoint returns `{:error, :checkpoint_pending}` instead.
Existing receipts still resolve by their original keys.

If the turn is queued with a live key, the owner first records the
cancellation by CAS on the admission receipt. It then releases the queued
bytes and emits
`:server_request_cancelled` with `payload.status: :cancelled_before_start`.
The event and receipt carry the reserved run and request IDs and the
same confirmed receipt revision. C7 receipts survive owner replacement
until the original key expires. `Server.receipt/3` and same-key retries
return the terminal, even after the event cursor expires. Without a live
key, the queued cancellation is process-local.

After `{:error, :result_unconfirmed}`, read `Server.receipt/3` with the
original key or retry the same abort. The target stays fenced from
dispatch if the Store still shows `:admitted`. The owner retries
resolution when draining the queue. If dispatch had already won the
race, the abort targets the active turn with that ID.

For an active or paused cancellation, use `payload.status: :cancelled`
when the cancellation is settled. For a confirmed C7 cancellation both the
original and restored owner report `payload.partial` from the turn's journal.
It counts all model request and tool call admissions, including a request
still in flight. Confirmed counts and any price subtotal remain available.
When a model response is missing the full cost stays unknown.

For a paused or recovered C7 turn, the Store compares the run ID, record
lifetime and journal revision observed by the Server. A competing write returns
`{:error, :continuation_abort_conflict}`. Inspect the current journal before
issuing another command. A resumed continuation keeps its run ID.
The cancellation compares either the ready revision or the current worker's
claim. The journal orders active cancellation against `finish`. If `finish`
already won, `abort_run/3` returns `{:error, :run_not_active}` and the
worker's confirmed terminal is published through the usual path.
The same targeted command can cancel a restored claim before or after the
lease expires. It checks the observed record lifetime and attempt. If a
different attempt has since claimed the turn, it returns
`{:error, :continuation_abort_conflict}`.

Once the Store confirms a C7 cancellation, PubSub and
demand readers receive the same root `:server_request_cancelled` event with
the original run ID, request ID and confirmed atomic revision. The CAS
retires the unfinished turn from history and preserves earlier accepted
messages. An unconfirmed model request leaves its intent and unknown cost
in the journal. With
`payload.status: :cancelled`, the Server can accept and drain turns without
a reset, even after restart. Render `:uncertain` as pending reconciliation
and inspect the effect through `Server.continuation/2`. An admitted tool
intent can still take effect. Reconcile it using a verified outcome.
For an external deferral, record the confirmed result with
`Server.supply_result/4`. When that write closes the cancellation, the
Server emits `:deferred_result_supplied` followed by a single
`:server_request_cancelled` with `payload.status: :cancelled` and the
reconciliation revision. A receipt replay leaves the event stream unchanged.
An authorized external `Continuation.decide/4` can also cancel a live claim.
The owner checks the journal when the worker returns with a failure or
its renewal discovers the lost claim. It publishes the confirmed
cancellation and releases the turn. For a blocked cancellation, the owner
checks for a `Continuation.reconcile/5` that settles the effect. It emits
one `:cancelled` event with the reconciliation revision and drains the queue.
[Recover uncertainty](durability-and-approvals.md#recover-uncertainty-explicitly)

`Server.abort/2` acts on the Server's current work, so repeating it can cancel
the next queued turn once it starts. It uses the observed revision when the
current turn is a C7 pause. Tool effects already performed remain in effect.
When the Server is `:blocked`, `:ok` from `abort/2` can confirm the fence
and leave it `:blocked` with an `:uncertain` continuation. Inspect
`Server.continuation/2` for the effect that still needs reconciliation.
If the worker failed with `:continuation_lease_expired` or
`:continuation_lease_unconfirmed`, wait for the stored claim horizon before
using `Server.abort/2` to close the interrupted turn. If effects still need
reconciliation, the conversation remains blocked until they are resolved.
The Server forcibly stops its direct run task and waits for it to
exit. Owned descendants are cleaned up by their own monitors. A remote
operation may still complete, and a native call that cannot be interrupted
can delay local task termination.

With a Store configured, an unconfirmed save returns
`ExAgent.CheckpointError`. The Server retains the pending checkpoint in
memory and blocks further persistent mutations with
`{:error, :checkpoint_pending}`. Retry the exact save with
`Server.checkpoint/2`. It returns `:ok` once nothing is pending, or another
`CheckpointError` if the save is still unconfirmed.
When the retry confirms a C7 cancellation, the live owner
emits the event for its original revision. After an owner restart, query
the persisted continuation for the outcome.

`abort/2`, `abort_run/3`, `reset/2`, `checkpoint/2` and `set_model/3` return
`{:error, :unavailable}` when no Server process exists and
`{:error, :result_unconfirmed}` when the call exits without a reply.

- For cancellation, check terminal events for the original run ID or inspect
  its continuation record. `:run_not_active` means the owner had no
  cancellable turn for that run ID when it handled the command.
- Check the history and revision before repeating `reset/2`. A later turn may
  already have added new history.
- Use `checkpoint/2` to retry the pending save on a live Server. After a restart,
  inspect the restored history or continuation record.
- Configure the desired model when restarting. On a live Server, check for
  intervening changes before repeating `set_model/3`. Replacing a stateful
  model can reset its progress.

[Durability and approvals](durability-and-approvals.md) explains the difference
between conversation snapshots and resumable execution.

API: `ExAgent.Server`, `ExAgent.Jobs`,
`ExAgent.Event`, `ExAgent.PubSub`,
`ExAgent.run_stream/3`.
