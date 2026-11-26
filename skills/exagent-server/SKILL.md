---
name: exagent-server
description: >
  Use this skill when the user wants a long-lived, stateful, conversation-aware
  agent with the `exagent` Hex package (Layer 1): starting a supervised
  `ExAgent.Server` via `AgentSupervisor.start_agent/1`, preserving history and
  usage across turns with `chat/3`, `send_message/3`, `steer/3` and `abort/1`,
  subscribing to `ExAgent.Event` envelopes over `ExAgent.PubSub`, or handling
  backpressure (`:busy` / `:queue_full`). Triggers: agente stateful, agente con
  memoria, supervised agent, ExAgent.Server, chat send_message, events pubsub,
  agent_topic, LiveView agent, steer/abort agent, durable agent in memory.
---

# exagent-server — a supervised, stateful, event-emitting agent (Layer 1)

`ExAgent.Server` keeps an agent **alive across runs**: it preserves conversation
history, accumulates token usage, threads **stateful models** from one run to the
next, and emits `ExAgent.Event`s over `ExAgent.PubSub` so LiveView/CLI can observe
every run in real time. It does **not** coordinate multiple participants (that's
`ExAgent.Session`).

## Prerequisites

Use the dependency in [Install ExAgent](../../docs/guides/getting-started.md#install-exagent).
Build `chat_model` with explicit credentials/profile as in `exagent-run-agent` or
the README; stock strings alone resolve identity, not auth. The `ExAgent.AgentSupervisor`
(DynamicSupervisor) and `ExAgent.PubSub.Local` registry are already started by
exAgent's application tree.

## Workflow

### 1. Start a supervised agent

```elixir
{:ok, dm} =
  ExAgent.AgentSupervisor.start_agent(
    agent: ExAgent.new(model: chat_model, instructions: "You are a DM."),
    agent_id: "dm",
    pubsub: :local
  )
```

`agent_id` is the stable correlation key for events/store. `pubsub: :local`
enables the in-process Registry pubsub (needed to observe events). You can also
start standalone with `ExAgent.Server.start_link/1` (same opts).

### 2. Run a synchronous turn

```elixir
# synchronous: blocks until the run finishes (timeout :infinity by default)
{:ok, %{output: _}} = ExAgent.Server.chat(dm, "I enter the tavern.")
{:ok, %{output: _}} = ExAgent.Server.chat(dm, "I pick the lock.")   # sees prior turn

{:ok, health} = ExAgent.Server.health(dm)
{:ok, usage} = ExAgent.Server.usage(dm)
{:ok, messages} = ExAgent.Server.history(dm)
```

### 3. Observe an asynchronous turn

Subscribe once per process to the conversation topic before calling `Server.send_message/3`
(pass `stream_text: true` for `:text_delta` events). Match the namespace,
agent ID and the run and request IDs from the admission receipt when
waiting for a terminal event. If the wait expires, check `Server.history/1` and
`Server.health/1` before resubmitting because a tool may already have acted.
[Subscribe before asynchronous admission](../../docs/guides/runtime-and-events.md#subscribe-before-asynchronous-admission)

## `AgentSupervisor.start_agent/1` / `Server.start_link/1` options

| key | default | notes |
|---|---|---|
| `:agent` | — | **required**. An `ExAgent.t()` from `ExAgent.new/1`. |
| `:agent_id` | auto | stable id for events/store correlation. |
| `:name` | — | registered GenServer name (lookup by name then). |
| `:pubsub` | `nil` | `nil`/`:none`/`:local`/`{module, config}`. `:local` to observe events. |
| `:store` | `nil` | `:ets`/`{module, config}` → checkpoint after every run (see `exagent-store`). |
| `:max_pending` | `8` | max queued async requests before `:queue_full`. |
| `:metadata` | `%{}` | free-form map attached to every emitted event. |

`chat/3`, `send_message/3` and `steer/3` forward run options
(`:deps`, `:model_settings`, …) to `ExAgent.run/3`.
`send_message/3` and `steer/3` return an admission receipt with reserved run
and request IDs. With `idempotency_key:`, C7 claims it in the scoped Store.
Pass `queue: false` to `send_message/3` to require an idle owner.
[Recover an admission receipt](../../docs/guides/runtime-and-events.md#recover-a-turn-admission-after-losing-the-reply)

## Concurrency model & backpressure

Runs execute in a **supervised task** (`ExAgent.TaskSupervisor`), so the GenServer
stays responsive during long runs.

- `chat/3` — synchronous; **refuses to start if busy** → `{:error, :busy}`.
- `send_message/3` and `steer/3` enqueue up to `max_pending`, then return `{:error, :queue_full}`.
- `steer/3` places a high-priority follow-up at the **front** of the queue. It
  does **not** mutate an HTTP request already in flight.
- `abort/1` — cancels the in-flight run and emits `:server_request_cancelled`.

## Wiring into LiveView

Attach on connected mount with `delivery: :demand`. Read a bounded batch when
the owner sends a notice. Call `Server.ack_events/4` after applying its cursor.
Match the authorized conversation and request before displaying deltas.
[LiveView events and reconnect](../../docs/guides/recipes/framework-integrations.md#liveview-events-and-reconnect)

Keep an unconfirmed admission ID across reconnects. Display it and disable
submission until a matching event or host reconciliation confirms delivery.
A stopped process can certify unread requests. Its exit reason alone cannot
authorize replay after dispatch.

## Gotchas

- Enable `pubsub: :local` or the Phoenix adapter to receive events from
  `send_message/3`. The default `PubSub.None` is a no-op.
- `chat/3` blocks the caller with **`:infinity` timeout** by default — fine for a
  GenServer-to-GenServer call, risky from a request handler; pass `timeout: ms` or
  use `send_message/3` + events.
- History/usage/stateful-model are kept **in memory** in the Server process. To
  survive crashes/restarts, add `store:` (see `exagent-store`).
- After a crash, the supervisor restarts the Server with a new PID. Address it
  through its registered `:name`. Calling `AgentSupervisor.start_agent/1` again with only the
  same `:agent_id` can create a second writer. [Register the conversation](../../docs/guides/runtime-and-events.md#start-a-conversation)
- The Server **threads the updated model struct** between runs — so a scripted
  `%ExAgent.Models.Test{script: [...]}` advances through the script across chats.
- `send_message/3` with `stream_text: true` publishes provisional `:text_delta`
  events until the terminal arrives.

## Validation

- Offline smoke (no key): start with `ExAgent.new(model: "test", ...)` and call
  `chat/3` twice — second reply should reflect the scripted script index advancing.
- Subscribe before the request, then assert that its correlated terminal event arrives.
- `ExAgent.Server.health(pid)` should report `status: :idle, pending: 0` between runs.

## Troubleshooting

- `{:error, :busy}` from `chat/3` → a run is in flight. Use `send_message/3`
  (queues) or `abort/1` first.
- `{:error, :queue_full}` → too many pending async messages; raise `:max_pending`
  or drain the queue / apply your own backpressure.
- If events are missing, check the configured bus and the subscription to
  `ExAgent.Event.agent_topic(agent_id, namespace)`. Read the current Server state after reconnecting.
- Server not restarting with its history → `store:` is unset; add `store: :ets`
  (or Postgres) for checkpoint+rehydrate.
