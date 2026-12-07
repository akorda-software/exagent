---
name: exagent-actors
description: >
  Use this skill when supervising keyed ExAgent coordination actors, fenced
  actor checkpoints, cron calendars, actor team topologies, domain signals,
  wildcard routers, local Bus, volatile Journal or single-attempt webhooks.
---

# Supervise keyed actors and route domain signals

All modules in this skill are **Candidate** APIs added in 3.2.0.

## When to use

| Need | Entry |
|---|---|
| Keyed OTP entity with pure transitions and directives | `ExAgent.Coordination.Actors` (candidate) + `ExAgent.Coordination.Actor` (candidate) |
| Fenced ETS/PostgreSQL checkpoints for actors | `ExAgent.Coordination.Actors.CheckpointStore.store/2` (candidate) |
| DST-aware cron schedules for `:cron` directives | `ExAgent.Coordination.Actors.Calendar` (candidate) (optional `:crontab` + IANA TZDB) |
| Revisioned team of cooperating actors | `ExAgent.Coordination.Actors.Topology` (candidate) |
| Domain input envelope and CloudEvents 1.0 codec | `ExAgent.Coordination.Signal` (candidate) |
| Pure `*`/`**` wildcard routing with `:where` guards | `ExAgent.Coordination.Router` (candidate) |
| Node-local signal fan-out, `before_publish:` and `await/3` | `ExAgent.Coordination.Bus` (candidate) |
| Bounded volatile history with cursors and causal trace | `ExAgent.Coordination.Journal` (candidate) |
| Single-attempt CloudEvents HTTP/1 POST + HMAC-SHA256 | `ExAgent.Coordination.Webhook` (candidate) |
| Multi-turn LLM chat, delegation, handoff or durable DAG | Load `exagent-server`, `exagent-coordination` or `exagent-jobs` |

## Exact APIs

- Supervise `{ExAgent.Coordination.Actors, runtime}` (candidate). `%ExAgent.Coordination.Actors{}` (candidate) requires `:registry` and `:supervisor`; optional `:partition`, `:checkpoint_store`, `:next_fire`, `:jobs`, `max_pending: 32`, `timeout: 5_000`, `restart_intensity: {3, 5_000}`, `max_directives_per_signal: :infinity`, `max_resources: :infinity`, `max_state_bytes: :infinity`. Started runtime config is authoritative; callers only need `:registry`, `:supervisor`, and optional `:partition`.
- `ExAgent.Coordination.Actor` (candidate) callbacks: `init/1`, `handle_signal/3` (`{next_data, directives}`), optional `validate/1` (`:ok | {:error, reason}` before `:start_source` replacement), optional `terminate/2` (bounded by `min(runtime.timeout, 5_000)`).
- Lifecycle & control: `ExAgent.Coordination.Actors.get_or_start/5` (candidate) (`restart: :temporary | :transient`, `idle_timeout: :infinity | pos_integer()`, `max_restarts: 3`, `max_seconds: 5`, `attach: pid`), `ExAgent.Coordination.Actors.attach/3` (candidate), `ExAgent.Coordination.Actors.detach/2` (candidate), `ExAgent.Coordination.Actors.call/4` (candidate), `ExAgent.Coordination.Actors.dispatch/4` (candidate), `ExAgent.Coordination.Actors.relay/2` (candidate), `ExAgent.Coordination.Actors.hibernate/2` (candidate), `ExAgent.Coordination.Actors.thaw/4` (candidate), `ExAgent.Coordination.Actors.stop/2` (candidate), `ExAgent.Coordination.Actors.list/2` (candidate) (`limit: 100`, 1..1_000, `after:`), `ExAgent.Coordination.Actors.count/1` (candidate), `ExAgent.Coordination.Actors.snapshot/2` (candidate), `ExAgent.Coordination.Actors.partition/2` (candidate).
- Directives: `{:spawn, tag, id, mod, input, parent_policy, restart}`, `{:adopt, tag, id, parent_policy}`, `{:spawn_process, tag, spec | (handle -> spec)}`, `{:stop_child, tag}`, `{:start_source, tag, id, mod, input}`, `{:stop_source, tag}`, `{:send, id, signal}`, `{:parent, signal}`, `{:publish, tag, bus, signal | [signal]}`, `{:schedule, tag, ms, signal}`, `{:repeat, tag, ms, signal}`, `{:cron, tag, expr, tz, signal}`, `{:cancel_timer, tag}`, `{:job, tag, name, fun_0, opts}`, `{:stop, reason}`.
- `ExAgent.Coordination.Actors.CheckpointStore.store/2` (candidate) (`:namespace`, `codec: :etf | {:json, dump/1, load/1}`). PostgreSQL requires unified `ExAgent.Migration.up(version: 2)`. ETF uses `[:safe, :used]`. Conflict stops writer with `{:shutdown, :checkpoint_conflict}`.
- `ExAgent.Coordination.Actors.Calendar.new/1` (candidate) requires `fold: :first | :second`; optional `:time_zone_database`, `:clock`. `ExAgent.Coordination.Actors.Calendar.scheduler/1` (candidate) plugs into `:next_fire`.
- `ExAgent.Coordination.Actors.Topology.new/2` (candidate) (`revision: 1`, `max_nodes: 64`, `max_edges: 256`, `max_depth: 16`, `max_concurrency: 8`), `ExAgent.Coordination.Actors.Topology.reconcile/4` (candidate) (`:expected_revision`, `:previous`, `:timeout`), `ExAgent.Coordination.Actors.Topology.ensure_node/5` (candidate), `ExAgent.Coordination.Actors.Topology.status/3` (candidate).
- `ExAgent.Coordination.Signal.new/3` (candidate), `ExAgent.Coordination.Signal.child/4` (candidate), `ExAgent.Coordination.Signal.strip_content/1` (candidate), `ExAgent.Coordination.Signal.to_cloudevent/2` (candidate), `ExAgent.Coordination.Signal.from_cloudevent/2` (candidate) (`max_bytes: 1_048_576`, reads 1.0/1.0.x, writes 1.0).
- `ExAgent.Coordination.Router.new/2` (candidate) (`max_routes: 1024`), `ExAgent.Coordination.Router.add/2` (candidate), `ExAgent.Coordination.Router.remove/2` (candidate), `ExAgent.Coordination.Router.matches?/2` (candidate), `ExAgent.Coordination.Router.route/2` (candidate).
- `ExAgent.Coordination.Bus.start_link/1` (candidate) (`:name`, `max_subscriptions: 1024`, `before_publish: nil`), `ExAgent.Coordination.Bus.subscribe/3` (candidate), `ExAgent.Coordination.Bus.subscribe_actors/3` (candidate), `ExAgent.Coordination.Bus.publish/3` (candidate) (`timeout: 5_000`), `ExAgent.Coordination.Bus.await/3` (candidate) (`timeout: 5_000`, `:check`, `:where`).
- `ExAgent.Coordination.Journal.start_link/1` (candidate) (`:bus`, `:name`, `max_entries: 1_000`, `max_bytes: 8_388_608`, `max_message_queue_len: 64`, `max_watchers: 128`), `ExAgent.Coordination.Journal.events_since/5` (candidate), `ExAgent.Coordination.Journal.trace_chain/3` (candidate), `ExAgent.Coordination.Journal.subscribe/3` (candidate).
- `ExAgent.Coordination.Webhook.deliver/3` (candidate) (`timeout: 5_000`, `mode: :binary | :structured`, `max_bytes: 1_048_576`, `:secret`, `:authorization`) and `ExAgent.Coordination.Webhook.verify/4` (candidate) (`:now`, `tolerance: 300`).

## Canonical complete snippet

**Candidate API.** Starts a local `Actors` runtime and `Bus`, routes a domain signal to a keyed actor on demand, and verifies state and handler purity.

```elixir
alias ExAgent.Coordination.{Actors, Bus, Signal, Testing}

defmodule Example.OrderActor do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def init(id), do: %{id: id, events: []}

  @impl true
  def handle_signal(:signal, %Signal{type: type}, data),
    do: {%{data | events: [type | data.events]}, []}

  def handle_signal(_type, _payload, data), do: {data, []}
end

rt = %Actors{registry: Example.ActorReg, supervisor: Example.ActorSup}
{:ok, rt_pid} = Actors.start_link(rt)
{:ok, bus} = Bus.start_link(name: Example.ActorBus)

try do
  {:ok, _} =
    Bus.subscribe_actors(bus, "order.*",
      runtime: rt,
      key: fn %Signal{subject: id} -> {:ok, id} end,
      activation: {:get_or_start, Example.OrderActor, & &1.subject, []}
    )

  paid = Signal.new!("order.paid", %{"cents" => 1_200}, subject: "order-7")
  {:ok, %{deliveries: [%{status: :accepted}]}} = Bus.publish(bus, paid)
  {:ok, %{data: %{events: ["order.paid"]}}} = Actors.snapshot(rt, "order-7")
  {%{events: ["order.paid"]}, []} = Testing.run_handler(Example.OrderActor, Example.OrderActor.init("order-7"), signal: paid)
after
  GenServer.stop(bus)
  Supervisor.stop(rt_pid)
end
```

## Returns and errors

- `ExAgent.Coordination.Actors.get_or_start/4` (candidate) and `ExAgent.Coordination.Actors.get_or_start/5` (candidate): `{:ok, pid}` | `{:ok, pid, attachment}` | `{:error, :activation_unconfirmed | :restart_limit | {:conflict, :lifecycle} | {:start_failed, %{callback: mod, error: exc_mod | :throw | :exit}}}`; calling a stopped runtime raises `ArgumentError`.
- `ExAgent.Coordination.Actors.dispatch/4` (candidate): `{:error, :busy}` at the `:max_pending` ingress limit. `ExAgent.Coordination.Actors.stop/2` (candidate): `{:error, :not_found}` only when the key has no actor, activation or pending work.
- `ExAgent.Coordination.Actors.relay/2` (candidate): `{:error, :source_retired}` for a stale generation; ingress outcomes include `:source_retired` and `:parent_retired`.
- `:directive_failed` payload: `%{target: {:job | :publish, tag} | :batch | key, reason: :busy | {:capacity, :directives | :resources, n} | {:result_unconfirmed, job_id} | ...}`.
- Checkpoints (`ExAgent.Coordination.Actors.CheckpointStore` (candidate)): writer conflict stops the actor with `{:shutdown, :checkpoint_conflict}`; `ExAgent.Coordination.Actors.hibernate/2` (candidate) returns `{:error, :conflict}`, `{:error, :nonportable_checkpoint}`, `{:error, {:capacity, :state_bytes, bytes}}`, `{:error, :jobs_pending}` or `{:error, {:unified_migration_required, 2}}`.
- Signals: `ExAgent.Coordination.Signal.new/3` (candidate) returns `{:error, :invalid_type}`; CloudEvents returns `:invalid_attribute | :invalid_json | :too_large | :unrepresentable | :unsupported_version | :unsupported_content`; `ExAgent.Coordination.Bus` (candidate) returns `{:error, :not_running | {:rejected, reason} | :max_subscriptions}`; `ExAgent.Coordination.Journal` (candidate) returns `{:error, :cursor_expired | :max_watchers}`; `ExAgent.Coordination.Webhook.deliver/3` (candidate) returns `{:error, :unconfirmed | {:http_status, status} | {:not_sent, reason}}`, and `ExAgent.Coordination.Webhook.verify/3` (candidate) returns `{:error, :invalid_signature}`.

## Hard invariants & pitfalls

- Never call `ExAgent.Coordination.Bus.publish/3` (candidate) inside `handle_signal/3` — it deadlocks two mutually publishing actors. Return `{:publish, tag, bus, signal}` instead.
- Keep `init/1` and `validate/1` pure and fast (`init/1` serializes on the runtime's `DynamicSupervisor`). Move I/O and model calls to `{:job, ...}`.
- Checkpoints save only `data` and `:cron` entries (never PIDs, refs, ports, closures, one-shot/repeat timers, sources or live processes). Re-arm volatile resources on `:recovered` (`%{from: :checkpoint | :input}`).
- Finite `:idle_timeout` requires `:checkpoint_store` on the runtime; without one, `get_or_start/5`, `reconcile/4` and `subscribe_actors/3` raise `ArgumentError`.
- Orderly stop cancels the actor's volatile `{:job}` work (queued: `effect: :not_started`; in-flight: `effect: :unknown`), stops owned processes, runs bounded `terminate/2`, and retires the incarnation.
- `ExAgent.Coordination.Journal` (candidate) is volatile; arm `subscribe/3` before draining `events_since/5`, commit `scanned_through` even on empty pages, and resync from a durable outbox on `:cursor_expired`.
- Run `ExAgent.Coordination.Webhook.deliver/3` (candidate) inside a job or `Jobs.Durable` tool (never inline in a Bus subscriber) and reconcile `:unconfirmed` by signal ID before retrying.

## Verify

Use `ExAgent.Coordination.Testing.run_handler/3` (candidate) and `assert_signal/3` (candidate), or scaffold via `mix exagent.gen.actor` (candidate). Read `docs/guides/actors.md`, `docs/guides/signals.md`, and `docs/guides/recipes/coordination-actors.md`.
