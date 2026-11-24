# ExAgent Dashboard

A read-only [Phoenix LiveDashboard](https://hexdocs.pm/phoenix_live_dashboard)
page for [ExAgent](https://hexdocs.pm/exagent). For the selected node, it
shows:

- Servers (conversations), Sessions and Jobs, with the current run, queue,
  history size, memory and mailbox;
- for each process, its recent events without content, read with a cursor so
  each refresh fetches only new events and says when the buffer lost some;
- the qualified usage and estimated cost. An unknown value is shown as `—`
  and never counted as zero: a sum with unknown parts is a lower bound (`≥`);
- a Server's pending approvals, read on demand with their arguments redacted;
- optionally, continuation runs by namespace, one Store page at a time.

It reads only through `ExAgent.Runtime` and
`ExAgent.Continuation.list_runs/2`. Queries run on the process's node. This
version has no actions: you cannot decide, abort or stop anything from the page.

## Installation

```elixir
def deps do
  [
    {:exagent_dashboard, "~> 0.1"}
  ]
end
```

It needs `exagent ~> 3.0` and `phoenix_live_dashboard ~> 0.9`, and therefore
Phoenix LiveView 1.x.

## Usage

Add the page to your existing `live_dashboard` route:

```elixir
live_dashboard "/dashboard",
  additional_pages: [
    exagent:
      {ExAgent.Dashboard,
       continuations: [
         scope: {MyApp.Agents, :store, []},
         namespaces: {MyApp.Agents, :namespaces, []}
       ]}
  ]
```

Without options, `additional_pages: [exagent: ExAgent.Dashboard]` shows every
tab except Continuations.

> #### Authorize operators {: .warning}
>
> The page shows process state that end users must not see. Mount the
> dashboard only behind operator authentication, in the router pipeline.

### Options

- `:content` - `false` (the default) or `{:redact, {module, function, args}}`,
  passed unchanged to `ExAgent.Runtime`. Only `false` guarantees that no
  content leaves the process's node: the redactor's return value crosses the
  network and the page shows it. A function is rejected, because it is not
  stable across nodes or code versions.
- `:continuations` - shows the Continuations tab:
  - `:scope` - `{module, function, args}`, called as
    `apply(module, function, [namespace | args])`. It returns the
    `ExAgent.Store.Scope` to list.
  - `:namespaces` - `{module, function, args}` returning the namespaces the
    operator may list.
  - `:limit` - runs per page, 1..100 (default 50).

## Limits

- A table lists up to 10,000 processes per kind and node, then sorts and
  searches by id, namespace and start time. Only the rows on screen are
  summarized, at most 500 ms each.
- The Usage tab sums the first 500 conversations on the node and says so when
  there are more.
- The page refreshes with LiveDashboard's refresher and needs no PubSub.

## Development

The package lives in the `dashboard/` directory of the ExAgent repository and
builds against the sibling core. Set `EXAGENT_DASHBOARD_HEX=1` to depend on
the published `exagent` instead, which a Hex build requires.

```sh
cd dashboard
mix deps.get
mix test
```
