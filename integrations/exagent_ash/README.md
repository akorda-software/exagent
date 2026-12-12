# ExAgentAsh

ExAgentAsh lets an ExAgent run call public Ash actions with the host's actor
and tenant. It targets Ash 3.41.0+ and ExAgent 3.0 as a candidate integration.

## Install in an Ash application

With both packages available on Hex, run this in your Ash app.

```sh
mix igniter.install exagent_ash --yes
```

In an AshPostgres app, the installer composes `mix exagent.upgrade` to
generate the ExAgent Store migration. Select a Repo with `--repo MyApp.Repo`
when several AshPostgres Repos are present. Apply the migration with
`mix ecto.migrate`. Use `{ExAgent.Store.Postgres, MyApp.Repo}` for persisted
approvals and continuations.

To work from the source checkout, use the integration's path dependency.

```elixir
{:exagent_ash, path: "../exagent/integrations/exagent_ash"}
```

## Offer tools from Ash actions

```elixir
tools =
  ExAgentAsh.tools([
    {MyApp.Catalog.Item, :find_by_sku},
    {MyApp.Catalog.Item, :change_price, name: "change_item_price"}
  ])

agent = ExAgent.new(model: model, tools: tools)
ExAgent.run(agent, prompt, deps: %{actor: actor, tenant: tenant})
```

Use `ExAgentAsh.tools(MyApp.Catalog)` to offer every public action on the
domain's registered resources. Use an explicit list to control a model's
offer or to give actions distinct names when their default names collide.
Writes built by `tools/2` require approval by default. The direct
`ExAgentAsh.from_action/3` constructor takes an explicit
`requires_approval: true` to request review.

Supply both keys from trusted host data. Use explicit `nil` for an anonymous
actor or an unscoped resource. The same `deps:` applies to streams and
Server turns.

**Durable approval scope.** The approval covers the tool arguments. Ash
uses the actor and tenant supplied on resume. A worker that supplies a
different tenant can write there if Ash authorizes its actor. Resolve the
tenant from the originally authorized continuation scope and check the
actor when building fresh `deps:` for resume or in the durable Job resolver.
Version the host definition when you change the Ash action or lookup used
by a durable tool.
[Persisted approval and resumption](https://hexdocs.pm/exagent/durability-and-approvals.html#use-persisted-approval)

Tool schemas contain public Ash arguments and the public writable attributes
accepted by the action. Example inputs are `%{"input" => %{"sku" => "A42"}}`
and `%{"primary_key" => %{"id" => id}, "input" => %{"price" => "12.30"}}`.
Omitting an optional field lets Ash apply its own default. Supported inputs
include strings, UUIDs, dates, UTC timestamps, booleans, integers, floats,
decimals, enums, arrays, maps with finite field definitions, and NewTypes
over those types. Ash still owns casting and validation. For a custom
input type outside this set, expose a wrapper action with supported arguments.

Update and destroy require a public, non-sensitive primary key and an
authorized lookup. Set `:read_action` to select a public read with no
required inputs when the primary read does not fit. ExAgent Permissions
control admission and Ash applies its policies at execution, including
after an operator approves the tool. Offer read actions with read-only
implementations. Generic actions, creates, updates and destroys are writes.

Records expose selected public, non-sensitive attributes. Paginated reads
return the initial `"results"` and a `"more"` flag. Configure an Ash action
with a bounded result size. Provide an explicit action argument for paging
through additional results. Generic actions own the contents of their
return values. An invalid changeset or action input detected before a write
runs, or an Ash policy denial before dispatch, gives the model a fixed
`:tool_error` so it can correct the call and continue. Read refusals and
failed record lookups also return fixed tool messages. Once a write has
been dispatched, an Ash error leaves the outcome uncertain. Use the
continuation's reconciliation API to resolve the outcome before resuming.

## Look up the outcome of a durable write

For a durable dispatch, the Ash changeset or action input carries
`context.exagent.idempotency_key`. Persist the key together with the
write's outcome so a public Ash read can find that exact outcome in its
tenant. The key is supplied by the runtime.

Pass a read-only lookup with `reconcile:`. Capture the authorized actor
and tenant when building the tool for reconciliation. Return `:unknown`
when a missing row or a rejected read leaves the outcome uncertain.

```elixir
lookup = fn key ->
  opts = [actor: actor, tenant: tenant, authorize?: true]
  query = Ash.Query.for_read(MyApp.Tickets.Ticket, :by_dispatch_key, %{key: key}, opts)

  case Ash.read_one(query, opts) do
    {:ok, %MyApp.Tickets.Ticket{id: id}} ->
      {:confirmed, %{"status" => "succeeded", "data" => %{"id" => id}}}

    _ ->
      :unknown
  end
end

tool = ExAgentAsh.from_action(MyApp.Tickets.Ticket, :close, reconcile: lookup)
```

Pass the configured tool to `Continuation.reconcile_tool/4` with the
authorized operator, record ID, revision and operation ID. A confirmed
receipt permits the normal resume path. Use `Agents.Chat.run_options/2`
for fresh dependencies in the generated LiveView and Oban worker.

## Use alongside Ash AI

Use Ash AI for its resource-backed MCP server, vectorization and prompt-backed
actions. Use ExAgentAsh to call Ash actions in ExAgent runs with durable
approval, recovery or delegation. Both use the application's Ash resources
and policies. ExAgent stores its continuations through the host's ExAgent
Store. Ash AI 1.5.6 accepts the ReqLLM 1.31 series used by ExAgent 3.0.
[Ash AI on Hex](https://hex.pm/packages/ash_ai/1.5.6) · [Ash AI guide](https://hexdocs.pm/ash_ai/readme.html)

## Build and verify

Run the tests from this directory with the checkout's supported Mix tooling.

```sh
mix deps.get
EXAGENT_OFFLINE=1 mix test --warnings-as-errors
mix docs --warnings-as-errors
EXAGENT_ASH_HEX=1 mix hex.build
```

For package acceptance, build an ExAgent TAR from the repository root with
`mix hex.build --output /path/to/exagent.tar`. Install the `igniter_new` 0.5.35
archive in your Mix tooling and put PostgreSQL binaries on PATH, or set
`EXAGENT_ASH_PG_BIN` to their directory. Run the consumer check from the
repository root with a new evidence directory.

```sh
integrations/exagent_ash/bin/check-package /path/to/exagent.tar /var/tmp/ash-acceptance
```

The check builds and inspects the integration TAR, generates an app with
`igniter.new`, installs both from their unpacked TAR sources and uses a
disposable PostgreSQL cluster. Three separate Mix runs cover the durable
pause, approval and destroy after restarting the VM, and an Ash policy
denial returned to the scripted model. It exercises Ash 3.38.1 and
AshPostgres 2.16.0.
