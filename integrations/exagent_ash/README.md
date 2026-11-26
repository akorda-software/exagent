# ExAgentAsh

Candidate integration for Ash 3. Add the checkout package as a path
dependency in your host application.

```elixir
{:exagent_ash, path: "../exagent/integrations/exagent_ash"}
```

Choose each action you intend to offer to a model. This example uses an
existing host resource and authenticated scope.

```elixir
find = ExAgentAsh.from_action(MyApp.Catalog.Item, :find_by_sku)

change =
  ExAgentAsh.from_action(MyApp.Catalog.Item, :change_price,
    name: "change_item_price",
    requires_approval: true
  )

agent = ExAgent.new(model: model, tools: [find, change])
ExAgent.run(agent, prompt, deps: %{actor: actor, tenant: tenant})
```

Supply both keys from trusted host data. Use explicit `nil` for an anonymous
actor or an unscoped resource. The same `deps:` applies to streams and
Server turns. For durable execution, resolve fresh authorized dependencies
on resume or in the durable Job resolver. Version the host definition when
you change the Ash action or lookup used by a durable tool.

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
required inputs when the primary read does not fit. Every action runs with
Ash authorization enabled. Offer read actions whose implementations are
read-only. Generic actions, creates, updates and deletes are writes.

Records expose selected public, non-sensitive attributes. Paginated reads
return the initial `"results"` and a `"more"` flag. Configure an Ash action
with a bounded result size. Provide an explicit action argument for paging
through additional results. Generic actions own the contents of their
return values. Read refusals and failed record lookups return fixed tool
messages. An Ash error from a dispatched write is uncertain because custom
actions and hooks can fail after an effect. Reconcile its outcome through
the normal ExAgent continuation API before taking another action.

The adapter uses [Ash 3's public action APIs](https://ash.hexdocs.pm/Ash.html).
Ash AI documents its own [tool schema](https://ash-ai.hexdocs.pm/AshAi.Tool.Schema.html)
and [tool execution](https://ash-ai.hexdocs.pm/AshAi.Tool.Execution.html).
The ExAgent adapter uses Ash directly so authorization and write uncertainty
stay in the ExAgent tool contract.

Run the tests from this directory with the checkout's supported Mix tooling.

```sh
mix deps.get
EXAGENT_OFFLINE=1 mix test --warnings-as-errors
```
