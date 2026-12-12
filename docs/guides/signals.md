# Signals, Bus, Journal and webhooks

> #### Candidate APIs (Added in 3.2.0) {: .info}
>
> `ExAgent.Coordination.Signal`, `ExAgent.Coordination.Router`,
> `ExAgent.Coordination.Bus`, `ExAgent.Coordination.Journal` and
> `ExAgent.Coordination.Webhook` are **Candidate** APIs. They are public and
> ready for adoption, and may evolve in a minor release with a documented
> migration.

When domain events (webhooks, order transitions, sensor samples) need to fan out
to multiple actors or processes by topic pattern, carry causal lineage, retain
recent history for crash-resuming consumers, or cross process boundaries as
CloudEvents 1.0 HTTP webhooks, ExAgent provides a small set of composable,
node-local primitives.

> #### How to read this guide {: .tip}
>
> The primitives layer cleanly one by one — stop at whichever step solves your
> task: **Signal** (envelope) → **Router** (pure wildcard matching) → **Bus**
> (local fan-out) → **Journal & outbox** (crash-resumable history) →
> **CloudEvents & Webhooks** (external HTTP I/O).

## When to use Signals and Bus (and when not to)

- **Use `ExAgent.Event` + PubSub / demand cursors** to observe what an agent
  run, `Server`, or `Session` emitted (token deltas, tool receipts, turn
  terminals). `Signal` and `Event` serve opposite directions and are never
  converted implicitly.
- **Use `ExAgent.Coordination.Signal` + `Router` + `Bus` *(candidate)*** to
  route domain **inputs** by hierarchical dot-separated type strings (`"order.eu.paid"`)
  to keyed actors (activating them on demand) and local processes, with bounded
  deadlines and explicit delivery receipts.
- **Use `ExAgent.Coordination.Journal` *(candidate)*** when a consumer needs
  recent in-memory history with a common cursor across replay and live arrival,
  and pair it with a **PostgreSQL/Oban outbox** when signals must survive Bus
  or VM restarts.
- **Use `ExAgent.Coordination.Webhook` *(candidate)*** inside a job or durable
  tool to send a single-attempt CloudEvents 1.0 HTTP POST with optional
  HMAC-SHA256 signing and explicit `:unconfirmed` handling.

```mermaid
flowchart LR
  Pub["Publisher or {:publish} directive"] --> Hook["before_publish policy"]
  Hook -- "Admitted batch" --> Bus["Coordination.Bus (ETS snapshot + Router)"]
  Hook -- "{:error, reason}" --> Rej["{:error, {:rejected, reason}}"]
  Bus --> Actors["Keyed actors (:signal)"]
  Bus --> Forward["PID forwarders (PubSub / Logger)"]
  Bus --> Journal["Coordination.Journal (bounded ETS ring)"]
  Journal -- "One-shot notice" --> Consumer["JournalConsumer (events_since + CAS cursor)"]
  Consumer -- ":cursor_expired" --> Outbox["PostgreSQL signal_outbox (durable resync)"]
```

## Describe a domain signal

`ExAgent.Coordination.Signal` is a lightweight domain input envelope with
boundary validation, causal chaining, and content redaction. Dynamic `type`
strings are never converted to atoms:

```elixir
alias ExAgent.Coordination.Signal

{:ok, paid} =
  Signal.new("order.eu.paid", %{amount: 4_200},
    source: "/webhook/stripe",
    subject: "order-17",
    metadata: %{traceparent: "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"}
  )

shipped = Signal.child!(paid, "order.eu.shipped", %{carrier: "ups"})
true = {shipped.causation_id, shipped.correlation_id} == {paid.id, paid.id}
Signal.strip_content(shipped).data
# => %{}
Signal.new("order.*")
# => {:error, :invalid_type}
```

- **Type format:** dot-separated ASCII segments matching `[A-Za-z0-9_-]+`.
  Wildcards (`*`, `**`), empty segments, atoms and whitespace are rejected.
- **Causal chaining:** `child/4` sets `causation_id` to `parent.id`, inherits
  `parent.correlation_id` (falling back to `parent.id`), and copies
  `metadata[:traceparent]` verbatim without creating or mutating OpenTelemetry
  spans. An explicit non-nil `:correlation_id` must be a nonempty UTF-8 string
  (passing `false` raises `ArgumentError`).
- **UTC timestamps:** `:time` defaults to `DateTime.utc_now/0`. Explicit values
  must be complete, valid `DateTime` structs with consistent offsets strictly
  under 24 hours and four-digit ISO years both before and after conversion to
  UTC.
- **Redaction:** call `Signal.strip_content/1` before logging or exporting a
  signal whose payload must stay private. It retains routing and correlation
  fields while dropping `data`, non-correlation metadata and any undeclared
  fields. Place application extensions in `:metadata` — signals with extra
  top-level fields cannot be published or used as a parent.

## Match signal types with a router

`ExAgent.Coordination.Router` is a pure value (not a process) that matches
signal types against patterns where `*` matches one segment and `**` matches
zero or more segments in any position. `matches?/2` and `route/2` execute the
same segment matcher so they never diverge:

```elixir
alias ExAgent.Coordination.Router

router =
  Router.new!([
    {"order.**", :audit},
    {"order.*.paid", :billing},
    {"order.eu.paid", :eu_billing},
    {"order.*.paid", :large_orders, priority: 10, where: &(&1.data.amount >= 1_000)}
  ])

Enum.map(Router.route(router, paid), & &1.target)
# => [:large_orders, :eu_billing, :billing, :audit]
Enum.map(Router.route(router, "order.eu.paid"), & &1.target)
# => [:eu_billing, :billing, :audit]
Router.matches?("order", "order.**")
# => true
```

- **Deterministic total order:** matches sort by `:priority` (`-100..100`,
  default `0`) descending, then pattern specificity (literal > `*` > `**`,
  evaluated identically with or without `:where`), then registration order
  (FIFO).
- **Isolated `:where` guards:** a `:where` predicate runs only on a `%Signal{}`
  at routing time (never against a dummy signal during registration, and never
  matching a bare type string). Only `true` matches. Exceptions, throws or exits
  count as a non-match and emit
  `[:exagent, :coordination, :router, :predicate_error]` without signal content.
- **Atomic, bounded updates:** `:max_routes` defaults to `1024`. `add/2`
  validates the entire batch before modifying the router. `remove/2` deletes
  strictly by `:id` (`===`), preserving any explicit non-nil `:id` verbatim
  (including `false`).

## Fan out signals to actors and processes

`ExAgent.Coordination.Bus` is a host-supervised, node-local fan-out process.
Actor subscriptions map each signal to an actor ID with `:key` and deliver
`handle_signal(:signal, %Signal{}, state)` (override the fixed atom with
`signal:`). PID subscribers receive `{:signal, %Signal{}}`:

```elixir
alias ExAgent.Coordination.{Actors, Bus, Signal}

defmodule OrderActor do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def init(order), do: Map.put(order, :seen, [])

  @impl true
  def handle_signal(:signal, %Signal{type: type}, state),
    do: {%{state | seen: [type | state.seen]}, []}

  def handle_signal(_type, _payload, state), do: {state, []}
end

runtime = %Actors{registry: MyApp.ActorRegistry, supervisor: MyApp.Actors}
children = [{Actors, runtime}, {Bus, name: MyApp.Bus}]
{:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)

order_key = fn
  %Signal{subject: nil} -> :skip
  %Signal{subject: order_id} -> {:ok, order_id}
end

{:ok, _} =
  Bus.subscribe_actors(MyApp.Bus, "order.*.paid",
    runtime: runtime,
    key: order_key,
    activation: {:get_or_start, OrderActor, & &1.data, [restart: :transient]}
  )

{:ok, _} = Bus.subscribe(MyApp.Bus, "order.**", pid: self())

{:ok, %{deliveries: deliveries}} = Bus.publish(MyApp.Bus, paid, timeout: 1_000)
Enum.map(deliveries, & &1.status)
# => [:accepted, :accepted]
```

- **Activation modes:** `:activation` defaults to `:if_running`. The
  `{:get_or_start, callback, input_fun, lifecycle_opts}` form activates cold
  actors via `Actors.get_or_start/5` and validates lifecycle options at
  subscription time (a finite `:idle_timeout` requires a runtime
  `:checkpoint_store`).
- **Delivery receipts:** `publish/3` returns `{:ok, %{deliveries: deliveries}}`
  with one receipt (`signal_id`, `subscription_id`, `target`, `status`) per
  matched destination:
  - `:accepted` — PID send completed or actor admitted the signal (does not
    guarantee the handler finished).
  - `:skipped` / `:not_running` — `:key` returned `:skip`, or no live target
    was found.
  - `:busy` / `:hibernating` — full actor ingress, PID mailbox at
    `:max_message_queue_len` (default `64`), or actor currently closing.
  - `:unconfirmed` — activation or dispatch was interrupted and may still
    complete; the Bus never retries it.
  - `{:error, :timeout}` / `{:error, {:start_failed, ...}}` — batch deadline
    (`:timeout`, default `5_000` ms) expired or activation crashed.
- **Envelope check & limits:** `publish/3` raises `ArgumentError` on malformed
  signal structs. Subscriptions cap at `:max_subscriptions` (default `1024`),
  disappear on Bus restart, and auto-remove when a monitored PID exits. Keep
  `:where`, `:key` and `input_fun` side-effect free (they run in a short-lived
  task under `ExAgent.TaskSupervisor`; a congested supervisor can delay task
  startup beyond `:timeout`).

### Publish from an actor

Never call `Bus.publish/3` inside `handle_signal/3`: actor dispatches wait for
ingress consumption, so two actors publishing to each other block until timeout.
Return `{:publish, tag, bus, signal | [signal]}` instead:

```elixir
def handle_signal(:signal, %Signal{type: "order.eu.paid"} = paid, state),
  do: {state, [{:publish, :shipping, MyApp.Bus, Signal.child!(paid, "order.eu.ship")}]}

def handle_signal(:published, %{tag: :shipping, deliveries: deliveries}, state),
  do: {%{state | shipping: Enum.map(deliveries, & &1.status)}, []}

def handle_signal(:directive_failed, %{target: {:publish, :shipping}, reason: reason}, state),
  do: {%{state | shipping: {:error, reason}}, []}
```

The publication runs in a runtime task with the runtime's `:timeout`, returns
receipts as `:published`, counts in `:max_directives_per_signal`, allows at most
`:max_pending` concurrent publications per actor (`:busy` beyond that), and
holds off idle sleep until finished.

### Apply a policy before publication

Configure `before_publish:` on `{Bus, name: ..., before_publish: policy}` to
validate or enrich every batch from both `Bus.publish/3` and actor `{:publish}`
directives before any routing or delivery happens:

```elixir
policy = fn
  %{subject: nil} -> {:error, :tenant_required}
  signal -> %{signal | metadata: Map.put(signal.metadata, "checked", true)}
end
{ExAgent.Coordination.Bus, name: MyApp.PolicyBus, before_publish: policy}
```

The hook runs in a short-lived caller-owned process within the batch deadline;
then the caller routes and sends the admitted batch itself, preserving send
order. Returning `{:error, reason}` rejects the entire batch with
`{:error, {:rejected, reason}}` (and `:directive_failed` for actors). Exceptions
map to `:hook_failed`, invalid signals to `:invalid_hook_result`, and admission
expiry to `:timeout`. Per-destination filtering stays in subscription `where:`.

### Wait for a milestone

`Bus.await/3` opens a fresh monitored PID subscription and then runs an optional
pure `:check` function so you cannot miss a signal that arrived just before
waiting:

```elixir
ExAgent.Coordination.Bus.await(bus, "order.done",
  where: &(&1.correlation_id == request_id),
  check: fn -> lookup_completed.(request_id) end,
  timeout: 1_000
)
```

Return `{:ok, signal}` from `:check` if the milestone is already reached, or
`:pending` to wait for a live publication. Registration, check and wait share
one `:timeout` (default `5_000` ms). If `:check` or `:where` raises, throws or
exits, `Bus.await/3` fails with `{:error, :check_failed}` without affecting
other subscribers; a live signal that simply evaluates `:where` to `false` keeps
the wait open.

## Retain history with Journal and outbox

### Read recent signals and resume a consumer

Start `{ExAgent.Coordination.Journal, name: MyApp.Journal, bus: MyApp.Bus}`
after the Bus under a `:rest_for_one` supervisor. It subscribes to `"**"` and
retains recent signals in a private ordered ETS ring bounded by `:max_entries`
(default `1_000`), `:max_bytes` (default `8_388_608`), `:max_message_queue_len`
(default `64`), and `:max_watchers` (default `128`).

Inspect the journal destination's Bus receipt: a `:busy` journal missed that
send. Use the outbox pattern below when signals must survive missed admission
or restarts.

- `Journal.events_since(journal, cursor, "order.*", 50, correlation_id: id)`
  pages entries in journal receive order and returns `{:ok, [{cursor, signal}], scanned_through}`.
  Filter optionally by exact `:correlation_id` and `:causation_id`.
- `Journal.trace_chain(journal, signal_id, limit)` walks causation links
  backwards and returns `{:ok, ancestors_first, :root | :missing | :limit}`.
- Each cursor is `{epoch, seq}`. Start from `:origin` (detects eviction) or
  `:oldest` (explicitly accepts missing history). Eviction, an oversized entry
  that creates a gap, or a restart returns `{:error, :cursor_expired}`.

Run this consumer loop inside a supervised process (or an actor's owned
`{:spawn_process, ...}` started on `:started` and `:recovered`). Arming the
one-shot notice with `Journal.subscribe/3` *before* draining covers arrivals
during replay without gaps:

```elixir
defmodule MyApp.JournalConsumer do
  alias ExAgent.Coordination.Journal

  def run(journal, pattern, cursor, commit) when is_pid(journal) do
    monitor = Process.monitor(journal)
    try do
      watch(journal, monitor, pattern, cursor, commit)
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  defp watch(journal, monitor, pattern, cursor, commit) do
    with :ok <- Journal.subscribe(journal, pattern, self()),
         {:ok, last} <- drain(journal, pattern, cursor, commit) do
      receive do
        {:journal, ^journal, _hint} -> watch(journal, monitor, pattern, last, commit)
        {:DOWN, ^monitor, :process, ^journal, _} -> {:error, :journal_down}
      end
    end
  end

  defp drain(journal, pattern, cursor, commit) do
    with {:ok, entries, last} <- Journal.events_since(journal, cursor, pattern, 10),
         :ok <- if(last == cursor, do: :ok, else: commit.(cursor, entries, last)) do
      if length(entries) == 10, do: drain(journal, pattern, last, commit), else: {:ok, last}
    end
  end
end
```

A cursor ages with *all* Bus traffic, not just matched topics. Commit `last`
even for empty filtered pages (and consider arming the notice with `"**"` on a
busy Bus) so unrelated traffic does not expire an idle consumer. On
`:cursor_expired`, resynchronize from your durable source.

### Commit an outbox with the domain write

For history that survives Bus and VM restarts, commit CloudEvents into a
PostgreSQL outbox table in the same transaction as your domain write and Oban
job:

```sql
CREATE TABLE signal_outbox (
  position bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  event_id text UNIQUE NOT NULL,
  event jsonb NOT NULL,
  state text NOT NULL DEFAULT 'pending'
);
```

A transaction-scoped advisory lock serializes identity allocation through
commit so readers paging `WHERE position > $1 ORDER BY position LIMIT $2`
never skip an uncommitted lower position:

```elixir
defmodule MyApp.PublishOutbox do
  use Oban.Worker, queue: :signals, max_attempts: 1
  alias ExAgent.Coordination.{Bus, Signal}

  def enqueue(oban, signal, domain_write) do
    repo = Oban.config(oban).repo
    {:ok, event} = Signal.to_cloudevent(signal)
    repo.transact(fn ->
      repo.query!("SELECT pg_advisory_xact_lock(724611)")
      :ok = domain_write.(repo)
      repo.query!("INSERT INTO signal_outbox(event_id, event) VALUES ($1, $2)",
                  [signal.id, event])
      Oban.insert!(oban, new(%{"id" => signal.id}))
      {:ok, signal.id}
    end)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{conf: %{repo: repo}, args: %{"id" => id}}) do
    claim = """
    UPDATE signal_outbox SET state = 'sending'
     WHERE event_id = $1 AND state = 'pending' RETURNING event
    """
    case repo.query!(claim, [id]).rows do
      [] -> :ok
      [[event]] ->
        {:ok, signal} = Signal.from_cloudevent(event)
        result = Bus.publish(MyApp.Bus, signal)
        state = case result do
          {:ok, %{deliveries: [_ | _] = rows}} ->
            if Enum.all?(rows, &(&1.status == :accepted)), do: "sent", else: "review"
          _ -> "review"
        end
        repo.query!("UPDATE signal_outbox SET state = $2 WHERE event_id = $1", [id, state])
        :ok
    end
  end
end
```

A crash after commit still runs the pending Oban job once. A crash after the
`sending` claim leaves the row in `sending` (or `review` on partial Bus
acceptance) — reconcile by source and event ID before publishing again.

## Exchange CloudEvents

`Signal.to_cloudevent/2` encodes a signal as a string-keyed CloudEvents 1.0
map; `Signal.from_cloudevent/2` reads a map or JSON binary for `1.0` and
`1.0.<digits>` (including `1.0.2` from external producers):

```elixir
alias ExAgent.Coordination.Signal
paid = Signal.new!("order.paid", %{"amount" => 17}, source: "/billing",
  metadata: %{"tenantid" => "shop"})
{:ok, event} = Signal.to_cloudevent(paid)
{:ok, ^paid} = Signal.from_cloudevent(Jason.encode!(event))
```

Encoding and decoding rules:

- Set a URI-reference `:source`, UTC `:time`, and JSON-representable `:data`
  with string object keys.
- Incoming events require an ID, valid routable type, source, and explicit
  timestamp (at most 6 fractional digits). Absent `data` decodes as `nil`.
  Binary data, schema URIs, and non-`application/json` content types return
  `:unsupported_content`. Duplicate JSON keys are rejected.
- `:max_bytes` defaults to `1 MiB` and is checked *before* JSON decoding on raw
  binaries (returns `{:error, :too_large}`).
- `correlationid` and `causationid` map to the causal fields. Scalar lowercase
  alphanumeric metadata entries become top-level CloudEvents attributes; complex
  or colliding string-keyed JSON metadata travels in `exagentmetadata`; native
  `metadata[:traceparent]` travels in `traceparent` + `exagentnativetrace: true`.
  Other atom keys, structs, or runtime terms return `:unrepresentable`.

### Forward a Bus subscription to Phoenix PubSub or Logger

Supervise a lightweight PID forwarder after the Bus (prefer `:rest_for_one` so
restarts re-subscribe):

```elixir
defmodule MyApp.SignalForwarder do
  use GenServer
  alias ExAgent.Coordination.Bus

  def start_link(arg), do: GenServer.start_link(__MODULE__, arg)

  def init({bus, forward}) do
    {:ok, _id} = Bus.subscribe(bus, "order.**", pid: self(), max_message_queue_len: 64)
    {:ok, forward}
  end

  def handle_info({:signal, signal}, forward) do
    forward.(signal)
    {:noreply, forward}
  end
end
```

Forward to Phoenix PubSub:

```elixir
forward = fn signal -> Phoenix.PubSub.broadcast(pubsub, "orders", {:signal, signal}) end
Supervisor.child_spec({MyApp.SignalForwarder, {bus, forward}}, id: :order_pubsub)
```

Or log safely with bounded type and a SHA-256 ID digest (never raw payloads):

```elixir
require Logger
forward = fn signal ->
  type = binary_part(signal.type, 0, min(byte_size(signal.type), 64))
  digest = :crypto.hash(:sha256, signal.id) |> Base.encode16(case: :lower)
  Logger.info("Domain signal received", signal_type: type, signal_id_sha256: digest)
end
Supervisor.child_spec({MyApp.SignalForwarder, {bus, forward}}, id: :order_log)
```

### Deliver a webhook from a job

`ExAgent.Coordination.Webhook.deliver/3` sends **one** HTTP/1 POST per call
under one finite `:timeout` (default `5_000` ms) with no automatic retries and
no redirects:

- `2xx` returns `{:ok, %{id: signal.id, http_status: status}}`.
- `3xx–5xx` returns `{:error, {:http_status, status}}`.
- Pre-upload failures return `{:error, {:not_sent, reason}}`.
- Transport or deadline failures after upload may have started return
  `{:error, :unconfirmed}` — reconcile against the receiver by `signal.id`
  (`ce-id` in `:binary` mode) before scheduling another attempt.
- Default `mode: :binary` sends `ce-*` headers + JSON data body;
  `mode: :structured` sends `application/cloudevents+json`. Pass `:secret` for
  HMAC-SHA256 signing and `:authorization` for the HTTP `Authorization` header.

Wrap delivery in a helper that maps `:unconfirmed` to `:unknown`:

```elixir
defmodule MyApp.WebhookJob do
  alias ExAgent.Coordination.Webhook

  def send_signal(signal, url, opts) do
    case Webhook.deliver(signal, url, opts) do
      {:ok, receipt} -> {:ok, %{"id" => receipt.id, "http_status" => receipt.http_status}}
      {:error, :unconfirmed} -> {:unknown, :webhook_unconfirmed}
      {:error, reason} -> {:error, reason}
    end
  end
end
```

In an actor handler, run it as a `{:job, ...}` directive (configure `Jobs` with
`:max_queued` for webhook bursts):

```elixir
{:job, {:webhook, signal.id}, "webhook",
 fn -> MyApp.WebhookJob.send_signal(signal, url, opts) end, []}
```

For restart-safe delivery with C7 uncertainty tracking, resolve a durable tool
in your `ExAgent.Jobs.Durable` worker:

```elixir
alias ExAgent.{Jobs.Durable, Tool}
alias ExAgent.Coordination.Signal
tool = Tool.new(name: "deliver_webhook", takes_ctx: false, effect: :write,
  parameters_json_schema: %{"type" => "object", "required" => ["event"],
    "properties" => %{"event" => %{"type" => "string"}}},
  call: fn %{"event" => bytes} ->
    with {:ok, signal} <- Signal.from_cloudevent(bytes),
      do: MyApp.WebhookJob.send_signal(signal, url, opts)
  end)
Durable.tool(ref, tool, %{"id" => "webhook-policy", "version" => "1"})
```

See [Continuation jobs](recipes/continuation-jobs.md) for durable worker setup
and recovery.

### Verify an incoming structured webhook

When `:secret` is set, `Webhook.deliver/3` adds `x-exagent-timestamp` (Unix
seconds) and `x-exagent-signature` (lowercase hex HMAC-SHA256). The signed
canonical bytes are:

```text
exagent-webhook-v1\n
<timestamp>\n
<sorted lowercase ce-* and content-type headers as name:value\n>
\n
<exact raw body bytes>
```

`Webhook.verify/3` (or `Webhook.verify/4` with `:now` or `:tolerance`, default
`300` seconds) uses constant-time comparison and rejects repeated signed
headers. Mount this Plug
*before* a body parser and deduplicate authenticated events by ID in your
`accept` callback:

```elixir
defmodule MyApp.IncomingWebhook do
  import Plug.Conn
  alias ExAgent.Coordination.{Signal, Webhook}
  def init(opts), do: opts

  def call(conn, opts) do
    case read_body(conn, length: 1_048_576) do
      {:ok, bytes, conn} ->
        with :ok <- Webhook.verify(conn, bytes, opts[:secret]),
             ["application/cloudevents+json"] <- get_req_header(conn, "content-type"),
             {:ok, signal} <- Signal.from_cloudevent(bytes),
             :ok <- opts[:accept].(signal) do
          send_resp(conn, 202, "")
        else
          {:error, :invalid_signature} -> send_resp(conn, 401, "")
          {:error, :unavailable} -> send_resp(conn, 503, "")
          _ -> send_resp(conn, 400, "")
        end
      {:more, _, conn} -> send_resp(conn, 413, "")
      {:error, _} -> send_resp(conn, 400, "")
    end
  end
end
```

## Common mistakes to avoid

- **Ignoring Bus receipts for the Journal:** a `:busy` Journal missed the
  signal even when other subscribers returned `:accepted`. Use an outbox if
  guaranteed delivery matters.
- **Calling `Webhook.deliver/3` directly in a Bus subscriber:** Bus shares one
  deadline across all destinations; offload HTTP delivery to a `{:job, ...}` or
  `Jobs.Durable` worker.
- **Retrying `:unconfirmed` blindly:** `:unconfirmed` means the bytes may have
  reached the peer. Reconcile by `signal.id` first.
- **Using atom keys in CloudEvent data:** convert domain maps to string-keyed
  JSON before calling `Signal.to_cloudevent/2`.

## Where to go next

- **Keyed actors, checkpoints, Calendar and Topology:** [Keyed actors and teams](actors.md)
- **Delegation, handoffs, Sessions and durable workflows:** [Coordination](coordination.md)
- **Actor patterns & Oban Cron:** [Actor recipes](recipes/coordination-actors.md)

API: `ExAgent.Coordination.Signal`, `ExAgent.Coordination.Router`,
`ExAgent.Coordination.Bus`, `ExAgent.Coordination.Journal`,
`ExAgent.Coordination.Webhook`.
