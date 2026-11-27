# Coordinate agents

For durable typed shared state, configure `shared_state_codec: MyCodec` on
`Session.start_link/1`. Implement `c:ExAgent.Session.StateCodec.encode/1` to return
portable JSON and `decode/1` to return the application's state. Supply that module
again on restart: snapshots never choose code. Session checks snapshot structure,
identity, roster, policy identity and continuation bindings before decode, then
restores its policy with the decoded state. Keep callbacks pure. If the codec
fails or its output cannot be converted to JSON, the session keeps the new
state in memory and blocks further turns. The checkpoint error reports a
fixed encoding diagnostic. Its `result` can contain application state.
After correcting the encoding failure, call `Session.checkpoint/2` to save
the pending revision. Restarting before that save restores the last
confirmed revision. Omitting the codec keeps ordinary JSON shared state.

Choose coordination according to the state and ownership you need. Adding more
agents does not require a fixed researcher, worker and reviewer pipeline.

| Pattern | Public entry | Use when |
|---|---|---|
| A helper exposed as a parent tool | `Coordination.delegation_tool/2` | The parent decides when to call a specialist. |
| A specialist finishes the user's turn | `ExAgent.Handoff` | The current model chooses a destination from a host catalog. |
| Several participants taking turns | `Session` and a `TurnPolicy` | Shared state needs one writer and explicit turn ownership. |
| A resumable sequence | `Coordination.Composition` | Completed steps must survive a pause or restart. |
| A selected branch, bounded parallel branches or a list of items | `Coordination.Flow` | The host needs explicit routing or bounded fan-out. |

Composition and Flow are stable host-defined APIs from 3.0 with bounded supported
combinations. They do not provide a general distributed workflow engine.

## Let a model hand off the turn

Register an agent with `Handoff.new(id: "returns", description: "...", agent: specialist)`
and pass it in `ExAgent.new(handoffs: [destination], ...)`. The model can call
`transfer_to_returns` with an optional `note`. Give the destination a description
that tells the model when to use it. The generated name participates in the same
`Permissions`, approvals and tool guardrails as other function tools.
Run the complete script with
`EXAGENT_OFFLINE=1 MIX_ENV=test mix run examples/model_handoff.exs`.

One transfer may be requested per batch. Competing transfers fail with
`:multiple_handoffs` before any call in the batch runs, including an output
function. When a batch contains one transfer and a structured output call,
the normal output-tool precedence applies.
A transfer starts only after the batch settles without a fatal error. The
specialist makes the next model request and its answer becomes the run's
output. `result.handoff_target` identifies the last destination. The root
keeps its run ID, deadline, approvals, counters and ledger. Destination
limits tighten the remaining budget. Destination output uses its own schema.
Output validators from each phase and accumulated tool and output guardrails
still apply.

The specialist sees its own instructions and a text view of recent conversation
and tool results. The view omits tool arguments, provider IDs, hidden reasoning
and signatures. Rejected calls produce a fixed status notice in this view,
without the argument diagnostics or paths. A reviewer can replace the
transfer note via an approval edit.
`:max_history_bytes` on the destination bounds the handoff payload, including any
attachments, with a 64 KiB default. The current run's retention limits also apply.
`share_images: true` grants the destination access to images on the latest
user input and typed images returned by this batch, within the byte budget.
The destination model must declare `supports_image_input: true`. Fallback
requires that capability on every candidate. The source retains its native
messages for host reads. New turns on a catalog-enabled agent present older
turns to the model as a bounded text view, so a different provider's signed
replies can remain in the stored history.

`run/3`, `run_stream/3` and `Server` execute the same turn. The stream and Server
emit `:run_handoff` with the destination ID, previous destination when present,
step and opaque call reference. In `Server`, subsequent turns start on the
configured source agent. Chat history displays accepted assistant output for
catalog-enabled agents.

In a volatile `Session`, set `:ref` on the source and destination participants to
their agent definitions, and use the destination's ID as its roster ID. Call
`Session.chat(session, source_id, prompt)` when the source may act. The Session
checks the roster and its policy's `handoff/3` at the batch boundary. The successor
becomes the current participant and answers as part of the same run. Read the
`:session_turn_changed` event with `via: :model_handoff`, and call `end_turn/3`
when the participant is ready to advance the policy.

### Share audio with a destination

Set `share_audio: true` on the destination that may receive a recording.

```elixir
Handoff.new(
  id: "audio",
  description: "Answer questions about a recording",
  agent: ExAgent.new(model: "google:gemini-3.5-flash-lite"),
  share_audio: true,
  max_history_bytes: 131_072
)
```

The grant defaults to false. It covers portable `file` parts with an
`audio/` MIME type on the latest turn input. Each hop needs its own grant
and can forward only clips it received. Earlier turns and tool returns
provide no audio attachments. The text view renders audio inputs as
`[audio attachment]`. Shared audio parts carry their Base64 bytes and
MIME and omit their filenames. The text view can show the names of other
files as `[file filename]`.

The sum of the selected attachments' encoded sizes can use at most half
the effective view budget. Each attachment is sized as an ExAgent term.
Images use that budget first. Audio clips use the remainder in input
order. An oversized clip is skipped and a later one can still fit. The
destination's `:max_history_bytes` and the run's payload and remaining
history limits bound the view.

The final request is checked after request hooks. If it carries audio and
the effective model lacks `supports_audio_input`, the run returns
`{:unsupported, :handoff_audio_input}` before dispatch. Every leaf in a
Fallback must advertise audio input. The adapter still validates the
selected clips. [Gemini audio input](models-and-limits.md#attach-audio-to-a-gemini-turn)

Host history retains the original parts and filenames. The destination
can receive the selected clips again on its later requests. A C7 journal
retains the admitted view, including selected audio, along with the
canonical history. Resuming a committed transfer uses the saved view
verbatim, including any text produced by an earlier reader. The transfer
event carries identity only. Treat
full history, diagnostic records and content-enabled traces or fixtures
as private data. Apply the host's expiry policy to snapshots, journals
and backups.

### Share provider file references with a destination

Set `share_file_references: true` on each destination whose credentials
may use the file. The grant defaults to false. Each hop can share
references from its latest input within the shared attachment budget.
Images and audio use that budget first. The text transcript uses
`[file attachment]`. An ungranted destination receives the text view.

The effective destination model and all its Fallback leaves must support
the provider and MIME. C7 seals the grant and the selected references
in the transfer view. Its canonical history retains the original parts.
Verify permission and expiry for the destination credentials before
running or resuming. [Reference setup](models-and-limits.md#attach-a-provider-hosted-pdf-to-a-gemini-turn)

### Resume a persisted transfer

Root agent continuations, Server and Jobs.Durable accept handoff catalogs.
Use the same agent definition and a `:model_codec` that handles each model
in its catalog. A handoff checkpoint binds the destination's fingerprint,
the effective arguments, the settled batch, the audio grant and any
destination guardrail policy. Any input guardrail certifies the same
bounded view the transition stores. The successor starts after that
checkpoint is acknowledged and its input check allows the transfer.
If the acknowledgement is lost, use
`Continuation.retry_checkpoint/2` and recover the expired claim as usual.
The cursor resumes at the successor, including when it has an approval in
the inbox. The stream event is emitted on the attempt that observes the new
commit. Use the stored continuation when recovering after owner loss.

For an edit, pass `tool: Handoff.tool(destination)` to
`Continuation.decide/4`. Provide the original catalog on resume. A
changed catalog yields `:continuation_handoff_catalog_changed` before
claiming the record. Version the continuation definition when changing
opaque settings such as callback captures. The executable example above
also demonstrates a C7 approval edit and resume.

To version a specialist's guardrails independently, give its destination
a policy reference.

```elixir
Handoff.new(
  id: "returns",
  description: "Handle a return",
  agent: specialist,
  policy: %{"id" => "returns-guardrails", "version" => "1"}
)
```

Every destination without `:policy` uses the root continuation's policy
reference, including destinations nested under a specialist with its own
policy. Keep the original references and ordered rules for pending runs.
A change returns `:continuation_guardrail_policy_changed` before claiming the
record or loading model state.

Composition, Flow and persisted Session chat still reject model-directed
transfer. C7 handoff catalogues require static tools and exclude durable delegation,
custom tool rehydration and
context overflow recovery. Unconfirmed effects and result hooks can block
the batch.
[Recovery and limits](durability-and-approvals.md#recover-a-persisted-handoff)

## Delegate inside the parent's scope

```elixir
alias ExAgent.Message.{Part.ToolCall, Usage}

usage = %Usage{input_tokens: 1, output_tokens: 1}
helper = ExAgent.new(model: %ExAgent.Models.Test{label: "A concise summary.", usage: usage})
delegate = ExAgent.Coordination.delegation_tool(helper, name: "summarize")

model = %ExAgent.Models.Test{
  usage: usage,
  script: [
    {:tool_calls, [
      %ToolCall{tool_name: "summarize", tool_call_id: "summary-1",
        args: %{"prompt" => "Summarize this note."}}
    ]},
    "Summary received."
  ]
}

parent = ExAgent.new(model: model, tools: [delegate])
{:ok, result} = ExAgent.run(parent, "Summarize my note.")
result.output
# => "Summary received."
```

The helper inherits ancestor permissions and limits. Its reported work is part
of the parent's inclusive totals. For a custom auxiliary call, use
`ExAgent.run_child/4` with the current `RunContext`; an unrelated `ExAgent.run/3`
does not establish that parent scope.
Pass a policy from `ExAgent.Permissions.new!/1` or `nil` for `:permissions`.
An invalid policy fails scope admission before the child's model is called.

When a tool returns an error from `ExAgent.run_child/4`, the parent reports
`{:tool_execution_failed, name, child_reason}` when the cause fits its error
budget. The parent's history keeps a fixed notice, not the child's reason.
An `:unknown` tool result in the child's retained new history also
makes the enclosing tool result `:unknown`. History limits can omit that
evidence. Check the child's receipt before repeating the delegation. If a
durable delegation returns
`:execution_uncertain`, read the continuation record and follow the
[recovery procedure](durability-and-approvals.md#recover-uncertainty-explicitly).

### Bind a durable delegate

A Server with C7 requires a `:continuation` descriptor on the delegation
tool. A plain `run_child/4` or a delegation tool without the descriptor
fails with the child reason `:continuation_child_descriptor_required`.
Use the exact child definition and codec for initial execution and recovery.

The example uses the `helper` Test model from above. In a deployed host,
use the child model's own continuation codec.

```elixir
alias ExAgent.{Catalog, Coordination, Models.Test}

codec = %{
  dump: fn %Test{index: index} -> {:ok, %{"index" => index}} end,
  load: fn %Test{} = model, %{"index" => index} -> {:ok, %{model | index: index}} end
}

policy = %{"id" => "summarizer-policy", "version" => "1"}
model_ref = %{"id" => "summarizer-model", "version" => "1"}

{:ok, ref} =
  Catalog.fingerprint(id: "summarizer", agent: helper, policy: policy,
    model_ref: model_ref, model_codec: codec)

binding = %{definition: ref, policy: policy, model_ref: model_ref, model_codec: codec}
delegate = Coordination.delegation_tool(helper, name: "summarize", continuation: binding)
helper_entry = {ref, helper, binding}
```

Add `delegate` to the parent's tools. Include `helper_entry` alongside the
root entry in the trusted catalogue passed to `Server`, or returned by
`Agents.Chat.catalog/2` in the generated host. Keep versions needed by open
runs in that catalogue. With `child_events: :all`, the durable Server emits
the child's start and observed stop with the root's lineage.
[Phoenix AG-UI](recipes/framework-integrations.md#serve-ag-ui-from-phoenix)

### Delegate an attachment and track it in Plan

`delegation_tool/2` accepts a string prompt from the model. For an attachment,
use a host tool to select approved content from `ctx.deps` and pass the parts
to `run_child/4`. The child receives a new prompt, inherits deps by default
and shares the parent's permissions, budget and deadline.

```elixir
alias ExAgent.{Message, Models.Test, Plan, Tool, UsageLimits}
alias ExAgent.Message.Part

png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGP4DwABAQEAsTj2FAAAAABJRU5ErkJggg=="
check_image = fn messages, _params ->
  [%Part.User{content: [_, %{"type" => "image", "data" => ^png}]}] =
    Message.parts(messages)
  "Chart attached."
end
specialist = ExAgent.new(model: %Test{script: [check_image]})

inspect_chart = Tool.new(name: "inspect_chart", call: fn ctx, _ ->
  parts = [
    %{type: "text", text: "Check Figure 1."},
    %{type: "image", data: ctx.deps.chart, media_type: "image/png"}
  ]

  with {:ok, child} <- ExAgent.run_child(ctx, specialist, parts), do: {:ok, child.output}
end)

call = fn name, id, args ->
  {:tool_calls, [%Part.ToolCall{tool_name: name, tool_call_id: id, args: args}]}
end
write_plan = fn status ->
  item = %{"id" => "chart", "content" => "Check Figure 1", "status" => status}
  call.("write_todos", status, %{"items" => [item]})
end
complete_plan = fn messages, _params ->
  [%Part.ToolReturn{status: :succeeded}] =
    for %Part.ToolReturn{tool_name: "inspect_chart"} = part <- Message.parts(messages), do: part
  write_plan.("completed")
end

model = %Test{script: [
  write_plan.("pending"), call.("inspect_chart", "chart-1", %{}),
  complete_plan, "Figure checked."
]}
parent = ExAgent.new(model: model, tools: [inspect_chart], capabilities: [Plan.capability()],
  usage_limits: %UsageLimits{request_limit: 5})

events = Enum.to_list(ExAgent.run_stream(parent, "Check the document.",
  deps: %{chart: png}, child_events: :all))
{:result, result} = List.last(events)
result.plan
```

The final Plan has one completed item. The root counts five admitted requests,
including the specialist. `run_child/4` here uses volatile delegation.
See [Plan and workspace](memory.md#give-a-run-a-plan-and-a-workspace) and
[stream progress](runtime-and-events.md#track-a-delegation-in-the-stream).

## Consult a stronger model

`ExAgent.Tool.Advisor` lets a fast model ask a more capable one for guidance
when it is stuck or before a risky step. The advisor sees a bounded text
transcript of the conversation and the question, has no tools, and its usage
counts toward the parent's totals in ordinary runs:

```elixir
advisor = ExAgent.Tool.Advisor.new(model: strong_model, max_uses: 3)
agent = ExAgent.new(model: fast_model, tools: [advisor | tools])
```

`max_uses` limits consultations per user message. If the advisor fails or
takes longer than its `:timeout` (default 120 s, independent of the run's
`:tool_timeout`), the agent gets a note saying so and continues on its own.

In a durable run, Advisor returns that notice before consulting if the run
or an ancestor sets a request, token, cost or model concurrency limit.
This applies even when some capacity remains or a resumed definition is
more permissive than the stored authority. Use a delegation with a durable
descriptor to consult another model under those limits. With only tool
limits or a deadline, Advisor can still consult in a separate run under
the inherited deadline. Its reported token usage is contributed via the
tool result and the separate request stays outside the durable request
count.

## Give shared state one writer

```elixir
alias ExAgent.Session
alias ExAgent.Session.Participant

{:ok, session} = Session.start_link(
  shared_state: %{notes: []},
  participants: [
    Participant.new(id: "writer", kind: :agent),
    Participant.new(id: "editor", kind: :human)
  ],
  policy: {:initiative, order: ["writer", "editor"]}
)

{:ok, "writer"} = Session.start(session)
{:ok, state, "editor"} = Session.take_turn(session, "writer", fn current ->
  {:ok, %{current | notes: ["Draft ready" | current.notes]}}
end)
state.notes
# => ["Draft ready"]
```

Session owns mutations. Each participant's Server keeps its own conversation
history. The host chooses which shared state to include in the next prompt,
as in the [round-robin example](https://github.com/akorda-software/exagent/blob/main/examples/multi_agent_session.exs).
Tools can also read or update the state through a `Session.SharedState` handle
in `RunContext.deps`, as in the [D&D example](https://github.com/akorda-software/exagent/blob/main/examples/dnd_session.exs).
A human participant takes an application-controlled turn.

A supervised Session keeps its generated `:session_id` across restarts of
the same child. A Store can then restore its roster, turn and shared state.
Supply an explicit `:session_id` to restore it from a newly built supervision
tree or across VM restarts. `Session.child_spec/1` uses
`{:exagent_session, session_id}` as the child ID, so one supervisor can host
several sessions, and `restart: :transient`, so a Session stopped normally is
not restarted. Pass `{ExAgent.Session, opts}` or override the spec with
`Supervisor.child_spec/2`.

On restore, the saved roster determines who belongs to the session. The
`:participants` supplied at startup reattach live refs and metadata to
saved IDs of the same kind. A member who left stays out, even if the
supervisor still has that ID in its child specification. Members added
since startup keep their saved ID and kind. Use `Session.join/3` to add a
member or supply a fresh ref for an existing one.

A kind mismatch or a continuation binding configured for an absent member
stops startup with `{:error, {:restore_failed, :snapshot_roster_mismatch}}`.
When a bound member has successfully left, remove its binding from the
startup options before restarting.

With a Store, use integers or valid UTF-8 strings as participant IDs. An
invalid ID in the initial roster makes `Session.start_link/1` raise
`ArgumentError` for `:participants` in the caller, like any other invalid
option value. `{:error, {:restore_failed, reason}}` is reserved for Store load,
decode and snapshot failures. `Session.join/3` rejects an invalid ID with
`{:error, :invalid_participants}` before changing the roster. If an
earlier version left a Session blocked on a checkpoint because of such an
ID, restore the last confirmed snapshot and use a persistible ID.

Without a Store, a participant ID can be any non-`nil` Elixir term.
The built-in policies use exact map-key identity when assigning a turn or
removing a member. Keep the original ID when handing off or ending a turn.
For example, `1` and `1.0` identify different participants.

With the `:supervisor` turn policy, name the supervisor and workers from
the initial roster. Each worker gets one slot, in the order you specify.
You can omit observers from the rotation, or use `workers: []` to start
with the supervisor alone taking turns. Workers added by `Session.join/3`
enter at the end of the rotation.

When writing a custom `ExAgent.Session.TurnPolicy`, capture the order you
need from `opts[:participants]` in `init/1`. Later callbacks receive the
current roster with live refs and metadata in `context.participants`; that
list has no guaranteed scheduling order. Use `can_act?/3` only to check
eligibility. A single `take_turn/4` can check the outgoing actor and then
check the incoming actor more than once before the checkpoint. Advance a
scheduling cursor in the policy state returned by `next_participant/2`.

To observe the first turn of a session configured with `pubsub: :local`,
subscribe before calling `Session.start/2`. This works with a generated ID.

```elixir
{:ok, %{session_id: id, namespace: namespace}} = ExAgent.Session.health(session)
topic = ExAgent.Event.session_topic(id, namespace)
:ok = ExAgent.PubSub.subscribe(ExAgent.PubSub.normalize(:local), topic)
```

When the policy runs out of turns, Session clears the current
participant, enters `:done` and publishes `:session_done`. Use
`payload.persistence` to check whether the transition was saved. The process
stays alive and hosts use `Session.close/2` to move it to `:closed`. Restoring a
snapshot loads the saved status without publishing the transition again.
`Session.start/2` on an empty roster returns `{:error, :no_participants}` and
leaves the session in `:created` without events or a checkpoint; join a member
and start again. When the policy has no turn to give at start, the session
moves to `:done`, publishes `:session_started` and `:session_done`, and the
call returns `{:ok, :done}`.

A delayed form submission can arrive when the same participant has the turn
again. For a versioned draft, start with `%{"version" => 0, "notes" => []}`
and carry the version shown on the form as `displayed_version`. Compare it
inside the change callback and increment it on every edit to the draft:

```elixir
ExAgent.Session.take_turn(session, "writer", fn
  %{"version" => ^displayed_version, "notes" => notes} = state ->
    {:ok, %{state | "version" => displayed_version + 1, "notes" => [submitted_note | notes]}}

  _ ->
    {:error, :stale_state}
end)
```

On `:stale_state`, reload the draft for review. The session keeps the current
participant's turn.

Each Session error has one meaning. `{:error, :not_a_participant}` names an ID
outside the roster, and `{:error, :not_your_turn}` a member the policy does
not allow to act now. `{:error, :continuation_pending}` means a bound
continuation still waits for `Session.complete_turn/5` or
`Session.reconcile_turn/4`; `health.continuation_blocked` reports its
participant and reason. `{:error, :checkpoint_pending}` means an earlier
change is not saved yet: call `Session.checkpoint/2` first.

Every mutation takes a trailing keyword list whose only option is `:timeout`,
5000 ms by default and `:infinity` for `checkpoint/2`, `complete_turn/5` and
`reconcile_turn/4`. `{:error, :unavailable}` means no process had that pid or
name, so nothing was sent and the call can be repeated. A mutation returns
`{:error, :result_unconfirmed}` when the call exits without a reply. The
Session may still apply the change. Inspect the current
state and revision, or restore the Session from its Store before inspecting
them. If the Session dies abnormally, a caller linked to it must trap exits
to receive the tuple. A callback that calls a mutation on its own Session is
a programming error that also returns this tuple. If you retry, keep the original
`displayed_version`.
Once the first change advances the version, a retry that reaches the callback
returns `:stale_state`. For an unversioned change, check the current state
to determine whether the edit is still needed before resending it.

## Add durable orchestration

Start from the [coordination recipes](recipes/coordination-recipes.md)
and runnable `examples/coordination_workflows.exs`. They show versioned trusted
definitions, input mappings, output bindings and continuation configuration.
`Composition.run/3` requires a continuation Writer configuration; construction
does not execute callbacks or recover configuration from serialized data.

Use `Composition.run/3` and `Composition.resume/3` for sequences, and
`Flow.run/3` and `Flow.resume/3` for routers, parallel branches and manifests. Passing
a Flow to either sequence function raises `ArgumentError` before accessing the Store.

Both workflows return `%ExAgent.Coordination.Result{}`. Inspect each declared
step for its messages, output, omission marker and portable error. As in
`ExAgent.Result`, a step's `output_name` is the output tool its model chose,
such as a union branch, and is `nil` for text and native output. A root
failure during execution identifies the affected step in `error_step_id`.
An attached step can fail before its first model request or after a confirmed
tool batch or output retry. If request admission refuses a usage limit, the
step deadline or provider quota, the workflow records `:failed` once every
effect of that branch is known. Exhausting `max_steps` at that request
boundary also closes the step. A `:collect` Flow keeps the failure in its
ordered outcomes and continues other eligible branches. A sequence or
`:fail_fast` Flow stops. Its live `RunError.reason` carries the original
reason, such as `{:usage_limit_exceeded, :requests, 0}`. Resuming returns
`{:workflow_failed, error}` with the same error stored on the failed step.

Read `step.error["details"]["reason"]` for `"usage_limit_exceeded"`,
`"deadline_exceeded"`, `"rate_limited"` or `"max_steps_exceeded"`. Usage
refusals include the limit name in `"limit"`. The live error carries the
quota key and wait estimate. A model intent whose outcome is unknown still
requires explicit recovery, even when the caller saw a timeout.

A direct Flow branch can also fail after its model confirms a structured
output-tool response. [Declare every output validator pure](tools-and-output.md#check-the-final-answer)
and version the chain in the step's `:output_ref`. A returned
`{:error, reason}` certifies the veto. Flow closes the branch after its
workers have drained and its effects are known. In `:collect` the merge
receives the failed outcome with a nil output and the portable error.
`{:retry, message}` sends a correction to the model using the ordinary
output-retry budget.
`:fail_fast` stops admitting branches and reports the veto as
`{:output_validation_failed, reason}` in the live run. The same policies
apply to the selected branch of a router.

If a validator returns `{:error, reason}` and any validator in the chain
lacks the pure declaration, the live error includes
`hint: :flow_output_veto_requires_pure_validators`. Its message explains
how to declare a deterministic, side-effect-free chain. The uncertified
failure stops the workflow with its claim held, including with `:collect`.

Inspect `step.error["details"]["reason"]` for `"output_validation_failed"`.
`"validator_reason"` carries a short atom reason as a string when it
matches `[A-Za-z0-9_.-]{1,64}`. It is nil for other reasons. After an owner
crash, recover the expired claim and resume with the matching binding.
Flow closes a certified veto before loading that branch's callbacks.
Its confirmed model and tool effects are read from the journal.

If a Flow fails, inspect `error.partial.error_phase`. A confirmed selector
failure gives `:select`, and a confirmed merge failure gives `:merge`.
A failure during branch restore preparation gives `:prepare`. A lost checkpoint acknowledgement
with a pending retry token reports `:checkpoint`. Resolve the checkpoint before
attributing the failure to a callback. For a sequence, the reported failure
phases are `:open`, `:prepare`, `:mapping`, `:execute` and `:checkpoint`.

Input, select and merge return `{:ok, value}` or `{:error, reason}`.
The live failure is `{:callback_failed, phase, reason}`. Resuming a failed Flow or sequence
returns `{:workflow_failed, portable_error}`, without calling the selector
or merge again. Older records retain their original diagnostic text; the
phase is also available when reading those records.

If an earlier version already claimed the ID after this mistake, inspect
the record with `ExAgent.Continuation.get/2`. For an idle Flow with an
expired claim, use `ExAgent.Continuation.recover/3` with the current revision.
Once it is ready, pass the `:continuation` from the recovery reply or a fresh
`Continuation.get/2` read to `Flow.resume/3` with the original Flow definition.

### Recover a workflow after an owner crash

Read `:lease_until` in the current details and recover after the claim expires.
Use the original workflow definition and continuation configuration. Here
`recovery_id` is the host's stable operation ID for this recovery attempt.

```elixir
alias ExAgent.Continuation
alias ExAgent.Coordination.Flow

{:ok, info} = Continuation.get(store, id)

{:ok, recovered} =
  Continuation.recover(store, id,
    record_id: info.record_id,
    revision: info.revision,
    operation_id: recovery_id,
    actor: actor,
    authorize: authorize
  )

case recovered do
  %{status: :ready, continuation: reference} ->
    Flow.resume(flow, reference, continuation: config)

  other ->
    other
end
```

The same reference works with `Composition.resume/3` for a sequence.
Completed steps are read from the journal. To keep several workflow versions
live, register each root in `ExAgent.Catalog` with its definition and policy.
Resolve the saved root and pass a catalogue for its static delegates.

```elixir
with {:ok, %{continuation: reference} = saved} <- Continuation.get(store, id),
     {:ok, %{workflow: flow, binding: binding}} <- ExAgent.Catalog.resolve(catalog, saved) do
  Flow.resume(flow, reference,
    continuation: Map.put(config, :policy, binding.policy),
    delegate_definitions: catalog
  )
end
```

Register static delegates with their exact bindings and codec. The workflow
supplies their runtime budget. Include the agents from saved steps in the
catalogue used by Doctor or by effect reconciliation.
[Versioned deployments](durability-and-approvals.md#deploy-with-open-continuations)

If the workflow is `:uncertain`,
read the effect's `:leaf` from `Continuation.get/2`. Use its path and
versioned references to resolve the agent and codec from the host catalog.
With a verified terminal response and portable model state, call
`Continuation.reconcile_model/5`. Resume with the reference it returns
when the run is ready. [Reconciliation](durability-and-approvals.md#reconcile-an-effect)

If the response is unavailable, Flow can retry one eligible branch model
intent. Select its binding from `Continuation.get/2` after recovery.
Resolve `leaf_agent` and `leaf_binding` from the host catalog using the
effect's `:leaf`. The binding includes `:definition`, `:policy`, `:model_ref`
and `:model_codec`.
Choose a fresh operation ID and a nonsecret idempotency key for the retry.
Reuse the key if a prior attempt carried one. The operator accepts that
the first request may also have incurred a charge.

```elixir
{:ok, info} = Continuation.get(store, id)
binding = Enum.find(info.retryable_effects, &(&1.effect_id == effect_id))

case Continuation.retry_effect(store, id, binding,
       operation_id: retry_id,
       actor: actor,
       authorize: authorize,
       idempotency_key: key,
       accept_duplicate_risk: true,
       agent: leaf_agent,
       continuation: leaf_binding
     ) do
  {:ok, %{status: :ready, continuation: reference}} ->
    Flow.resume(flow, reference, continuation: config)

  other ->
    other
end
```

The codec and the model check the captured request after authorization.
If the check fails, the original intent is still available for reconciliation.
Resume sends the saved request under a new intent and claim. Confirmed
branches and tool results remain in the journal. The retired attempt counts
as an admitted request and its cost remains unknown. Before pruning that
journal, use `Continuation.acknowledge_history/3` with the evidence hash.

If only model intents remain unconfirmed, `:cancel` or `:expire` can close
the workflow while retaining its confirmed steps. Expiry requires a passed
deadline. Use the terminal reference from `get/2` to read the partial result.

```elixir
{:ok, %{continuation: reference}} = Continuation.get(store, id)
{:error, %ExAgent.RunError{partial: result}} =
  Flow.resume(flow, reference, continuation: config)
```

Read `result.steps` for the confirmed outcomes. Started, unfinished steps
report `:cancelled`. The record remains available until explicit pruning.

### Bind the workflow to host configuration

`:step_options` maps a step ID to `ExAgent.run/3` options for that step,
checked with the rules of `run/3`: `:deps`, `:model_settings`,
`:max_payload_bytes`, `:max_history_bytes`, `:on_progress`, `:permissions`,
`:approve`, `:estimate_cost`, `:deadline` and `:max_concurrent_requests`. The
workflow owns the continuation, the step input, streaming and tracing. Another
key, such as `:on_event`, or an invalid value raises `ArgumentError`. The options a `:delegate_definitions` entry's `load/2`
returns for a durable delegate follow the same rules; others fail with
`:invalid_delegation_definition`.

Composition and Flow validate scope restrictions in every supplied `:step_options`
entry, including completed and unselected steps, before opening or claiming a
continuation. Both also check the effective `max_history_bytes` and
`max_payload_bytes` of every direct step before calling a selector or running
a step. Each limit must be an integer from 1 byte through 64 MiB. A supplied
step option overrides its agent default, and an explicit `nil` is invalid.
This also applies to `resume/3` on a completed workflow. Correct invalid
options and retry with the same ID or current reference. The runtime checks
the size of actual inputs, histories and responses as they become available.

Set `usage_limits` on each step's agent. Composition and Flow check all
declared agents before execution and on resume, including steps already
completed or skipped by routing. Use `nil` to inherit the enclosing limits,
or pass a valid `ExAgent.UsageLimits` struct. A `request_limit` of zero
stops the step when it needs a model request. A negative request limit
rejects the configuration before any step runs. For a dynamic durable
delegate, the child policy becomes available when the loader returns.
Previously confirmed parent work remains recorded if that policy is invalid.
On resume, loading a delegate can happen after the claim. Check the current
revision and state with `ExAgent.Continuation.get/2` before recovery.

Step and delegate agents pass the same capability checks as `ExAgent.new/1`,
also when updated with `%{agent | capabilities: ...}`. `Composition.new/1`,
`Flow.new/1` and `Coordination.delegation_tool/2` raise `ArgumentError` for a
capability that exports a 2.x hook or contributes a tool that conflicts with
the agent's inventory. A durable delegation builder that returns such an agent
fails the call before the child runs.

A durable step certifies each model request against the step's history and
one set of tools and settings for all its requests. A step capability that
rewrites the request therefore fails the run before the model is called.
Projecting the messages (`instructions/2`, an instruction function, memory preload,
compaction, or the notice of `on_max_steps: :final` at the last step) fails with
`{:unsupported, :composition_request_projection}`. Offering other tools or
settings than the step's earlier requests, as `Tool.Search` does, fails with
`{:unsupported, :composition_request_change}`. As with any failure before
model IO, the record stays claimed without an intent for that request until
its lease expires. Hooks that only observe, or that return the request
unchanged, work as usual. In a durable step, put instructions in the agent's
`:instructions` and every tool in its `:tools`.

After administrative recovery, `Composition.resume/3` can start a ready
sequence before the first step, continue between completed steps or restore a
ready step from its journal. It uses the retained outputs and usage of the
completed prefix, including completed delegations. At a between-step boundary
those results must be available. If a step's input was still unconfirmed, its
mapper may run again. Keep input mappers free of side effects and perform
effects in tools.

For a completed workflow, read `cost_status` and `cost_cents` for the total
price. All requests can have known prices even when a model reports only
input tokens. If a price is missing, `cost_status` is `:unknown`; any known
subtotal is in `result.usage.accounting["cost"]["subtotal_cents"]`. The
confirmed ledger also tracks input and output token coverage separately.
Calling `resume/3` on a completed workflow reads that evidence again.

Flow can select a branch, run a flat set of branches or apply a template to a manifest.
Its `:collect` and `:fail_fast` policies have explicit outcomes; fail-fast cannot
undo effects that a sibling already completed. Current limits include at most
32 branches/concurrent workers, independent 64 KiB branch/merge JSON bounds and
an 8 MiB journal. The versioned definition must also fit in 64 KiB, including
the references for every branch and the fingerprint. If long references push
a definition over that limit, use shorter stable identifiers.
See the options table in `ExAgent.Coordination.Flow` for `Flow.new/1`.
Use a direct step ID with Eval’s `tool_called` and `judge` to grade its retained history.

### Budget durable tool batches

Composition and Flow reserve enough journal space to close every call in a
batch before dispatching it. The reservation covers the result copies, error
controls and cleanup receipts. It shares the checkpoint budget with retained
history and other branches. A tool result slot is at most 64 KiB. Smaller
`:max_payload_bytes` or less remaining history space yield smaller slots.

If the batch exceeds the byte budget, the run returns
`{:workflow_tool_batch_checkpoint_limit, required_bytes, limit_bytes}`.
Raise `continuation: %{..., max_checkpoint_bytes: bytes}` up to 8 MiB.
Use a lower `:max_payload_bytes` in the step options to reserve less for each
call, or lower Flow's `:max_concurrency` to reduce overlapping reservations.
The `:max_concurrent_tools` option controls live dispatch within each leaf.
Map leaves use the step options of their template.

When an external cancel wins the continuation CAS, the live run returns
`%ExAgent.RunError{reason: :cancelled}` with the confirmed terminal partial.
Completed steps remain visible and queued branches stay `:not_started`.

### Run a Flow over a manifest

Use `kind: :map` when every item follows the same versioned branch template.
Give each item a stable, unique string ID and a JSON input. A string reaches the
agent as written. Objects, arrays, numbers, booleans and null arrive as
canonical JSON text.

```elixir
alias ExAgent.{Models.Test, Store}
alias ExAgent.Coordination.Flow

ref = fn id -> %{"id" => id, "version" => "1"} end

{:ok, _} = Store.ETS.start_link(name: DocumentReviewStore)

continuation = %{
  store: Store.scoped({Store.ETS, DocumentReviewStore}, "document-review"),
  id: "batch-9",
  policy: ref.("batch-policy"),
  durability: :ephemeral,
  expires_at: nil,
  lease_ms: 30_000
}

template = %{
  id: "reviewer",
  agent: ExAgent.new(model: %Test{label: "reviewed"}),
  definition: ref.("review-agent"),
  policy: ref.("review-policy"),
  model_ref: ref.("review-model"),
  output_ref: ref.("review-output"),
  model_codec: %{
    dump: fn _ -> {:ok, %{}} end,
    load: fn model, %{} -> {:ok, model} end
  }
}

flow = Flow.new(
  id: "review-documents",
  version: "1",
  kind: :map,
  template: template,
  max_items: 12,
  max_concurrency: 2
)

manifest = [
  %{id: "doc-17", input: %{title: "Meeting notes", text: "Reserve the room."}},
  %{id: "doc-03", input: %{title: "Agenda", text: "Review the draft."}}
]

{:ok, result} = Flow.run(flow, manifest, continuation: continuation)
["doc-17", "doc-03"] = Enum.map(result.steps, & &1.id)
```

The create CAS stores the manifest before claiming the run. Resume takes the
same Flow definition and a confirmed continuation reference. It reads the
items from the journal. To retry a lost model request, authorize the effect
for its item ID and resume with the returned reference. Confirmed items keep
their outputs and accounting.

Map flows default to `:collect`. The optional merge receives outcomes in
manifest order, including confirmed failures. Without a merge, those
outcomes are `result.output`. An empty manifest runs zero branches.
`max_items` defaults to 32. An oversized list or JSON payload and duplicate
IDs fail before creating the record. Key any shared `:step_options` by the
template ID, such as `"reviewer"` above. Cassette v4 uses each item ID
in its branch path.

The writer commits each intent and outcome in order. At 32 concurrent
branches, an offline ETS probe took 9.7 s to fill the model slots and 50 s
to finish all 32 items. [Load measurements](observability.md#continuation-transition-load)

The integrated wave 26 repeat split 1,000 items into batches of 32.
Two observed batches per setting filled eight slots in 0.28–0.35 s
or 32 slots in 9.42–9.44 s. Wave 25 measured 0.57–0.77 s and
34.24–34.46 s, respectively, on the same workload.

API: `ExAgent.Coordination`,
`ExAgent.Session`,
`ExAgent.Coordination.Composition`,
`ExAgent.Coordination.Flow`.
