---
name: exagent-store
description: >
  Use this skill when migrating PostgreSQL, restoring an ExAgent 3 Server
  or Session snapshot, resuming a persisted revision, or reconciling an
  unconfirmed save or write.
---

# Persist conversations and recover executions

## When to use

| Need | Store |
|---|---|
| Reopen an OTP owner within one VM | `Store.ETS` (`store: :ets` on an owner) |
| Restore after a VM restart | `Store.Postgres` with host Ecto SQL, Postgrex and unified migration |
| Resume effects across a pause or crash | Scoped atomic Store and trusted continuation configuration |

## Exact APIs

- `Store.scoped(backend, namespace)` constructs the opaque scoped value.
  `Store.namespace/1` reads its non-nil namespace. Derive it from host auth.
- `Catalog.new/1` builds trusted versioned entries. `Catalog.cast/1` returns
  `{:ok, catalog}` or `:error`. `Catalog.resolve/2` checks a stored identity.
- `Continuation.get/2` reads `{:ok, details}`. `Continuation.pending/2` reads
  `{:ok, items}`. Both can return `{:error, reason}`.
- `Continuation.decide(store, request, :approve, actor: actor, authorize: authorize)`
  returns `{:ok, %{continuation: reference_or_nil, revision: revision, status: status, pending: count, replayed: boolean}}`
  or `{:error, reason}`. Resume with the actionable reference and trusted bindings.
- `Continuation.reconcile_tool/4` takes the scoped Store, run ID, effect ID and
  the trusted tool plus recovery options. Recover an expired claim first.
  An unknown or failed lookup leaves the journal unchanged.
- `Migration.up/1` and `Migration.down/1` return `:ok` inside a host Ecto migration.

## Canonical complete snippet

In an Ecto host, pin both directions for a new or legacy 2.x schema:

```elixir
defmodule Example.Repo.Migrations.InstallExAgent do
  use Ecto.Migration

  def up, do: ExAgent.Migration.up(version: 1)
  def down, do: ExAgent.Migration.down(version: 0)
end
```

Exercise the same scoping and trusted definitions with an offline Store:

```elixir
alias ExAgent.{Catalog, Continuation, Models.Test, Store}

{:ok, store} = Store.ETS.start_link(name: Example.ReviewStore)
scoped = Store.scoped({Store.ETS, Example.ReviewStore}, "editorial")
"editorial" = Store.namespace(scoped)

ref = fn id -> %{"id" => id, "version" => "1"} end
agent = ExAgent.new(model: %Test{label: "Review complete."})

binding = %{
  definition: ref.("review"),
  policy: ref.("editor-policy"),
  model_ref: ref.("review-model"),
  model_codec: %{
    dump: fn %Test{index: index} -> {:ok, %{"index" => index}} end,
    load: fn %Test{} = model, %{"index" => index} -> {:ok, %{model | index: index}} end
  }
}

{:ok, catalog} = Catalog.cast(Catalog.new([{binding.definition, agent, binding}]))
config = Map.merge(binding, %{
  store: scoped, id: "doc-7", durability: :ephemeral, expires_at: nil, lease_ms: 30_000
})

{:ok, %{status: :succeeded}} = ExAgent.run(agent, "Review doc 7.", continuation: config)
{:ok, %{status: :completed} = details} = Continuation.get(scoped, "doc-7")
{:ok, %{kind: :agent}} = Catalog.resolve(catalog, details)
:ok = GenServer.stop(store)
```

## Hard invariants & pitfalls

- Snapshot state and C7 effect evidence have different recovery paths. For a
  dirty owner, use `Server.checkpoint/1` or `Session.checkpoint/1` to save only.
- Do not replay an uncertain effect. Bind the exact record lifetime and
  revision with trusted code and versioned policy, model and output references.
- Unified version 1 includes C7 run headers and keyed receipts. For 2.x
  journals, run `Store.Postgres.rebuild_run_headers/1` and
  `Store.Postgres.verify_run_headers/1` on each enrolled table before writers
  and Recovery. Unified version 2 adds `exagent_actor_checkpoints` (or
  `exagent_actor_checkpoints_2`/`_3` automatically if `:table` or
  `:memory_table` already uses that name) for the
  PostgreSQL actor `ExAgent.Coordination.Actors.CheckpointStore` (candidate):
  `ExAgent.Migration.up(version: 2)` / `ExAgent.Migration.down(version: 1)`;
  roll back only after retiring actor writers and emptying that table.
  `mix exagent.upgrade --yes` (candidate) prepares pinned files.
- A custom Store uses the public snapshot codecs and exact physical callback
  keys. Confirm an inventory is empty before returning `{:ok, []}`.

## Verify

Test owner replacement and a lost save, stale reference and reconciled write.
Read `docs/guides/durability-and-approvals.md` and `docs/guides/migration.md`.
