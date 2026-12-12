# Runtime and events

`ExAgent.run/3` handles single-shot scripts and background workers cleanly, but
interactive applications need more: conversation history, live streaming
tokens, user cancellation, backpressure for slow browsers, conversation forking
and background jobs. ExAgent gives you an OTP runtime that solves all of those
without hand-rolling fragile GenServer state machines.

**What ExAgent simplifies:**

- **Supervised conversations (`ExAgent.Server` & `ExAgent.Conversations`):**
  Own conversation history, bounded turn queues, idle hibernation/eviction and
  lazy restoration from ETS or PostgreSQL.
- **Demand-paced LiveView delivery:** Subscribers pull bounded event batches on
  demand (`attach/3`, `events_since/3`, `ack_events/4`) so a burst of streaming
  tokens never floods a LiveView mailbox.
- **Standard web streaming protocols:** Project conversation events directly to
  Phoenix LiveView (`ExAgent.Chat`), SSE (`ExAgent.Chat.SSE`), Vercel AI SDK
  (`ExAgent.Chat.AISDK`) and AG-UI (`ExAgent.Chat.AGUI`).
- **Live steering, branching & background jobs:** Interrupt or redirect a
  running agent (`steer/3`), fork/regenerate messages, and offload slow tools
  to `ExAgent.Jobs`.

> #### How to read this guide {: .tip}
>
> Start with **Part 1** for a single conversation or one-shot stream; add
> LiveView delivery or background jobs when your UI needs them:
>
> | Part | What you will learn | Start at |
> |---|---|---|
> | **1. Conversations & streaming (start here)** | Supervise an `ExAgent.Server`, scale with `Conversations`, subscribe via PubSub or `:demand`, or stream one-shot runs | [Start a conversation](#start-a-conversation) |
> | **2. Phoenix LiveView & web UIs** | Demand-paced LiveView wiring, history pagination, SSE, Vercel AI SDK and AG-UI | [Wire a Phoenix LiveView by hand](#wire-a-phoenix-liveview-by-hand) |
> | **3. Live controls & background jobs** | Mid-run steering, branching/forking, cancellation, drain and `ExAgent.Jobs` bursts | [Correct a live run](#correct-a-live-run) |
>
> ```text
> One-shot UI / CLI      ──►  ExAgent.run_stream/3        (no GenServer needed)
> Single conversation    ──►  ExAgent.Server              (history + bounded queue + PubSub / :demand)
> Multi-user web app     ──►  ExAgent.Conversations       (lazy activation + idle eviction + Store)
> ```
>
> For complete PubSub payload contracts, admission receipt limits and wire
> specs, see [Runtime & ops contracts](llm/runtime-and-ops-contracts.md).

## Start a conversation

Start a supervised `ExAgent.Server` with a trusted `namespace:` (from your
authenticated session) and stable `agent_id:`:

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

Every runtime call shares one honest failure vocabulary when a reply is lost:

| Reply | Meaning | Safe action |
|---|---|---|
| `{:error, :unavailable}` | Not dispatched (or discarded unread). | Safe to retry once the owner is reachable. |
| `{:error, {:delivery_unconfirmed, request_id}}` | Admission sent, ack lost; ID already fixed. | Look up `Server.receipt/2` with your idempotency key before retrying. |
| `{:error, :result_unconfirmed}` | Request sent; effect may have run. | Inspect history, events or `Continuation.get/2` before repeating. |

For multi-user web apps, supervise an `ExAgent.Conversations` manager instead
of starting servers manually — it lazily activates conversations on demand,
hibernates idle owners, evicts inactive ones, and restores them automatically
on the next message:

```elixir
children = [
  {ExAgent.Conversations, name: MyApp.Chats,
   server: fn _key -> [agent: ExAgent.new(model: "test"), store: :ets] end}
]
```

## Subscribe before asynchronous admission

For interactive UIs, submit turns asynchronously with
`ExAgent.Server.send_message/3` and subscribe *before* submitting so you never
miss an early event. Always match `namespace`, `agent_id`, `request_id` and
`run_id` on every `%ExAgent.Event{}`:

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

On `:run_paused`, load pending approvals from your store using
`payload.continuation`. On `:tool_call_finished` with `status: :unknown`,
[reconcile the external effect](durability-and-approvals.md#reconcile-an-effect)
before retrying.

### Recover a turn admission after losing the reply

Before a browser or worker submits a turn, persist its input together with an
idempotency key from `Server.new_admission_key/1`, and reuse both on every
retry while the receipt remains valid:

```elixir
turn = %{
  key: ExAgent.Server.new_admission_key(60_000),
  request_id: request_id,
  input: "Summarize the incident"
}
```

Submit with `idempotency_key: turn.key`; if you receive
`{:error, {:delivery_unconfirmed, _}}`, look up the stored receipt with
`Server.receipt/2` rather than minting a fresh key:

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

An `:admitted` receipt reserves both the request and run IDs. If a
continuation-backed Server loses its owner after committing that receipt but
before creating the run record, retrying with the same key, input and mode
against the same scoped Store returns the existing receipt without starting a
second run or backfilling the gap — correlate the run ID against your events
and continuation journal, as a missing run may still be in flight.

Without continuations, admission receipts live only in the Server process
(even when snapshots are persisted). After an owner crash, reconcile the
original turn before resubmitting, since a new owner can execute the same input
again. See [admission recovery by Store type](migration.md#recover-a-turn-admission).

### Read conversation events on demand

For long-lived LiveViews and GenServers, prefer **demand delivery** over raw
PubSub broadcasts: the Server sends a single lightweight
`{:exagent_events_ready, server, notice}` signal per burst, and your LiveView
pulls bounded pages with `Server.events_since/3` and advances its cursor with
`Server.ack_events/4`:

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

If a reader falls behind retention (`{:error, {:cursor_expired, _}}`), fetch a
fresh `Server.history_page(server, projection: :chat, include_draft: true)` and
acknowledge the notice with `page.event_cursor` — seamlessly resyncing the UI
including any in-progress streaming draft. Call `Server.detach/2` when leaving
the conversation.

### Read a conversation window

Use `Server.history_page/2` to paginate long chat histories cleanly into a UI
without transferring the entire transcript on mount. Set `projection: :chat`
for display-ready items (including active assistant drafts, tool progress,
[narration](models-and-limits.md#read-assistant-narration) and
[citations](models-and-limits.md#read-citations-from-a-response)), or pair it
with `ExAgent.Chat` (`SSE`, `AISDK`, `AGUI`) for standard HTTP/frontend
streaming protocols.

### Wire a Phoenix LiveView by hand

Prefer wiring an existing Phoenix LiveView directly instead of using
`mix exagent.gen.live`? Here is the complete demand-paced LiveView loop using
`ExAgent.Conversations`, `ExAgent.Chat`, `ExAgent.Chat.Reader`, and durable
PostgreSQL approvals — note that `Chat.Reader.notice/3` reads and reduces the
batch while your LiveView explicitly acknowledges `chat.cursor` with
`Server.ack_events/4`:

```elixir
defmodule MyAppWeb.SupportChatLive do
  use MyAppWeb, :live_view
  alias ExAgent.{Chat, Chat.Reader, Conversations, Server}

  @impl true
  def mount(%{"id" => conversation_id}, _session, socket) do
    namespace = "user/#{socket.assigns.current_user.id}"
    chat = Chat.new(namespace, conversation_id)

    if connected?(socket) do
      {:ok, server} = Conversations.ensure(MyApp.Chats, {namespace, conversation_id})
      Process.monitor(server)
      :ok = Server.attach(server, self(), delivery: :demand)
      {:ok, chat, _rows} = Reader.history(server, chat, :latest)
      {:ok, pending} = Server.pending(server)
      {:ok, assign(socket, server: server, chat: chat, pending: pending)}
    else
      {:ok, assign(socket, server: nil, chat: chat, pending: [])}
    end
  end

  @impl true
  def handle_event("send", %{"prompt" => prompt}, %{assigns: %{server: server}} = socket) do
    key = Server.new_admission_key()
    {:ok, _receipt} = Server.send_message(server, prompt, idempotency_key: key, stream_text: true)
    {:noreply, socket}
  end

  @impl true
  def handle_event("approve", %{"call_id" => call_id}, socket) do
    request = Enum.find(socket.assigns.pending, &(&1.call_id == call_id))

    with {:ok, %{continuation: ready_ref}} <-
           Server.decide(socket.assigns.server, request, :approve,
             actor: socket.assigns.current_user,
             authorize: &MyApp.Approvals.authorize/3
           ),
         false <- is_nil(ready_ref) do
      # Resume in a supervised task or Oban worker using the NEW ready_ref:
      Task.Supervisor.start_child(MyApp.TaskSup, fn ->
        Server.resume(socket.assigns.server, ready_ref, stream_text: true)
      end)
    end

    {:noreply, socket}
  end

  @impl true
  def handle_info({:exagent_events_ready, server, notice}, %{assigns: %{server: server}} = socket) do
    case Reader.notice(server, socket.assigns.chat, notice) do
      {:ok, chat, _rows_or_nil, _events} ->
        :ok = Server.ack_events(server, notice, chat.cursor)
        {:ok, pending} = Server.pending(server)
        {:noreply, assign(socket, chat: chat, pending: pending)}

      {:error, _reason} ->
        {:noreply, socket}
    end
  end
end
```

## Stream a one-shot run

Need streaming tokens without a persistent conversation process (for a CLI tool
or one-shot HTTP endpoint)? Enumerate `ExAgent.run_stream/3` directly:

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
```

Streaming deltas (`:text_delta`, `:thinking_delta`, `:commentary_delta`) are
provisional for UI responsiveness; always wait for `{:result, result}` before
delivering validated structured output.

### Track a delegation in the stream

When a parent tool delegates to child agents (`child_events: :all`), correlate
tool starts and finishes by `call_ref` (which stays unique even if a model
provider reuses `tool_call_id` across turns):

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

This reducer pairs with the [Plan delegation example](coordination.md#delegate-an-attachment-and-track-it-in-plan).
For `CodeMode` chains, see [Follow the step receipts](tools-and-output.md#follow-the-step-receipts).

> #### Part 3 — Live steering, branching, cancellation & background jobs {: .info}
>
> Use these controls when users can interrupt an agent mid-turn, branch or
> regenerate a message, or trigger slow work that should finish in the
> background while the chat stays responsive.

## Correct a live run

ExAgent distinguishes between **correcting an active run mid-flight** and
**queuing a priority follow-up turn**:

- **`ExAgent.Server.steer_run/3`** *(candidate, volatile runs only)* injects a
  correction into the currently executing run at its next step boundary without
  starting a second turn (`{:unsupported, :continuation_steering}` on persisted
  C7 runs). For direct one-shot runs, use `:on_steering` *(candidate)* with
  `ExAgent.Steering.correct/2`.
- **`ExAgent.Server.steer/3`** queues a *separate, high-priority turn* at the
  front of the Server queue (returning its own admission receipt).

## Fork and regenerate conversations

Let users explore alternate branches or retry a turn cleanly without mutating
confirmed source history:

- **`ExAgent.Conversations.fork/3`** branches a conversation at a chosen
  settled `root_run_id` into a new `agent_id` while preserving history lineage
  (and cooperating with
  [subject erasure](durability-and-approvals.md#erase-a-conversation-and-its-branches)).
- **`ExAgent.Server.regenerate/2`** forks before the selected settled turn into
  a mandatory `destination: {manager, new_id}` and submits the original (or
  edited) prompt there with `queue: false`, leaving the source conversation
  intact:

```elixir
ExAgent.Server.regenerate(server,
  destination: {MyApp.Chats, "ticket-1042-retry"},
  at: run_id,
  run_options: [stream_text: true]
)
```

## Cancel and checkpoint

- Call `ExAgent.Server.abort/2` to cancel the active run, or
  `ExAgent.Server.abort_run/3` to target one specific admitted or queued turn:

```elixir
ExAgent.Server.abort_run(server, receipt.run_id)
```

- Call `ExAgent.Server.checkpoint/2` to flush state to your configured Store —
  and if a previous persistence write failed (`:checkpoint_pending`), calling
  `checkpoint/2` retries saving that exact snapshot without re-running the
  prompt or any tool.

## Drain a conversation manager

During rolling deploys, call `ExAgent.Conversations.drain/2` before shutting
down a node so active servers checkpoint and finish cleanly instead of being
abruptly killed mid-turn.

## Inspect running processes

Call `ExAgent.Server.health/1` for live queue depth (`pending`, `pending_bytes`),
active run status and persistence health, and `ExAgent.Runtime.list/1` /
`ExAgent.Runtime.info/2` to inspect supervised ExAgent servers and sessions on
the current node.

## Run work in the background

Slow tasks (deep web research, multi-minute scraping) shouldn't block a chat
turn or trip `:tool_timeout`. `ExAgent.Jobs` wraps any tool or sub-agent so it
returns a job ID immediately and lets the model keep conversing while work runs
in the background (for jobs that survive node restarts, use
[durable Oban jobs](recipes/continuation-jobs.md#durable-background-agents-and-tools-with-oban)):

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

`Jobs.tools/2` gives the model `job_status`, `wait_job` and `cancel_job`. When
a job with `:notify` completes, `Jobs.notify_server/2` opens a new Server turn
carrying a `%ExAgent.Message.Part.JobNotice{}` (also used by
[scheduled follow-up reminders](durability-and-approvals.md#schedule-a-reminder-without-pausing-the-chat)).
Volatile jobs live in node RAM and run outside the starting run's deadline and
usage limits; check `Jobs.status/2` or your business record before resubmitting
any timed-out job.

### Queue bursts with `:max_queued`

By default (`max_queued: 0`), `ExAgent.Jobs` rejects submissions beyond
`:max_running` immediately with `{:error, :busy}` (or `"not_started"` in
background submission tools; see
[Troubleshooting](troubleshooting.md#coordination-actors-signals-jobs-queue-and-model-refusals-3-2-0)).
Added in 3.2.0 (**Stable**), you can enable a bounded per-node FIFO wait queue
when starting the store:

```elixir
{ExAgent.Jobs,
 name: MyApp.WebhookJobs,
 max_running: 8,
 max_queued: 56,
 store_label: "webhooks"}
```

- **When to enable it:** use `:max_queued` for non-LLM bursts (such as webhook
  deliveries or local tools with a concurrency cap). For bursts of LLM model
  calls, size `:max_running` for the burst and queue model requests with
  `ExAgent.RateLimiter` `concurrency:` instead
  ([Burst model work](recipes/coordination-actors.md#burst-model-work-from-many-actors)).
- **Status & submission tools:** opted-in hosts must handle `:queued` in
  `%ExAgent.Jobs.Job{}` snapshots (and `"queued"` in `Jobs.background/2` /
  `Jobs.agent_tool/1` results). Notification slots are reserved at admission, so
  an exhausted notification pool still returns `:busy`. Because a notification
  callback can outlive the finished result, reusing that job's explicit ID
  while its callback is still running returns `{:error, :job_id_in_use}`, even
  if the result has already been evicted from history.
- **Single deadline from admission:** the job timeout and `started_at` begin at
  admission and cover both FIFO wait and execution. Waiting jobs retain their
  closures until dispatch, cancellation, or timeout.
- **Actor retirement & per-node scope:** each `Jobs` store owns its queue on
  its node (use `ExAgent.Jobs.Durable` with Oban for cross-replica persistence).
  When a keyed actor stops cleanly, queued jobs owned by that actor are removed
  before execution and report `:cancelled` with
  `diagnostic: %{type: "actor_stopped", effect: :not_started}`, whereas
  in-flight interruptions still report `effect: :unknown`. `Runtime.info/2` and
  OTP status expose `:queued` and `:max_queued`. Set `:store_label` on anonymous
  stores if you read the candidate `exagent.job.queue_depth.depth` gauge.

API: `ExAgent.Server`, `ExAgent.Conversations`, `ExAgent.Event`,
`ExAgent.Chat`, `ExAgent.Jobs`, `ExAgent.Jobs.Durable`, `ExAgent.Runtime`.
