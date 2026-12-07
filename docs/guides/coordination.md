# Coordination

Single agents go a long way — often further than you expect when paired with
good tools and Skills. Reach for multi-agent coordination when distinct roles
need **separate instructions, models, permissions or state ownership**, when
you want deterministic Elixir control over a multi-step pipeline, or when
long-lived keyed entities react to domain signals.

**What ExAgent simplifies:**

- **Inherited budgets & permissions:** Delegated child agents automatically
  share the parent's `UsageLimits`, spend budget, deadline, cancellation and
  permission ceiling — a sub-agent can never escalate privileges or silently
  bypass your cost cap.
- **Honest subtree accounting:** Parent results roll up every child's requests,
  tool calls and token usage once without double-counting.
- **One durability model everywhere:** Delegations, handoffs, sequential
  `Composition`s, parallel/map `Flow`s, and model-free `ToolStep` leaves all
  plug into the same PostgreSQL `ExAgent.Continuation` pause, approval and
  crash-recovery engine.
- **Composable OTP actors and signals (added in 3.2.0, candidate):** Opt into
  keyed actors (`Coordination.Actors`), team reconciliation (`Actors.Topology`),
  and local pattern-routed signals (`Signal`, `Router`, `Bus`, `Journal`,
  `Webhook`) without adopting a separate runtime framework.

## Choosing the right coordination pattern

Start with the simplest primitive that answers who controls the next step and
what needs to survive a restart:

| Pattern | Entry point | Tier | Who decides the next step? | Best for | Guide |
|---|---|---|---|---|---|
| **Delegation** | `Coordination.delegation_tool/2`, `ExAgent.run_child/4` | Stable | Parent LLM calls specialist like a tool. | Research, summarization or multimodal sub-tasks returning to a coordinator. | [Below](#delegate-inside-the-parent-s-scope) |
| **Subagent catalog** | `Coordination.subagent_tool/2` | Candidate | Parent LLM picks one of 1–32 specialists in one closed tool. | Compact tool lists with `strict_tools: true`, bounded transcripts and `max_depth:`. | [Below](#subagent-catalogs-bounded-transcripts-and-depth-limits) |
| **Advisor** | `ExAgent.Tool.Advisor.new/1` | Candidate | Fast LLM consults a stronger model on hard steps. | Keeping latency/cost low while letting an agent phone a frontier model. | [Below](#consult-a-stronger-model) |
| **Handoff** | `ExAgent.Handoff.new/1` | Candidate | Triage LLM transfers the user's turn via `transfer_to_<id>`. | Customer support routing where the specialist replies directly. | [Below](#let-a-model-hand-off-the-turn) |
| **Shared-state Session** | `ExAgent.Session` | Stable | Pluggable `TurnPolicy` (round-robin, supervisor, initiative). | Humans and agents collaborating over one supervised Elixir state struct. | [Below](#give-shared-state-one-writer) |
| **Durable Sequence & Flow** | `Coordination.Composition`, `Coordination.Flow`, `Coordination.ToolStep` | Candidate | Your Elixir code (fixed sequence, router, parallel or map). | Deterministic multi-stage pipelines and batch reviews with C7 durability. | [Below](#add-durable-orchestration) |
| **Keyed actors & teams** | `Coordination.Actors`, `Actor`, `Actors.Calendar`, `Actors.Topology` | Candidate | Host-supervised runtime delivers volatile signals to pure callbacks. | Per-entity state, cron timers, live OTP children, background jobs and teams. | [Keyed actors and teams](actors.md) |
| **Domain signals, Bus, Journal & webhooks** | `Coordination.Signal`, `Router`, `Bus`, `Journal`, `Webhook` | Candidate | Wildcard patterns (`*`, `**`) fan out inputs to actors and PIDs. | Webhooks, causal fan-out, resumable consumers and CloudEvents 1.0 I/O. | [Signals, Bus, Journal and webhooks](signals.md) |

Not sure whether you need a **keyed actor**, a **`Server`**, a **`Flow`**, or
**`Jobs.Durable`**?

- Pick **`ExAgent.Server` + `Conversations`** when you are supervising a
  multi-turn chat conversation with history and UI streaming.
- Pick **`ExAgent.Jobs` / `Jobs.Durable`** when you just need detached
  background work (use `Jobs :max_queued` for node-local non-LLM bursts, or
  `Jobs.Durable` with Oban for restart-safe cross-replica queues).
- Pick **`Composition` / `Flow`** when Elixir controls a bounded DAG of model
  or `ToolStep` leaves that must pause for approvals and survive crashes.
- Pick **`Coordination.Actors` *(candidate)*** when you need long-lived
  keyed entities driven by domain signals, timers or live OTP children.

> #### Need exact workflow manifest schemas or C7 frame rules? {: .info}
>
> For complete durable delegation bindings, Flow error shapes, actor/signal
> contracts and recovery invariants, see
> [Runtime & ops contracts](llm/runtime-and-ops-contracts.md).

## Delegate inside the parent's scope

Wrap any specialist `%ExAgent{}` as a tool with
`ExAgent.Coordination.delegation_tool/2`. When the parent invokes it, the child
runs inside the parent's execution scope and returns its validated output as a
normal tool result:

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

Notice `result.usage.input_tokens` automatically reflects both parent requests
plus the child's request (`3` total).

### Bind a durable delegate

To preserve child progress and approvals across crashes in a persisted
continuation, fingerprint the delegate with `ExAgent.Catalog.fingerprint/1`,
attach `continuation: binding` on `delegation_tool/2`, and include the child
entry in your `Catalog`:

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

### Subagent catalogs, bounded transcripts, and depth limits

**Candidate API.**

When a coordinator needs to route subtasks across several specialists without
exposing a separate tool for every destination, bundle 1–32 specialists behind
one tool with `ExAgent.Coordination.subagent_tool/2`:

```elixir
router =
  ExAgent.Coordination.subagent_tool(
    [
      [id: "billing", description: "Resolve invoice and refund questions.", agent: billing_agent, max_depth: 1],
      [id: "support", description: "Debug product issues.", agent: support_agent, history: :transcript]
    ],
    name: "delegate_specialist"
  )

coordinator = ExAgent.new(model: model, tools: [router])
```

- **Closed schema:** `subagent_tool/2` exposes a closed all-required schema
  (`"agent"` enum plus `"prompt"` string) that projects cleanly under
  `strict_tools: true`. Unknown specialist IDs ask the model to retry with a
  listed ID.
- **Bounded parent transcripts (`history: :transcript`):** Both
  `delegation_tool/2` and `subagent_tool/2` default to `history: :none` (subtask
  prompt only). Set `history: :transcript` to pass completed parent turns as a
  bounded provider-neutral text transcript using the same `max_history_bytes`
  (default 65,536; range 256..1,048,576) and attachment grant options as
  `ExAgent.Handoff`. The subtask prompt is budgeted first and never truncated;
  in-progress parent tool calls and signed reasoning are omitted.
- **Relative depth limits (`max_depth:`):** Pass `max_depth: n` (positive
  integer) on `ExAgent.run_child/4`, `delegation_tool/2`, or a `subagent_tool/2`
  specialist to cap recursive nesting relative to that child (`1` lets the child
  run without delegating further; the tightest ancestor budget always wins, and
  Judge, Advisor and local MCP sub-runs count toward the depth). Exceeding the
  limit returns `%ExAgent.RunError{reason: {:max_depth_exceeded, n}}` from
  `run_child/4` and a model-visible `{:tool_error, ...}` from delegation tools.
- **Volatile only:** `subagent_tool/2`, `history: :transcript`, attachment
  grants and `:max_depth` are volatile features and fail closed before the first
  model request when admitted under a durable continuation.

### Delegate an attachment and track it in Plan

`delegation_tool/2` accepts a string prompt from the model. To pass an image or
trusted attachment from `ctx.deps`, call `ExAgent.run_child/4` inside your own
tool — here combined with `ExAgent.Plan` and streamed child events
(`child_events: :all`):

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

Pair this stream with the [delegation progress reducer](runtime-and-events.md#track-a-delegation-in-the-stream)
and [Plan and workspace](memory.md#give-a-run-a-plan-and-a-workspace).

## Consult a stronger model

Run your main loop on a fast, inexpensive model and give it a bounded
`ExAgent.Tool.Advisor` *(candidate)* tool to consult a frontier reasoning model
only when it hits a hard edge case:

```elixir
advisor = ExAgent.Tool.Advisor.new(model: strong_model, max_uses: 3)
agent = ExAgent.new(model: fast_model, tools: [advisor | tools])
```

## Let a model hand off the turn

With `ExAgent.Handoff` *(candidate)*, list specialist destinations in `:handoffs`
on a triage agent. ExAgent exposes `transfer_to_<id>` tools automatically; when
the triage model transfers, the destination receives a bounded, provider-neutral
history view and answers the user directly (protected by the same
`ExAgent.Permissions` rules and approvals):

```elixir
returns =
  ExAgent.Handoff.new(
    id: "returns",
    description: "Handle returns and refund policy questions.",
    agent: returns_specialist
  )

triage = ExAgent.new(model: model, handoffs: [returns])
```

### Share audio with a destination

Attachments are withheld across handoffs by default. Opt in explicitly per
destination (`share_images: true`, `share_audio: true`, or
`share_file_references: true`) when the destination model supports them:

```elixir
ExAgent.Handoff.new(
  id: "audio",
  description: "Answer questions about a recording",
  agent: ExAgent.new(model: "google:gemini-3.5-flash-lite"),
  share_audio: true,
  max_history_bytes: 131_072
)
```

### Resume a persisted transfer

In a durable continuation, version each destination's guardrails via `:policy`
on `Handoff.new/1` so a pause inside the specialist resumes cleanly under its
own policy ([Recover a persisted handoff](durability-and-approvals.md#recover-a-persisted-handoff)):

```elixir
ExAgent.Handoff.new(
  id: "returns",
  description: "Handle a return",
  agent: specialist,
  policy: %{"id" => "returns-guardrails", "version" => "1"}
)
```

## Give shared state one writer

When multiple agents — or a mix of agents and humans — collaborate on one
evolving document or workflow state, `ExAgent.Session` serializes every
mutation through a single supervised process governed by a `TurnPolicy`
(`:round_robin`, `{:initiative, order: [...]}`, `:supervisor`, or your own
behaviour module):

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

Subscribe to session transitions via `ExAgent.Event.session_topic/2`, and
version your state map if human forms need optimistic concurrency checks.

## Add durable orchestration

When **your Elixir code** should control the workflow graph instead of asking
an LLM to plan every step, use:

- **`ExAgent.Coordination.Composition` *(candidate)*** — fixed sequential
  pipelines where each step maps the previous step's validated output into the
  next agent's prompt, with full checkpointing and human approvals at any step.
- **`ExAgent.Coordination.Flow` *(candidate)*** — versioned Elixir routers and
  bounded parallel fan-out/fan-in (with ordered results and `:fail_fast` or
  `:collect` error modes).
- **`ExAgent.Coordination.ToolStep` *(candidate, added in 3.2.0)*** — turns a
  local function `ExAgent.Tool` into a durable `Composition` or `Flow` leaf
  without calling a model or requiring Oban. See
  [Compose tools without a model](tools-and-output.md#compose-tools-without-a-model).

See [Coordination recipes](recipes/coordination-recipes.md) (and the runnable
`examples/coordination_workflows.exs` in the repository) for sequential
`Composition` and host-router examples.

### Budget durable tool batches

Durable workflow leaves share the root's `UsageLimits`,
`ExAgent.UsageLimits.Budget` (`spend_budget:` *(candidate)*) and tool quotas —
size your step limits and parallel concurrency so a wide fan-out never starves
sibling branches.

### Run a Flow over a manifest

Use `kind: :map` *(candidate)* when every item follows the same versioned
branch template (`max_items` defaults to `32`, error policy defaults to
`:collect`, empty manifest runs zero branches, and duplicate item IDs fail
before creating the record):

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

flow =
  Flow.new(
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

For heterogeneous parallel specialists (each with its own versioned agent),
use `kind: :parallel` with `steps: [legal_step, finance_step]`,
`max_concurrency: 2` and `on_error: :fail_fast` (or `:collect`), reading
ordered branch outputs from `result.steps`. Key any shared `:step_options` by
step/template ID.

### Recover a workflow after an owner crash

If a node dies mid-workflow, recover its expired lease with
`ExAgent.Continuation.recover/3`, resolve the versioned workflow from your
`Catalog`, and call `Flow.resume/3` (or `Composition.resume/3`) — completed
branches stay preserved and never re-run:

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

For uncertain leaf effects, follow
[Reconcile an effect](durability-and-approvals.md#reconcile-an-effect) or
`Continuation.retry_effect/4` before resuming.

## Related guides and recipes

- **Keyed actors, checkpoints, Calendar and Topology *(candidate)*:** [Keyed actors and teams](actors.md)
- **Domain signals, Router, Bus, Journal and webhooks *(candidate)*:** [Signals, Bus, Journal and webhooks](signals.md)
- **Sequential Composition and router workflows:** [Coordination recipes](recipes/coordination-recipes.md)
- **Actor bursts, subteams, tenants, state machines, pools and Oban Cron:** [Actor recipes](recipes/coordination-actors.md)
- **Best of N, refinement, routing, beam search and observed-code selection:** [Reasoning recipes](recipes/reasoning.md)

API: `ExAgent.Coordination`, `ExAgent.Coordination.Composition`,
`ExAgent.Coordination.Flow`, `ExAgent.Coordination.ToolStep`,
`ExAgent.Handoff`, `ExAgent.Session`, `ExAgent.Tool.Advisor`,
`ExAgent.run_child/4`.
