# Actor recipes

**Candidate APIs.** These recipes combine `ExAgent.Coordination.Actors`,
`Actors.Topology`, `Coordination.Bus`, `ExAgent.Jobs` and `ExAgent.RateLimiter`
for common needs. None adds an engine: a team, a state machine, a pool or a
calendar job stays ordinary host code that you can read and test. Each recipe
has a test in the ExAgent repository under
`test/exagent/coordination_recipes_*_test.exs`.

| Need | Recipe |
|---|---|
| Test a handler without processes; start a new actor | [Test and generate actors](#test-and-generate-actors) |
| Many actors call a model at once | [Burst model work](#burst-model-work-from-many-actors) |
| A team inside a team, kept after a restart | [Subteams and a guardian](#compose-subteams-and-keep-the-intent-in-a-guardian) |
| One runtime, several customers | [Tenants](#isolate-tenants) |
| States and transitions | [A table state machine](#write-a-state-machine-as-a-table) |
| Effects the runtime does not know | [Host effects](#ask-the-host-for-effects) |
| A tool call changes what the model may do next | [State from tool returns](#derive-state-from-confirmed-tool-returns) |
| Reuse handler logic across actors | [Parts](#compose-an-actor-from-parts) |
| Browsers, sessions and other expensive handles | [Pools](#pool-expensive-resources) |
| Calendar work that survives deploys | [Durable calendar work](#durable-calendar-work-with-oban) |

## Test and generate actors

`ExAgent.Coordination.Testing.run_handler/3` folds a callback's
`handle_signal/3` over a list of signals. It returns the final data and every
directive in order, and starts no process. A keyword list works as the signal
list. The fold stops after the first batch that contains `{:stop, reason}`.

```elixir
import ExAgent.Coordination.Testing

{data, directives} = run_handler(FeedActor, FeedActor.init(:input), started: nil, ping: 1)
```

Directives are data, so assert on them directly. Run the callback under a real
runtime only to test what the runtime does: timers, jobs, checkpoints and
restarts. For Bus subscribers, `assert_signal/3` waits for a
`{:signal, %Coordination.Signal{}}` message like `assert_receive/3`. A string
pattern matches the signal type, and the macro returns the signal. Import
`ExUnit.Assertions` (`use ExUnit.Case` does) before you use it.

```elixir
import ExUnit.Assertions
import ExAgent.Coordination.Testing
alias ExAgent.Coordination.{Bus, Signal}

{:ok, _} = Bus.subscribe(bus, "order.**", pid: self())
signal = assert_signal "order.paid"
assert_signal %Signal{type: "order.shipped", data: %{"id" => ^id}}, 500
```

The module compiles in every environment because dependencies compile in
`:prod`; `run_handler/3` uses nothing from ExUnit.

`mix exagent.gen.actor MyApp.Orders.OrderActor` writes
`lib/my_app/orders/order_actor.ex` and `test/my_app/orders/order_actor_test.exs`.
The actor arms a heartbeat on `:started` and on every `:recovered`, and stops
after three `:directive_failed` signals. Its test uses `run_handler/3` and
passes as generated. The task never overwrites a file: when either path
exists it writes nothing and names the existing paths.

## Burst model work from many actors

Each actor that calls a model returns a `{:job, ...}` directive, so the actor
stays responsive while the run waits. Two limits apply, and they behave
differently:

- **`ExAgent.Jobs` limits whole jobs.** `:max_running` caps concurrent work.
  `:max_queued` adds FIFO waiting slots (default `0`). When both are full,
  the actor receives `:directive_failed` with `%{target: {:job, tag}, reason: :busy}`.
- **`ExAgent.RateLimiter` `concurrency:` queues.** Each run waits in a FIFO
  queue on this node (at most `:max_queue` waiters per key, 1,024 by
  default) until a permit is free or its deadline passes.

Size `:max_running` for the whole burst and let the limiter decide how many
model calls run:

```elixir
alias ExAgent.Coordination.Actors

children = [
  {ExAgent.Jobs, name: MyApp.Jobs, max_running: 64},
  {ExAgent.RateLimiter, name: MyApp.ModelQuota, limits: %{"anthropic" => [concurrency: 4]}},
  {ExAgent.Coordination.Actors, %Actors{registry: MyApp.Registry, supervisor: MyApp.Actors, jobs: MyApp.Jobs}}
]

agent = ExAgent.new(model: model, rate_limiter: MyApp.ModelQuota)
```

Then dispatch each model call from a `{:job, ...}` directive inside your actor:

```elixir
defmodule AskActor do
  @behaviour ExAgent.Coordination.Actor

  @impl true
  def init(agent), do: %{agent: agent, answer: nil}

  @impl true
  def handle_signal(:ask, question, data) do
    # Return the text: a job keeps a bounded result, not the whole Result.
    ask = fn -> with {:ok, result} <- ExAgent.run(data.agent, question), do: {:ok, result.output} end
    {data, [{:job, :answer, "answer", ask, []}]}
  end

  def handle_signal(:job_finished, %{tag: :answer, job: job}, data), do: {%{data | answer: job.result}, []}

  def handle_signal(:directive_failed, %{target: {:job, :answer}, reason: :busy}, data),
    do: {data, [{:schedule, :retry, 1_000, {:retry_ask, nil}}]}

  def handle_signal(_type, _payload, data), do: {data, []}
end
```

With 16 actors, `max_running: 16` and `concurrency: 4`, every question is
answered and at most four model calls run at once. With `max_running: 4` and
no limiter, twelve actors receive `:busy` instead.

For non-model work such as webhook deliveries, configure
`{ExAgent.Jobs, name: MyApp.Jobs, max_running: 8, max_queued: 56}`.
The first eight jobs can run and the next 56 wait in admission order.
The job timeout covers both phases. Each store has its own queue on its
node. Choose `ExAgent.Jobs.Durable` with Oban for a persistent queue
with workers on multiple replicas.

**Several replicas.** A limiter with `shared: [adapter: ...]` coordinates the
cap across replicas, but it does not queue: a call beyond the cap fails at
once with `{:rate_limited, key, wait_ms}`. Handle that refusal in the actor,
for example with a `{:schedule, tag, wait_ms, signal}` retry, or keep a local
limiter in front of the shared one.

## Compose subteams and keep the intent in a guardian

`Actors.Topology` has no team-of-teams node. A subteam is a function that
returns nodes. Give it a prefix for names and keys, and let its head node own
the members, so the parent team adopts one actor per subteam:

```elixir
defmodule Billing do
  def nodes(owner: owner, prefix: prefix, members: members) do
    head = [name: prefix, key: {prefix, :head}, callback: BillingHead, input: prefix, owner: owner]

    members =
      for member <- members,
          do: [name: :"#{prefix}_#{member}", key: {prefix, member}, callback: Worker, input: member, owner: prefix]

    [head | members]
  end
end

nodes = [[name: :account, callback: AccountActor, input: account_id]] ++
  Billing.nodes(owner: :account, prefix: :billing, members: [:ledger, :invoices])
```

The applied revision lives in the runtime's memory and is lost on a restart.
A guardian actor keeps the desired `{revision, nodes}` in its own data, which
is checkpointed, and reconciles from a job:

```elixir
defmodule TeamGuardian do
  @behaviour ExAgent.Coordination.Actor
  alias ExAgent.Coordination.Actors
  alias ExAgent.Coordination.Actors.Topology

  # Keep only portable data: runtime names, not the runtime struct.
  def init(%{runtime: runtime, root: root}),
    do: %{runtime: {runtime.registry, runtime.supervisor, runtime.partition}, root: root, desired: nil, applied: nil}

  def handle_signal(:apply, {revision, nodes}, data) do
    data = %{data | desired: {revision, nodes}}
    {data, [reconcile(data)]}
  end

  # After a restart, apply the saved intent again.
  def handle_signal(:recovered, %{from: :checkpoint}, %{desired: {_, _}} = data), do: {data, [reconcile(data)]}
  def handle_signal(:job_finished, %{tag: {:reconcile, revision}}, data), do: {%{data | applied: revision}, []}
  def handle_signal(_type, _payload, data), do: {data, []}

  defp reconcile(%{desired: {revision, nodes}, applied: applied, root: root} = data) do
    {registry, supervisor, partition} = data.runtime
    runtime = %Actors{registry: registry, supervisor: supervisor, partition: partition}

    work = fn ->
      team = Topology.new!(nodes, revision: revision)

      case Topology.reconcile(runtime, root, team, expected_revision: applied) do
        # Only a restarted runtime has forgotten every revision.
        {:error, {:conflict, %{applied: nil}}} -> Topology.reconcile(runtime, root, team, expected_revision: nil)
        result -> result
      end
      |> case do
        {:ok, _report} -> {:ok, "converged"}
        {:error, _} -> {:error, "not converged"}
      end
    end

    {:job, {:reconcile, revision}, "reconcile team", work, []}
  end
end
```

Start the guardian with `restart: :transient` and a runtime
`:checkpoint_store`. An orderly shutdown checkpoints it. After the restart,
`Actors.get_or_start/5` restores it, `:recovered` reconciles, and
the team returns at the saved revision. A new revision adds and removes
nodes live, and a stale writer still gets `{:error, {:conflict, ...}}`
before any start or stop. Reconcile telemetry
(`[:exagent, :actor, :topology, :reconcile]`) reports each attempt with its
outcome.

## Isolate tenants

`Actors.partition(runtime, tenant)` addresses the same running runtime under
another namespace. IDs, checkpoints, `Actors.list/2` and `Actors.count/1` are
per partition, so two tenants can run the same team with the same IDs.

```elixir
alias ExAgent.Coordination.Actors

acme = Actors.partition(runtime, {:tenant, "acme"})
{:ok, _} = Actors.get_or_start(acme, :guardian, TeamGuardian, %{runtime: acme, root: "account"}, restart: :transient)
```

For per-tenant model quota, start one limiter per tenant under a Registry name
and give each tenant's agent its own name. One tenant's queue then never delays
another tenant's calls:

```elixir
{ExAgent.RateLimiter, name: {:via, Registry, {MyApp.Quotas, tenant}}, limits: %{"anthropic" => [concurrency: 2]}}

ExAgent.new(model: model, rate_limiter: {:via, Registry, {MyApp.Quotas, tenant}})
```

A cap on actors per tenant is host code: check `Actors.count(scoped)` before
`get_or_start/5`. Concurrent activations can both pass the check, so treat it
as a soft cap or serialize activations per tenant.

## Write a state machine as a table

ExAgent has no state machine engine. Keep the phase in the data and the
transitions in a map, and let `handle_signal/3` look them up:

```elixir
defmodule OrderActor do
  @behaviour ExAgent.Coordination.Actor

  @transitions %{
    {:pending, :pay} => :paid,
    {:pending, :cancel} => :cancelled,
    {:pending, :expire} => :cancelled,
    {:paid, :ship} => :shipped,
    {:paid, :cancel} => :refunding,
    {:refunding, :refunded} => :cancelled
  }
  @events @transitions |> Map.keys() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

  def init(%{id: id, customer: customer, bus: bus}),
    do: %{id: id, customer: customer, bus: bus, phase: :pending, expires_at: nil, receipt: nil, rejected: 0}

  def handle_signal(:started, nil, data) do
    data = %{data | expires_at: System.system_time(:millisecond) + 86_400_000}
    {data, [{:cron, :reminder, "0 9 * * *", "Etc/UTC", {:remind, nil}} | arm(data)]}
  end

  # Recovery re-arms volatile timers and repeats no entry effect.
  def handle_signal(:recovered, _from, data), do: {data, arm(data)}
  def handle_signal(:job_finished, %{tag: :receipt, job: job}, data), do: {%{data | receipt: job.result}, []}

  def handle_signal(event, _payload, data) when event in @events do
    case @transitions[{data.phase, event}] do
      nil -> {%{data | rejected: data.rejected + 1}, []}
      next -> {%{data | phase: next}, enter(next, data)}
    end
  end

  def handle_signal(_type, _payload, data), do: {data, []}

  # One-shot and interval timers are not checkpointed. Keep absolute
  # deadlines in the data so a restart does not extend them.
  defp arm(%{phase: :pending, expires_at: at}),
    do: [{:schedule, :expire, max(at - System.system_time(:millisecond), 0), {:expire, nil}}]

  defp arm(%{phase: :paid}), do: [{:repeat, :nudge, 3_600_000, {:nudge, nil}}]
  defp arm(_data), do: []
end
```

Entry effects (`enter/2`, next recipe) run on the transition that enters a
phase. `:recovered` only re-arms what the checkpoint omits. Cron entries are
checkpointed and restored by the runtime. Test the table with `run_handler/3`
over every `{phase, event}` pair. Test the process for what the runtime adds:

- `Actors.hibernate/2` saves the phase and the cron entry;
- `get_or_start/5` restores them and `:recovered` re-arms the timers;
- after a `:kill`, a transient root restarts from its last checkpoint without
  repeating the effects of a transition already taken.

The checkpoint is written on hibernate, idle and shutdown, not on each
transition. A crash returns to the last checkpoint. When a transition must
survive a crash, write it in the same step as its effect, for example in a
job against your own table, and treat the checkpoint as a cache.

## Ask the host for effects

Directives form a closed set: a handler cannot add its own. To ask the host
for an effect, return one of three directives:

- `{:job, tag, name, fun, opts}` runs host code in `ExAgent.Jobs`, such as an
  HTTP call, a database write or a model run. The result returns as
  `:job_finished` or `:job_failed` with the same tag.
- `{:send, id, {type, payload}}` delivers a signal to another actor of the
  same partition through its bounded ingress.
- `{:publish, tag, bus, signal}` publishes to a `Coordination.Bus` without
  blocking the handler. Subscribers can be host processes, actors or
  forwarders to Phoenix PubSub.

```elixir
defp enter(:paid, data),
  do: [{:cancel_timer, :expire}, {:cancel_timer, :reminder}, draft_receipt(data), publish(data, "order.paid")] ++
        arm(%{data | phase: :paid})

defp enter(:shipped, data),
  do: [{:cancel_timer, :nudge}, {:send, {:customer, data.customer}, {:order_shipped, data.id}}, publish(data, "order.shipped")]

defp publish(data, type), do: {:publish, type, data.bus, Signal.new!(type, %{"order" => data.id})}
```

Each refusal arrives as `:directive_failed` with the directive's target.
Directives count toward `:max_directives_per_signal`. The effect inside a job
is host code, so make it idempotent when a retry can repeat it.

## Derive state from confirmed tool returns

There is no public run state that tools write. Derive the state from the
history: a `%Message.Part.ToolReturn{status: :succeeded}` confirms the effect
of its call. Read the arguments from the matching `ToolCall`, so withheld or
omitted content does not matter. Then narrow the next request with a
capability:

```elixir
defmodule Cart do
  alias ExAgent.Message.Part

  def from_messages(messages) do
    parts = Enum.flat_map(messages, & &1.parts)
    calls = for %Part.ToolCall{tool_name: "add_item", tool_call_id: id, args: args} <- parts, into: %{}, do: {id, args["sku"]}

    for %Part.ToolReturn{tool_name: "add_item", status: :succeeded, tool_call_id: id} <- parts,
        Map.has_key?(calls, id),
        do: calls[id]
  end
end

defmodule CheckoutGate do
  use ExAgent.Capability
  defstruct []

  @impl true
  def before_model_request(_cap, request, _ctx) do
    case Cart.from_messages(request.history) do
      [] -> {:ok, %{request | tools: Enum.reject(request.tools, &(&1.name == "checkout"))}}
      _items -> {:ok, request}
    end
  end
end
```

A failed, denied or uncertain call adds nothing. Because the state lives in
the history, a later run with `message_history:` starts from it. Each request
starts from the whole tool inventory, so the gate decides again on every
request.

## Compose an actor from parts

Reuse handler logic by delegation. A part is a plain module with `init/1` for
its slice of the data and `handle_signal/3` returning `:skip` or
`{slice, directives}`. The actor calls its parts in a fixed order and then
runs its own logic:

```elixir
defmodule SessionActor do
  @behaviour ExAgent.Coordination.Actor
  @parts [heartbeat: HeartbeatPart, errors: ErrorBudgetPart]

  def init(input), do: %{parts: Map.new(@parts, fn {key, part} -> {key, part.init(input)} end), notes: []}

  def handle_signal(type, payload, data) do
    {data, directives} = Enum.reduce(@parts, {data, []}, &delegate(&1, &2, type, payload))
    {data, own} = handle(type, payload, data)
    {data, directives ++ own}
  end

  defp delegate({key, part}, {data, acc}, type, payload) do
    case part.handle_signal(type, payload, data.parts[key]) do
      :skip -> {data, acc}
      {slice, directives} -> {put_in(data.parts[key], slice), acc ++ directives}
    end
  end

  defp handle(:note, text, data), do: {%{data | notes: [text | data.notes]}, []}
  defp handle(_type, _payload, data), do: {data, []}
end
```

Every part sees `:started` and `:recovered`, so each re-arms its own timers.
Prefix each part's timer and job tags with its name, for example
`{:heartbeat, :tick}`, so two parts never replace each other's timers. Test
each part and the composed actor with `run_handler/3`.

## Pool expensive resources

Actors are keyed, not lent. A caller cannot borrow an actor exclusively: the
actor may still hold signals from the previous caller in its ingress, or jobs
in flight, and its data stays visible to the next caller. Choose by need:

- **Exclusive use with a reset** (a browser page, a protocol session): use a
  host pool such as `NimblePool` or `:poolboy`. The pool lends one worker at a
  time and can reset it on checkin.

  ```elixir
  def handle_checkin(_client_state, _from, _worker, pool_state), do: {:ok, %{page: nil}, pool_state}

  NimblePool.checkout!(MyApp.Browsers, :checkout, fn _from, worker -> {visit(worker, url), worker} end)
  ```

- **Shared, serialized use with affinity**: start N actors `{pool, i}` and
  route each key to one of them. Work on one actor is serial, and the same
  key always lands on the same actor.

  ```elixir
  alias ExAgent.Coordination.Actors

  slot = {:browser, :erlang.phash2(key, 4)}
  {:ok, _} = Actors.get_or_start(runtime, slot, BrowserActor, slot)
  Actors.call(runtime, slot, :visit, url)
  ```

  The next caller on a slot sees what the previous one left. Reset the state
  in the handler when that matters.

## Durable calendar work with Oban

Actor `:cron` timers live in the actor and its checkpoint. For work that must
run while no actor is awake, or after a deploy, use Oban:

- For fixed schedules in one time zone, use `Oban.Plugins.Cron` with its
  `:crontab` and `:timezone` options.
- For a schedule per tenant or entity, each in its own time zone, let the job
  insert its successor with `Actors.Calendar.next_fire/3`:

```elixir
defmodule DigestWorker do
  use Oban.Worker,
    queue: :digests,
    unique: [period: :infinity, keys: [:tenant, :fire_at], states: :incomplete]

  alias ExAgent.Coordination.Actors.Calendar

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"fire_at" => fire_at} = args}) do
    # Do the work idempotently per {tenant, fire_at}, then schedule the next fire.
    with {:ok, fired, _offset} <- DateTime.from_iso8601(fire_at) do
      calendar = Calendar.new(fold: :first, clock: fn -> Enum.max([DateTime.utc_now(), fired], DateTime) end)

      case args |> next(calendar) |> Oban.insert() do
        {:ok, %Oban.Job{conflict?: true, args: %{"fire_at" => ^fire_at}}} ->
          {:error, :successor_conflicts_with_current_fire}

        {:ok, _successor} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def next(%{"cron" => cron, "zone" => zone} = args, calendar) do
    {:ok, fire} = Calendar.next_fire(calendar, cron, zone)
    new(Map.put(args, "fire_at", DateTime.to_iso8601(fire)), scheduled_at: fire)
  end
end

%{"tenant" => "acme", "cron" => "30 2 * * *", "zone" => "Europe/Madrid"}
|> DigestWorker.next(ExAgent.Coordination.Actors.Calendar.new(fold: :first))
|> Oban.insert()
```

Start the calendar at the later of the wall clock and this job's `fire_at`.
An early execution schedules a strictly later fire, and a late execution skips
missed fires. A uniqueness conflict with an already scheduled successor is
safe on retry. A conflict with the current fire leaves the chain without a
successor, so the worker returns an error for Oban to retry. Daylight saving follows
`Actors.Calendar`: a wall time that does not exist fires at the transition,
and `:fold` picks the occurrence of a repeated one. If the work writes to your
database, insert the next job in the same transaction.
