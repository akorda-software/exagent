---
name: exagent-store
description: >
  Use this skill to persist ExAgent 3.0 conversation or Session snapshots,
  configure Store.ETS or Store.Postgres, apply an ExAgent migration, or
  upgrade persisted approvals from ExAgent 2.3, or recover a paused
  execution and an unconfirmed save across restarts.
---

# Persist conversations and recover executions

From the ExAgent dependency root, read `docs/guides/durability-and-approvals.md`.
Decide what needs to survive. A snapshot restores conversation history, usage
and metadata. A persisted continuation records a run's pause, claims and
effects so it can safely resume. For a tool awaiting approval use the
continuation setup in `exagent-server`.

## Set up the Store

For offline tests set `store: :ets` on the supervised `ExAgent.Server` or
`ExAgent.Session`. Use a unique namespace and ID for each test. Restart the
owner with its original IDs and a trusted definition. ETS survives an owner
restart inside a running VM.

For VM restart durability use the host's PostgreSQL Repo with
`store: {ExAgent.Store.Postgres, MyApp.Repo}`. Add Ecto SQL and Postgrex to the
host. Generate or write a host Ecto migration that pins
`ExAgent.Migration.up/1` and `ExAgent.Migration.down/1` to explicit versions.
Read **Upgrade PostgreSQL and roll out a Store format level** in
`docs/guides/migration.md` for the upgrade from 2.x and the
version 1 run-header backfill. Keep the trusted definition and policy/model
bindings available to the resume worker.

## Decide a persisted approval after upgrading from 2.3

With the host's authorized scoped Store, use `Continuation.pending/2` to
load the approval request. Pass that request unchanged to
`Continuation.decide/4` with the actor and authorizer. This example assumes
one pending item.

```elixir
alias ExAgent.Continuation
alias ExAgent.Continuation.ApprovalRequest

{:ok, [%ApprovalRequest{} = request]} = Continuation.pending(store, id)
Continuation.decide(store, request, :approve, actor: actor, authorize: authorize)
```

Use the same request form for `:deny`. The run ID form supports
`:cancel` and `:expire`. See
`docs/guides/migration.md#approvals-and-continuation-administration`
for the authorizer and decision receipt changes.

## Recover from a lost acknowledgement

Keep the live owner when it reports a dirty checkpoint. Retry the checkpoint
through `ExAgent.Server.checkpoint/1` or `ExAgent.Session.checkpoint/1`. This
saves the current state without re-running the tool or model. Read authorized
continuation status before resuming a run. Reconcile an external operation
whose effect is uncertain.

To write a custom Store, use the public snapshot codecs. Store the exact
physical keys passed to the callbacks and use the documented Store contract
tests. Return `{:ok, []}` from an inventory only after a confirmed empty
read. Use the bundled atomic adapters for persisted approvals.
