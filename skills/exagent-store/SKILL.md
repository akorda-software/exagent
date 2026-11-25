---
name: exagent-store
description: >
  Use this skill when the user wants durable/resumable agents or sessions with the
  `exagent` Hex package (Layer 2): enabling snapshots via `store:` on
  `ExAgent.AgentSupervisor.start_agent/1` or `ExAgent.Session`, using the default
  in-process `ExAgent.Store.ETS`, wiring durable `ExAgent.Store.Postgres`
  (`migrate/1`, `{ExAgent.Store.Postgres, MyApp.Repo}`), checkpoint/rehydrate after
  crash, or implementing a custom `ExAgent.Store` behaviour. Triggers: durable
  agent, persist agent, snapshots, resume after crash, ExAgent.Store, Store.ETS,
  Store.Postgres, exagent_snapshots, checkpoint rehydrate, serializar agente.
---

# exagent-store — snapshots & resume (Layer 2)

Point an `ExAgent.Server` (or `ExAgent.Session`) at a **store** and it
**checkpoints after every run and rehydrates on restart**, surviving crashes.
The store is a pluggable behaviour; exAgent ships `ETS` (in-process) and
`Postgres` (durable, multi-node). exAgent **never owns a database** — the host
app does.

## Prerequisites

- Use the dependency in [Install ExAgent](../../docs/guides/getting-started.md#install-exagent).
- For Postgres durability, the **host app** adds (exAgent does not): `{:ecto_sql, "~> 3.0"}`,
  `{:postgrex, "~> 0.19"}`, and owns the `Ecto.Repo` + connection pool.

## Workflow

### 1. In-process snapshots with ETS for development and tests

```elixir
ExAgent.AgentSupervisor.start_agent(
  agent: agent_template,
  agent_id: "dm",
  store: :ets          # → {ExAgent.Store.ETS, ExAgent.Store.ETS}
)
```

Survives the agent process crashing (rehydrates from the ETS table, which lives in
exAgent's supervision tree). Does **not** survive a full node restart.

### 2. Durable snapshots (Postgres)

```elixir
# 1) Run once in a locked Ecto migration or a single release task.
:ok = ExAgent.Store.Postgres.migrate(MyApp.Repo)

# 2) point the server at the store
ExAgent.AgentSupervisor.start_agent(
  agent: agent_template,
  agent_id: "dm",
  store: {ExAgent.Store.Postgres, MyApp.Repo}
)
```

Default table is `exagent_snapshots`. Override it:

```elixir
store: {ExAgent.Store.Postgres, {MyApp.Repo, table: "my_snapshots"}}
```

Now history/usage/metadata survive node restarts and are visible across nodes.

### 3. Works for sessions too

`ExAgent.Session.start_link/1` takes the same `store:` option — it checkpoints
`shared_state` + turn position and rehydrates coordination state on restart (the
live participant `ref`s come from `:participants` on restart).

## How rehydrate works

The persisted `ExAgent.Server.Snapshot` carries **only serializable state**
(history + usage + metadata). On restart:
- ExAgent loads the snapshot for the same namespace and `agent_id`.
- The **live model + tools come from the `agent:` template** you pass to
  `start_agent/1`, never from the snapshot.

So the "template" (model config, tools, instructions) is supplied fresh by your
app on every start; the conversation memory is restored from the store.

## `store:` accepted forms

| form | resolves to |
|---|---|
| `nil` / omitted | `nil` — no persistence (one-shot friendly, the default) |
| `:ets` | `{ExAgent.Store.ETS, ExAgent.Store.ETS}` |
| `mod` (atom) | `{mod, []}` |
| `{mod, config}` | as-is (e.g. `{ExAgent.Store.Postgres, MyApp.Repo}`) |

## Implementing a custom store

Implement `ExAgent.Store` and pass `store: {MyStore, config}`. These two
callbacks illustrate how a Redis adapter translates Redix replies. Store the
ID supplied to each callback exactly as received, including any namespace encoding.

```elixir
alias ExAgent.Server.Snapshot

@impl true
def save_agent_snapshot(conn, %Snapshot{} = snapshot) do
  case Redix.command(conn, ["SET", "agent:" <> snapshot.agent_id, Snapshot.serialize(snapshot)]) do
    {:ok, "OK"} -> :ok
    {:error, reason} -> {:error, reason}
  end
end

@impl true
def load_agent_snapshot(conn, agent_id) do
  case Redix.command(conn, ["GET", "agent:" <> agent_id]) do
    {:ok, nil} -> {:error, :not_found}
    {:ok, json} -> Snapshot.deserialize(json)
    {:error, reason} -> {:error, reason}
  end
end
```

Complete the adapter with `list_agent_snapshots/1` and `delete_agent_snapshot/2`
against the same stored snapshots. Return `{:ok, snapshots}` after verifying each
snapshot against its physical key. Return `{:error, reason}` on query or decoding
failure. Only a successful empty inventory returns `{:ok, []}`.
Implement the optional session callbacks if
the adapter will store sessions. The installed package includes a complete
example at `deps/exagent/lib/exagent/store/ets.ex`. [Store behaviour](../../lib/exagent/store.ex)

## Gotchas — the portability rule (important)

- Round-trip snapshots through `Snapshot.serialize/1` and `Snapshot.deserialize/1`.
  Use JSON-portable data in metadata. Strings are stored verbatim, so remove
  secrets before they enter the snapshot.
- The live **model and tools are NOT persisted** — they come from the `agent:`
  template on restart. A stateful model (e.g. `%ExAgent.Models.Test{script: ...}`)
  does not resume mid-script from a snapshot; the template's script starts fresh.
- `Store.ETS` lives **in-process** — it survives an agent GenServer crash but **not**
  a BEAM VM restart. Use `Store.Postgres` for real durability.
- exAgent issues **parameterized SQL against one table only** and never touches your
  repo's migrations — call `Store.Postgres.migrate(MyApp.Repo)` yourself (once).
- An unconfirmed save returns `{:error, %ExAgent.CheckpointError{}}` and blocks
  further mutations. Keep the owner alive and retry storage with `Server.checkpoint/1`
  or `Session.checkpoint/1`. This saves the current state without repeating the
  model call or tool effect. [Failed saves](../../docs/guides/durability-and-approvals.md#handle-a-failed-save)
- A snapshot restores the conversation. To resume an execution awaiting approval,
  use a persisted continuation. [Durability and approvals](../../docs/guides/durability-and-approvals.md)

## Validation

- ETS round-trip: start an agent with `store: :ets`, `chat/3` once, stop it
  (`AgentSupervisor.stop_agent/1`), restart with the same `agent_id` + `store: :ets`,
  then `Server.history/1` — the prior turn should be present.
- For PostgreSQL, use `Store.load_agent_snapshot/2` with the same scoped store
  and logical ID as the Server.
- For tests requiring Postgres, set `EXAGENT_PG_HOST`/`EXAGENT_PG_PORT` and tag the
  test `:postgres` (auto-skipped without a DB).

## Troubleshooting

- If restored history is empty, check the store, namespace and agent ID against
  the owner that confirmed the checkpoint.
- `(Postgrex.Error) relation "exagent_snapshots" does not exist` → you skipped
  `Store.Postgres.migrate(MyApp.Repo)`.
- If serialization fails, check metadata for pids, references or functions.
- If a custom backend needs a connection, pass `{MyStore, conn}`. A bare
  backend module receives `[]` as its config.
