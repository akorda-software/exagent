# Keyed actors and teams

> #### Candidate APIs (Added in 3.2.0) {: .info}
>
> `ExAgent.Coordination.Actors`, `ExAgent.Coordination.Actor`,
> `ExAgent.Coordination.Actors.CheckpointStore`,
> `ExAgent.Coordination.Actors.Calendar`,
> `ExAgent.Coordination.Actors.Topology`, `ExAgent.Coordination.Testing` and
> `mix exagent.gen.actor` are **Candidate** APIs. They are public and ready for
> adoption, and may evolve in a minor release with a documented migration.

Some applications need a lightweight, keyed OTP process per business entity
(an order, a customer account, a feed, or a monitor) that reacts to domain
signals, tracks timers or live OTP children, checkpoints its state, and runs
model calls or external work in background jobs without blocking its mailbox.

> #### How to read this guide {: .tip}
>
> Start with the first two sections (**When to use** and **Minimal working
> actor**) to get a keyed actor running in 2 minutes. Come back to later
> sections only when you need PostgreSQL persistence, cron calendars, budgets
> or multi-actor team topologies.

## When to use keyed actors (and when not to)

Choose the simplest primitive that matches your problem:

- **Use `ExAgent.Server` + `ExAgent.Conversations`** for multi-turn LLM chats
  with message history, streaming deltas, demand-paced UI events, forking and
  persisted approvals.
- **Use `ExAgent.Coordination.Composition` / `Flow`** for fixed, durable
  multi-step pipelines or bounded map/parallel batches driven by Elixir code.
- **Use `ExAgent.Jobs.Durable`** with Oban for work that must survive node
  restarts, enforce persisted C7 approvals, or be claimed across replicas.
- **Use `ExAgent.Coordination.Actors` *(candidate)*** when you want an entity
  addressed by an application key (`order_id`, `{tenant, account_id}`) whose
  pure `handle_signal/3` callback updates state and returns declarative
  directives (timers, cron, sources, owned OTP processes, Bus publications, or
  background `:job` calls).

Actors are **local to one BEAM node** and their signals are **volatile**. When
an effect or transition must survive a node crash, run it in `ExAgent.Jobs.Durable`
or commit it in your database alongside an outbox.

## Minimal working actor

An actor callback implements `ExAgent.Coordination.Actor` with `init/1` and
`handle_signal/3`. A handler returns `{next_data, directives}` and never blocks
on I/O or LLM calls:

```elixir
defmodule MyApp.OrderActor do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def init(order_id), do: %{order_id: order_id, total_cents: 0, errors: 0}

  @impl true
  def handle_signal(:started, nil, data) do
    {data, [{:repeat, :heartbeat, 30_000, {:tick, nil}}]}
  end

  def handle_signal(:recovered, %{from: _source}, data) do
    {data, [{:repeat, :heartbeat, 30_000, {:tick, nil}}]}
  end

  def handle_signal(:add_item, %{cents: cents}, data) do
    {%{data | total_cents: data.total_cents + cents}, []}
  end

  def handle_signal(_type, _payload, data), do: {data, []}
end
```

Supervise `{ExAgent.Coordination.Actors, runtime}` in your application tree,
then activate and signal keys through `Actors`:

```elixir
alias ExAgent.Coordination.Actors

runtime = %Actors{
  registry: MyApp.ActorRegistry,
  supervisor: MyApp.ActorSupervisor,
  jobs: MyApp.Jobs
}

# Add {Actors, runtime} to your application supervision tree.
{:ok, _pid} = Actors.get_or_start(runtime, "order-17", MyApp.OrderActor, "order-17")
{:ok, state} = Actors.call(runtime, "order-17", :add_item, %{cents: 2_500})
state.total_cents
# => 2_500
```

- **One authoritative configuration per runtime:** the runtime keeps the
  validated configuration it started with (`:checkpoint_store`, `:next_fire`,
  `:jobs`, `:max_pending`, `:timeout`, `:restart_intensity` (`{3, 5_000}` by
  default: the child restart budget of the runtime's supervisor), and optional
  budgets). Any caller struct with the same `:registry` and `:supervisor` (plus
  optional `:partition`) reaches the running runtime with its started
  configuration. Calling a runtime that is not running raises `ArgumentError`.
- **Keep `init/1` pure and fast:** `init/1` executes inside the runtime's
  `DynamicSupervisor`, which serializes starts across the runtime. Move slow
  setup to a signal handler or a `{:job, ...}` directive so other activations
  do not time out with `{:error, :activation_unconfirmed}`.
- **Sanitized start failures:** if `init/1` raises, throws, or exits, the
  caller receives `{:error, {:start_failed, %{callback: module, error: error}}}`
  where `error` is the exception module, `:throw`, or `:exit`. The input seed
  and stacktrace are never returned in receipts or `:directive_failed`.

## Lifecycle, recovery and attachments

```mermaid
flowchart TD
  Start["get_or_start(runtime, id, mod, seed, opts)"] --> Check{"Checkpoint found?"}
  Check -- "No (fresh)" --> InitNew["init(seed)"] --> SigStarted["Deliver :started"]
  Check -- "Yes (v1 row)" --> Claim["Validate + CAS claim"] --> Restore["Restore data & cron"] --> SigRecCP["Deliver :recovered %{from: :checkpoint}"]
  Crash["Abnormal crash (:transient root)"] --> HasCP{"Checkpoint saved?"}
  HasCP -- "Yes" --> Claim
  HasCP -- "No" --> InitRec["init(seed)"] --> SigRecIn["Deliver :recovered %{from: :input}"]

  SigStarted --> Live["Active actor"]
  SigRecCP --> Live
  SigRecIn --> Live

  Live -- "idle_timeout / hibernate" --> Save["Drain self-failures + CAS save"]
  Save -- "Saved" --> StopProc["Stop owned processes"] --> Term["Bounded terminate/2"] --> Exit["Exit (Registry updated)"]
  Save -- ":conflict" --> Fence["Exit {:shutdown, :checkpoint_conflict}"]
  Save -- "Retryable error" --> Live

  Live -- "{:stop, reason} / Actors.stop" --> CancelJobs["Cancel volatile actor jobs"] --> StopProc
```

Give the supervised runtime a `:checkpoint_store` to enable idle sleep and
recovery. A client (such as a LiveView or channel) can attach during activation
so the entity stays awake while the client is connected:

```elixir
alias ExAgent.Coordination.Actors

opts = [restart: :transient, idle_timeout: 30_000, attach: self()]
{:ok, _pid, attachment} = Actors.get_or_start(runtime, order_id, OrderActor, seed, opts)
# When the client releases the entity, allow its idle deadline to start.
:ok = Actors.detach(runtime, attachment)
```

Key lifecycle rules:

- **Reuse the same policy per key:** `:restart` defaults to `:temporary` and
  `:idle_timeout` defaults to `:infinity`. Passing a different lifecycle policy
  for an active or starting key returns `{:error, {:conflict, :lifecycle}}`.
- **Store required for idle:** a finite `:idle_timeout` requires
  `:checkpoint_store` on the runtime. Without one, `get_or_start/5`,
  `Topology.reconcile/4`, and `Bus.subscribe_actors/3` raise `ArgumentError`.
- **Attachments keep the actor awake:** `attach: pid` returns
  `{:ok, actor_pid, attachment}` (up to 1,024 clients per incarnation). Client
  exit detaches automatically. Signals renew the idle deadline; queued attaches
  are serviced before idle sleep begins. After a crash, attach again to the
  replacement PID.
- **Restart budget:** `:transient` roots recover within `:max_restarts`
  (default `3`) in `:max_seconds` (default `5`). Exhausting the budget returns
  `{:error, :restart_limit}` for one window or until `Actors.stop/2`.
- **Uniform `:recovered` signal:** a fresh actor receives `:started`. A
  `:transient` root restarting from its original input without a checkpoint
  receives `:recovered` with `%{from: :input}`. Every activation from a saved
  checkpoint (crash recovery, `thaw/4`, or wake after idle) restores data and
  cron first, then delivers `:recovered` with `%{from: :checkpoint}`. Keep
  one-time business side effects out of `init/1` and `:recovered`.
- **Orderly runtime shutdown:** when the runtime supervisor shuts down cleanly,
  eligible managed roots (`restart: :transient` or finite `:idle_timeout`) with
  a `:checkpoint_store`, no parent, and no pending jobs attempt a time-limited
  checkpoint before `terminate/2`.

## Persist actors on one or more Phoenix replicas

Use `ExAgent.Coordination.Actors.CheckpointStore.store/2` to back
`:checkpoint_store` with `ExAgent.Store.ETS` (in-VM) or `ExAgent.Store.Postgres`
(across deploys and replicas) using compare-and-set (CAS) and per-incarnation
writer fencing.

On PostgreSQL, apply unified migration version 2 first. For an installation
already on version 1, put these callbacks in a transactional Ecto migration
using the same table options as version 1:

```elixir
def up, do: ExAgent.Migration.up(version: 2)
def down, do: ExAgent.Migration.down(version: 1)
```

> #### Rolling back migration version 2 {: .warning}
>
> Roll back to version 1 only after stopping actor writers and emptying the
> `exagent_actor_checkpoints` relation.

Configure every replica with the same Repo, Store namespace, partition and
entity ID:

```elixir
alias ExAgent.Coordination.Actors

runtime = %Actors{
  registry: MyApp.ActorRegistry,
  supervisor: MyApp.ActorSupervisor,
  checkpoint_store:
    Actors.CheckpointStore.store({ExAgent.Store.Postgres, MyApp.Repo},
      namespace: "orders"
    )
}
# Add {Actors, runtime} to the host supervision tree.
```

How fencing and codecs work:

- **ETS vs. PostgreSQL:** `Actors.CheckpointStore.store(:ets)` runs the exact
  same CAS protocol in the supervised ETS Store and loses its rows when the
  table owner exits. PostgreSQL keeps checkpoints across node restarts at Store
  format level `1`.
- **Writer fencing across replicas:** activating from a saved row validates the
  envelope and `:max_state_bytes`, then claims the observed revision with a
  fresh 16-byte writer token before restoring cron or delivering `:recovered`.
  A competing claim returns `{:error, :conflict}`. A superseded running actor
  discovers the conflict on its next save: explicit `hibernate` returns
  `{:error, :conflict}`, and an explicit or idle writer exits with
  `{:shutdown, :checkpoint_conflict}` (even for `:transient` roots) and emits
  `[:exagent, :actor, :checkpoint]` with `outcome: :conflict`.
- **Absent keys on two replicas:** if no row exists yet, two replicas can both
  start from input; the first confirmed insert wins and the second conflicts on
  checkpoint. Fencing covers checkpoints, not in-flight handler effects — route
  external side effects through idempotent services or `Jobs.Durable` / C7.
- **Lost write replies:** a retryable write error keeps the actor running,
  preserves its expected revision, and retries idle saves with exponential
  backoff (`100 ms` up to `5 s`). If the original write actually committed, the
  next CAS detects `:conflict`.
- **ETF `:safe` default and JSON codec:** checkpoints default to `:etf` decoded
  with `[:safe, :used]` (all persisted atoms must already exist on the node).
  For JSON, pass `codec: {:json, &MyApp.ActorJSON.dump/1, &MyApp.ActorJSON.load/1}`
  where both callbacks map the full v1 envelope (`%{version: 1, data: ..., calendar: ...}`)
  and return `{:ok, value}` or an error. JSON object keys must be distinct at
  every depth — a collision such as `:count` and `"count"` fails with
  `:checkpoint_codec_failed` before any write or host decoder call. PIDs,
  ports, references and functions anywhere in checkpoint data are rejected
  before writing with `{:error, :nonportable_checkpoint}`.

### Redis with host-owned checkpoint functions

For single-writer deployments, a host can supply its own `%{load: fn/1, save: fn/2}`
map as `:checkpoint_store`. Return a distinct error reason (not `:conflict`) for
transient failures so the actor retries instead of fencing itself:

```elixir
key = fn identity ->
  digest = :crypto.hash(:sha256, :erlang.term_to_binary(identity, [:deterministic]))
  "orders:actor:v1:" <> Base.url_encode64(digest, padding: false)
end

%{
  load: fn identity ->
    case Redix.command(MyApp.Redis, ["GET", key.(identity)]) do
      {:ok, nil} ->
        :not_found

      {:ok, bytes} ->
        with {:ok, json} <- Jason.decode(bytes), do: MyApp.ActorJSON.load(json)

      {:error, _} ->
        {:error, :redis_unavailable}
    end
  end,
  save: fn identity, checkpoint ->
    with {:ok, json} <- MyApp.ActorJSON.dump(checkpoint),
         {:ok, bytes} <- Jason.encode(json),
         {:ok, "OK"} <- Redix.command(MyApp.Redis, ["SET", key.(identity), bytes]) do
      :ok
    else
      _ -> {:error, :checkpoint_failed}
    end
  end
}
```

This Redis recipe requires the host to guarantee a single active writer per key.
Use the bundled PostgreSQL `CheckpointStore` when replicas can overlap during
deploys.

### What a checkpoint restores and what to re-arm on `:recovered`

| Resource | Checkpoint v1 | On `:recovered` |
|---|---|---|
| Callback data | Restores `data` as saved | Read the restored data directly. |
| Cron timers | Restores expressions, time zones, tags and signals (including pending retries) | Returning `:cron` with the same tag replaces the existing timer. |
| One-shot and interval timers | Omitted | Return `:schedule` or `:repeat` for timers still due; store absolute deadlines in `data` when needed. |
| Sources and actor children | Omitted | Return `:start_source` or `:spawn` for owned resources; reconcile or adopt independent children by ID. |
| Owned OTP processes and relay handles | Omitted | Return `{:spawn_process, tag, spec}` to restart with a fresh handle; keep only portable config in `data`. |
| Attachments and pending jobs | Outside the checkpoint | Clients re-attach to the new PID; reconcile external effects before re-issuing work. |

An eligible idle root has no volatile timers, actor children, sources or pending
jobs. Owned OTP processes (`{:spawn_process, ...}`) may stay connected while the
checkpoint runs and are torn down once the save commits.

## Directives, live processes and background jobs

`handle_signal/3` returns `{next_data, directives}` from a closed set of
directives:

| Directive | Effect |
|---|---|
| `{:spawn, tag, id, callback, input, parent_policy, restart_policy}` | Start an owned child actor (`parent_policy`: `:stop`, `:continue`, or `:emit_orphan`). |
| `{:adopt, tag, id, parent_policy}` | Adopt an existing actor under `tag`. |
| `{:spawn_process, tag, spec_or_factory}` | Start a temporary OTP child in a private supervisor. |
| `{:stop_child, tag}` | Stop an owned actor child or OTP process under `tag`. |
| `{:start_source, tag, id, callback, input}` | Validate and start/replace a source actor under `tag`. |
| `{:stop_source, tag}` | Stop the source under `tag` and retire late relays. |
| `{:send, id, {type, payload}}` | Admit a signal to another actor in the same partition. |
| `{:parent, {type, payload}}` | Relay a signal to the bound parent process. |
| `{:publish, tag, bus, signal_or_list}` | Publish to `Coordination.Bus` in a runtime task outside the handler. |
| `{:schedule, tag, delay_ms, signal}` | One-shot volatile timer. |
| `{:repeat, tag, interval_ms, signal}` | Repeating volatile interval timer. |
| `{:cron, tag, expr, tz, signal}` | Calendar timer scheduled by `:next_fire` (saved in checkpoints). |
| `{:cancel_timer, tag}` | Cancel any timer or retrying cron entry under `tag`. |
| `{:job, tag, name, fun_0, opts}` | Run slow work in the runtime's `ExAgent.Jobs` store. |
| `{:stop, reason}` | Complete the directive batch, then retire this actor cleanly. |

### Supervise live OTP processes and relay signals

Use `{:spawn_process, tag, spec}` when an actor needs to own a PubSub
subscriber, socket, or port. Pass a child spec, module, `{module, args}`, or a
1-arity factory function receiving an opaque generation-bound relay handle for
`Actors.relay/2`:

```elixir
defmodule Subscriber do
  use GenServer
  alias ExAgent.Coordination.Actors
  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  def init({topic, handle}) do
    {:ok, _} = Registry.register(MyApp.Topics, topic, nil)
    {:ok, handle}
  end

  def handle_info({:broadcast, value}, handle) do
    Actors.relay(handle, {:sample, value})
    {:noreply, handle}
  end
end

# Returned from handle_signal(:started, ...) and handle_signal(:recovered, ...)
{:spawn_process, :feed, fn handle -> {Subscriber, {topic, handle}} end}
```

- Keep the factory and child `init/1` fast, and call `Actors.relay/2` only after
  `start_link` returns.
- `Actors.relay/2` goes through the owner's bounded ingress (`:busy`, `:timeout`,
  `:delivery_unconfirmed`) and returns `{:error, :source_retired}` once the
  process or owner generation has been replaced or stopped.
- Reusing `tag` starts the replacement **before** stopping the old process; a
  start failure sends `:directive_failed` with target `{:process, tag}` and
  keeps the old process running. (Avoid unique global/registered names that
  would block overlapping startup.)
- The running owner receives `:resource_started` with
  `%{kind: :process, tag: tag, pid: pid}` on startup and `:process_exit` with
  `%{tag: tag, reason: reason}` on observed exit. Return another
  `{:spawn_process, ...}` directive to reconnect.
- Remove a process with `{:stop_child, tag}`. Keep PIDs and relay handles out of
  checkpoint `data`.

### Heartbeat and polling sources

A heartbeat source uses `:repeat` and relays to its owner with `{:parent, ...}`
(start it with `{:start_source, :pulse, {id, :pulse}, Heartbeat, 1_000}`):

```elixir
defmodule Heartbeat do
  @behaviour ExAgent.Coordination.Actor
  def init(ms), do: ms
  def handle_signal(:started, _, ms), do: {ms, [{:repeat, :clock, ms, {:tick, nil}}]}
  def handle_signal(:tick, _, ms), do: {ms, [{:parent, {:beat, :alive}}]}
  def handle_signal(_, _, ms), do: {ms, []}
end
```

For polling, run each read inside a `{:job, ...}` directive so slow I/O never
blocks the source's mailbox (start with
`{:start_source, :poll, {id, :poll}, Poll, %{ms: 5_000, read: read}}`):

```elixir
defmodule Poll do
  @behaviour ExAgent.Coordination.Actor
  def init(settings), do: settings
  def handle_signal(:started, _, s), do: {s, [{:repeat, :clock, s.ms, {:tick, nil}}]}
  def handle_signal(:tick, _, s), do: {s, [{:job, :poll, "poll", s.read, []}]}
  def handle_signal(:job_finished, %{tag: :poll, job: job}, s),
    do: {s, [{:parent, {:sample, job.result}}]}
  def handle_signal(_, _, s), do: {s, []}
end
```

### Stop cleanly, cancel actor jobs and inspect inventory

An actor can stop itself from a handler with `{:stop, reason}` — for example,
after repeated directive failures:

```elixir
defmodule FeedActor do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def init(_input), do: %{errors: 0, limit: 3}

  @impl true
  def handle_signal(:directive_failed, _failure, data) do
    data = %{data | errors: data.errors + 1}
    directives = if data.errors == data.limit, do: [{:stop, {:max_errors, data.errors}}], else: []
    {data, directives}
  end

  def handle_signal(_type, _payload, data), do: {data, []}
end
```

What happens during retirement and cleanup:

- **Batch runs before stop:** every directive in the accepted batch runs before
  the first `{:stop, reason}` retires the incarnation. A `:transient` root stays
  stopped.
- **Volatile actor jobs are cancelled:** an orderly stop (`Actors.stop/2` or
  `{:stop, reason}`) retires the logical identity and cancels every volatile
  `{:job, ...}` owned by that incarnation, including jobs with explicit IDs.
  - A job still waiting in `Jobs`'s optional `:max_queued` FIFO is removed
    before execution and reports `:cancelled` with
    `diagnostic: %{type: "actor_stopped", effect: :not_started}`.
  - An already-running job is interrupted and reports `:cancelled` with
    `diagnostic: %{type: "actor_stopped", effect: :unknown}` (usage and cost
    remain unknown; reconcile external writes before retrying).
  - Calling `Actors.stop/2` on a key that crashed while jobs were still in
    flight retires those pending deliveries and returns `:ok` so a replacement
    never inherits them.
  - For work meant to outlive the actor or be shared across consumers, start it
    with `Jobs.start/4` from the host or use `Jobs.Durable`.
- **Bounded `terminate/2` cleanup:** actors and sources may implement the
  optional `terminate(reason, data)` callback. It runs once in a monitored
  process within the smaller of `runtime.timeout` and `5 s` (sharing the
  shutdown budget after any eligible checkpoint and after owned process
  teardown). Put handles needed for cleanup in `data`. Direct `:kill` skips
  `terminate/2`.
- **Partition inventory:** `Actors.count(runtime)` counts registered actors in
  the partition, and `Actors.list(runtime, limit: 100)` pages `{id, pid, callback}`
  tuples (1–1,000 per page) with an opaque `cursor` (`after: cursor` until
  `nil`). Graceful stops (`Actors.stop/2`, `{:stop, reason}`, idle, hibernate)
  remove the Registry entry before returning; after `:kill`, Registry cleanup
  may lag briefly. Use `Actors.snapshot(runtime, id)` to inspect tracked
  resources on one live actor.

## Bound actor work and replace sources safely

### Queueing jobs vs. queueing model calls

`ExAgent.Jobs` caps concurrent `{:job, ...}` executions with `:max_running`
(default `8`) and accepts opt-in `:max_queued` (default `0`, per-node FIFO):

- **For non-LLM bursts** (such as webhook deliveries to an endpoint accepting 8
  connections), configure `{ExAgent.Jobs, name: MyApp.Jobs, max_running: 8, max_queued: 56}`.
  The job timeout covers both FIFO wait and execution. Overflow returns
  `:directive_failed` with `:busy`.
- **For LLM bursts from many actors**, size `:max_running` for the burst and
  limit concurrent model requests with `ExAgent.RateLimiter` `concurrency:`
  (which queues per node; shared Postgres limiters refuse immediately). See
  [Burst model work](recipes/coordination-actors.md#burst-model-work-from-many-actors).

### Runtime budgets

Optional budgets on `%Actors{}` default to `:infinity` and accept any
non-negative integer:

```elixir
runtime = %Actors{
  registry: MyApp.ActorRegistry,
  supervisor: MyApp.Actors,
  max_directives_per_signal: 16,
  max_resources: 8,
  max_state_bytes: 256_000
}
```

- **`:max_directives_per_signal` and `:max_resources`:** checked before running
  any directive in a transition (`:max_resources` counts peak tracked children,
  owned processes, adopted topology nodes, and sources). On excess, **no**
  directive runs, previous `data` is kept, the triggering signal is consumed,
  and the actor receives `:directive_failed` with
  `%{target: :batch, reason: {:capacity, :directives | :resources, count}}`.
  Before saving for `hibernate`, idle, or shutdown, the actor drains its own
  queued `:directive_failed` signals so capacity notices are not lost.
- **`:max_state_bytes`:** bounds `:erlang.external_size/1` of the v1 checkpoint
  map at save and restore only (not per transition and not a BEAM heap cap). An
  oversized save writes nothing and returns `{:error, {:capacity, :state_bytes, bytes}}`
  while keeping the actor running; an oversized restore fails before arming any
  calendar entry.

### Safe source replacement with `validate/1`

Implement the optional `validate/1` callback on a source actor so invalid
configuration never stops a working source:

```elixir
defmodule FeedSource do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def validate(%{url: "https://" <> _}), do: :ok
  def validate(_input), do: {:error, :invalid_feed}

  @impl true
  def init(config), do: config

  @impl true
  def handle_signal(_type, _payload, config), do: {config, []}
end

defmodule FeedOwner do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def init(account_id), do: %{account_id: account_id, errors: []}

  @impl true
  def handle_signal(:set_feed, url, state),
    do: {state, [{:start_source, :feed, {state.account_id, :feed}, FeedSource, %{url: url}}]}

  def handle_signal(:directive_failed, %{target: target, reason: reason}, state),
    do: {%{state | errors: [{target, reason} | state.errors]}, []}

  def handle_signal(_type, _payload, state), do: {state, []}
end
```

- `validate/1` runs synchronously in the owner before touching the live source.
  Returning `{:error, reason}` keeps the old source and sends `:directive_failed`
  with `%{target: {:source, :feed}, reason: reason}`. Any other non-`:ok` return
  or exception reports `:invalid_source`.
- Replacing a source under a **different ID** starts the new source before
  stopping the old one; a start failure preserves the old source. Under the
  **same ID**, the old source must stop first, so `validate/1` is what protects
  it.
- Late relays admitted from a stopped or replaced source are discarded for the
  runtime timeout (ingress outcome `:source_retired`). Likewise, `{:parent, signal}`
  is bound to the parent PID; if another process holds the parent key, the relay
  fails with `:parent_retired`.

## Fire actor timers on a calendar

`ExAgent.Coordination.Actors.Calendar` provides the `:next_fire` scheduler for
`{:cron, tag, expression, time_zone, signal}` directives. Add the optional
`{:crontab, "~> 1.2"}` dependency and configure an IANA time zone database such
as `Tz.TimeZoneDatabase` (`Calendar.UTCOnlyTimeZoneDatabase` is rejected):

```elixir
alias ExAgent.Coordination.Actors

defmodule DigestActor do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def init(account_id), do: %{account_id: account_id, digests: 0}

  # On checkpoint recovery, the same tag replaces the restored timer.
  @impl true
  def handle_signal(type, _, state) when type in [:started, :recovered],
    do: {state, [{:cron, :digest, "0 8 * * 1-5", "Europe/Madrid", {:send_digest, nil}}]}

  def handle_signal(:send_digest, _, state), do: {%{state | digests: state.digests + 1}, []}
  def handle_signal(_type, _payload, state), do: {state, []}
end

runtime = %Actors{
  registry: MyApp.ActorRegistry,
  supervisor: MyApp.Actors,
  next_fire: Actors.Calendar.scheduler(fold: :first, time_zone_database: Tz.TimeZoneDatabase)
}
```

DST and cron semantics:

- Accepts 5-field cron, 6-field cron with leading seconds, and standard
  nicknames (`@yearly`, `@annually`, `@monthly`, `@weekly`, `@daily`,
  `@midnight`, `@hourly`, `@minutely`; `@reboot` is rejected).
- **Required `:fold` policy (`:first` or `:second`):** when clocks fall back,
  selects whether the earlier or later occurrence of a repeated wall time fires
  (never both).
- **Forward DST gap:** a wall time skipped when clocks spring forward fires
  once at the transition instant.

```elixir
calendar =
  Actors.Calendar.new(
    fold: :first,
    time_zone_database: Tz.TimeZoneDatabase,
    clock: fn -> ~U[2026-10-25 00:00:00Z] end
  )

Actors.Calendar.next_fire(calendar, "30 2 * * *", "Europe/Madrid")
# => {:ok, ~U[2026-10-25 00:30:00Z]}
```

With `fold: :second`, the same call returns `{:ok, ~U[2026-10-25 01:30:00Z]}`;
if `:clock` raises, exits or throws, the calendar returns
`{:error, :invalid_clock}`.

Positive actor delays start from the next whole monotonic millisecond at or
after the clock reading so fractional milliseconds never trigger an early
wake-up that selects the same cron instant twice (a busy actor may still
process the signal slightly later).

Each actor can hold up to **128** timers (nonnegative integer ms for one-shot
delays, positive integer ms for repeating intervals, and `{type, payload}` with
an atom `type`). If a timer replacement supplies an invalid delay or signal,
the actor keeps its previous timer and receives `:directive_failed` with
`:invalid_timer`. Likewise, v1 calendars allow at most 128 entries with unique
tags, and the runtime rejects malformed checkpoints before claiming them.

Cron entries are persisted in v1 checkpoints; if `:next_fire` fails when
restoring or re-arming, the entry stays in the calendar, notifies
`:directive_failed` once, and retries with exponential backoff from `1 s` to
`60 s` until removed with `{:cancel_timer, tag}`. Timers measure monotonic time,
so deduplicate by fire instant if system-clock rollbacks matter. For schedules
that must run while no actor is awake or survive deploys, use the
[Oban durable calendar recipe](recipes/coordination-actors.md#durable-calendar-work-with-oban).

## Reconcile a team of actors

`ExAgent.Coordination.Actors.Topology` declares a team of cooperating actors as
a validated directed acyclic graph of **processes** (not a workflow or FSM
engine). Cycles, unknown references, `:eager` nodes depending on `:lazy` nodes,
and graphs exceeding `:max_nodes` (`64`), `:max_edges` (`256`), or `:max_depth`
(`16`) fail in `new/2` before any process starts:

```elixir
alias ExAgent.Coordination.Actors.Topology

nodes = [
  [name: :inbox, callback: InboxActor, input: account_id, opts: [restart: :transient]],
  [name: :indexer, callback: IndexActor, input: account_id, owner: :inbox],
  [name: :summary, callback: SummaryActor, input: account_id, depends_on: [:indexer]],
  [name: :audit, callback: AuditActor, input: account_id, owner: :inbox, activation: :lazy]
]

team = Topology.new!(nodes, revision: 1)
{:ok, report} = Topology.reconcile(runtime, account_id, team, expected_revision: nil)
report.confirmed
# => [:inbox, :indexer, :summary]

{:ok, _} = Topology.ensure_node(runtime, account_id, team, :audit)
Topology.status(runtime, account_id, team)
# => %{audit: :running, inbox: :running, indexer: :running, summary: :running}

team_v2 = Topology.new!(Enum.reject(nodes, &(&1[:name] == :summary)), revision: 2)
{:ok, %{steps: [stop: :summary]}} =
  Topology.reconcile(runtime, account_id, team_v2, expected_revision: 1)
```

Key reconciliation guarantees:

- **Wave order and identity:** `reconcile/4` stops removed or changed nodes in
  reverse dependency order, then starts absent eager nodes in waves of at most
  `:max_concurrency` (default `8`). Actor IDs are `{root_id, node.key}` (`:key`
  defaults to `:name`). Adopted nodes use tag `{:topology, name}`, require
  `restart: :temporary`, and count toward the owner's `:max_resources`.
- **CAS via `:expected_revision`:** pass `nil` on first application. A stale
  revision, overlapping writer, or conflicting partial intent returns
  `{:error, {:conflict, %{reason: reason, applied: applied, expected: expected}}}`.
- **Conflicts and failed adoptions:** a live actor with a mismatched owner,
  callback, or lifecycle options is reported under `conflicts` and left
  untouched. If an owner fails to adopt a node that `reconcile/4` just started,
  the node is stopped and listed in `failures` (or `uncertain` as
  `{:withdraw, :stop_unconfirmed}` if the stop could not be confirmed).
- **Empty topology forgets the team:** reconciling `Topology.new!([], revision: n)`
  stops all nodes and clears the team entry (`applied_revision: nil`; use
  `expected_revision: nil` next time).
- **Volatile revision:** applied revisions live in the runtime's memory. To
  restore a team automatically after a runtime restart, keep the desired
  specification in a checkpointed guardian actor
  ([recipe](recipes/coordination-actors.md#compose-subteams-and-keep-the-intent-in-a-guardian)).

## Test and generate actors

Test pure transitions without starting processes using
`ExAgent.Coordination.Testing.run_handler/3` (and `assert_signal/3` for Bus
subscribers), or scaffold a new actor and passing test with
`mix exagent.gen.actor MyApp.Orders.OrderActor` (never overwrites existing
files). See [Test and generate actors](recipes/coordination-actors.md#test-and-generate-actors)
and [Testing and evaluations](testing.md#test-coordination-actors-without-processes).

## Common mistakes to avoid

- **Calling `Bus.publish/3` inside `handle_signal/3`:** two actors publishing
  to each other that way deadlock until timeout. Always return
  `{:publish, tag, bus, signal}` instead.
- **Putting PIDs, refs, or closures in actor state:** checkpoint saves reject
  non-portable terms with `{:error, :nonportable_checkpoint}`. Store keys or
  configuration and re-arm processes on `:recovered`.
- **Running LLM or HTTP I/O in `init/1` or `handle_signal/3`:** `init/1` blocks
  the runtime's `DynamicSupervisor` and handlers block the actor's bounded
  ingress. Offload slow work to `{:job, ...}`.
- **Treating actor checkpoints as durable transaction logs:** checkpoints write
  on `hibernate`, idle, and orderly shutdown — not on every signal. Write
  critical transitions and external effects durably in your database or via
  `ExAgent.Jobs.Durable`.

## Where to go next

- **Domain signals, Bus, Journal and webhooks:** [Signals, Bus, Journal and webhooks](signals.md)
- **Tested actor recipes** (bursts, subteams, tenants, table FSMs, pools, Oban
  Cron): [Actor recipes](recipes/coordination-actors.md)
- **Delegation, handoffs, Sessions and durable Flow/Composition:** [Coordination](coordination.md)

API: `ExAgent.Coordination.Actor`, `ExAgent.Coordination.Actors`,
`ExAgent.Coordination.Actors.Calendar`, `ExAgent.Coordination.Actors.CheckpointStore`,
`ExAgent.Coordination.Actors.Topology`, `ExAgent.Coordination.Testing`,
`Mix.Tasks.Exagent.Gen.Actor`.
