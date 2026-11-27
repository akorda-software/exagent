# ExAgent Dashboard

A [Phoenix LiveDashboard](https://hexdocs.pm/phoenix_live_dashboard) page for
[ExAgent](https://hexdocs.pm/exagent) 3.0. The page is read-only by default.

- Live conversations, Sessions and Jobs on the selected node, with process
  summaries and history counts.
- Recent events with request IDs. The cursor follows new events and the page
  marks gaps when the buffer advances.
- Pending approvals and deferred calls on demand, with the invocation
  reference from the events and redacted arguments by default.
- Qualified usage and estimated cost. Token totals show the sources included,
  with mixed provenance when they differ. An entirely unknown value displays
  as `—`. A known subtotal with missing parts displays as a lower bound (`≥`).
- Optional spend budget in Usage, with the current window, ceiling,
  confirmed charges, holds and coverage for a host-authorized account.
- Optional pages of saved conversation headers and continuation runs scoped to
  authorized namespaces. The Continuations tab marks outcomes that are still
  unconfirmed or require reconciliation.
- The candidate run inspector shows retained turns, model attempts, tools and
  child runs. The continuation journal includes approval rules and actors,
  reconciliation receipts, and qualified per-attempt and run accounting.

The page uses the content-free `ExAgent.Runtime` event projection on the
process's node. It displays progress and terminal event types for guarded runs
and typed job notifications. The associated request ID can be used to
correlate a turn after an unconfirmed admission or result.

## Installation

The package is under development in the ExAgent checkout. To try it from a
sibling checkout, add this dependency:

```elixir
def deps do
  [{:exagent_dashboard, path: "../exagent/dashboard"}]
end
```

It needs `exagent ~> 3.0` and `phoenix_live_dashboard ~> 0.9`, and therefore
Phoenix LiveView 1.x.

## Usage

Add the page to your existing `live_dashboard` route. To enable a Store
inventory, reference a named server configuration.

```elixir
live_dashboard "/dashboard",
  additional_pages: [exagent: {ExAgent.Dashboard, config: :operations}]
```

Define the matching entry in the host's server configuration. The signed
browser session receives the entry name.

```elixir
config :exagent_dashboard, :pages,
  operations: [
    inspector: true,
    conversations: [
      scope: {MyApp.Agents, :store, []},
      namespaces: {MyApp.Agents, :namespaces, []}
    ],
    continuations: [
      scope: {MyApp.Agents, :store, []},
      namespaces: {MyApp.Agents, :namespaces, []}
    ]
  ]
```

Use `additional_pages: [exagent: ExAgent.Dashboard]` for the four tabs backed
by the live runtime. To show ExAgent's request and tool metrics in LiveDashboard's
Metrics page, add `metrics: ExAgent.Telemetry` to the route with the
`:telemetry_metrics` dependency available when ExAgent compiles.

> #### Authorize operators {: .warning}
>
> The page shows process state that end users must not see. Mount the
> dashboard only behind operator authentication, in the router pipeline.

### Server configuration

- `:spend_budget` - `{module, function, args}` returning an authorized
  `ExAgent.UsageLimits.Budget` for this page. The callback runs on the
  dashboard node during the Usage refresh.
- `:content` - `false` (the default) or `{:redact, {module, function, args}}`,
  applied to pending arguments on the process's node and to inspector
  history on the dashboard node. The result is visible to the operator.
  Events always use the content-free projection.
- `:inspector` - candidate option. Set to `true` to enable the inspector
  with at least one scoped inventory. Defaults to `false`.
- `:inspector_actions` - candidate option. Enable forking or Eval export with a
  host authorization callback. Defaults to `nil`.
- `:conversations` enables Saved conversations through
  `ExAgent.Store.list_agent_headers/2`. Supervised ETS and PostgreSQL with
  snapshot schema v2 support this read. It returns IDs, revisions and store
  update times for saved conversations, including those with no live owner.
- `:continuations` enables Continuations through
  `ExAgent.Continuation.list_runs/2`.

Each inventory takes these options. Its callbacks and queries run in a
bounded task on the dashboard node.

  - `:scope` - `{module, function, args}`, called as
    `apply(module, function, [namespace | args])`. Return an
    authorized Store for that namespace from `ExAgent.Store.scoped/2`.
  - `:namespaces` - `{module, function, args}` returning the namespaces the
    operator may list. The callback runs on each read. Revoking the selected
    namespace clears its rows and cursors.
  - `:limit` - entries per page, 1..100 (default 50). The LiveView keeps the
    cursor for the resolved Store and namespace. A change starts a new first page.

### Inspect a run

Select **Inspect** in Continuations to read the current durable run for that
row. Its timeline is tied to the opened run and rechecks authorization on
every refresh. Steps order the entries for each child and root run. The
journal identifies effects independently of pending approvals and records
reconciliation receipts by revision and actor. The selected spend account's
balance appears if the host configured one.

In Saved conversations, **Inspect** reads the retained snapshot or current
continuation journal. In a live Server's detail, **Inspect live runs** follows
the recent Runtime events, including retained turn and child lifecycles and
context-overflow compaction. Live inspection uses the Saved conversations
namespace list when configured and the Continuations list otherwise.

History defaults to off. With `inspector: true` and a redactor, the callback
receives `:history` for transcript text, `:args` for retained tool
arguments and `:content` for eligible tool results. Only a UTF-8 string of
up to 4,096 bytes is rendered. Return `nil` to omit the value. A failure
displays a fixed message. Live transcript content is available on the owner's
node. Guarded answers use accepted text from the snapshot or chat projection.

The inspector shows the data each source retained. A conversation's C7 journal
covers its current run. Live event buffers can expire. Per-attempt costs and
approval actors come from the journal where available. The inspector labels
missing usage and cost as **Unknown** and partial estimates as lower bounds.

### Fork a turn or save an Eval case

Add `:inspector_actions` to the named page configuration to enable actions
in saved timelines.

```elixir
[
  inspector_actions: [
    authorize: {MyApp.Agents, :authorize_inspector, []},
    fork: true,
    export: [
      target: {MyApp.Agents, :eval_target, []},
      redact: {MyApp.Agents, :redact_eval, []}
    ]
  ]
]
```

The dashboard rechecks the selected namespace and Store for each click.
`authorize_inspector(operator, action, target)` must return `:ok` to allow
`:fork` or `:export`. The operator comes from
`socket.assigns[:exagent_operator]`, which the host can set from the
authenticated session with a LiveDashboard `on_mount` hook. The target
includes `:namespace`, `:id`, `:run_id`, `:record_id` and `:revision`. A
standalone snapshot has a nil record ID. A fork also includes
`:destination_id`, generated by the dashboard.

**Fork after this turn** creates a saved branch that includes the selected
turn. It uses the same Store and namespace. The source stays intact and
the branch starts without an active run. A second click on the same selection
addresses the same destination. The Store rejects any cut with open
effects, and the dashboard excludes snapshot prefixes with unknown tool
returns.

**Save as Eval case** calls `eval_target(operator, target)` for an authorized
C7 agent run. Return `{:ok, agent, opts}` with the offline Eval agent and
`Eval.Capture.from_run/3` options such as `:suite`, `:name` and `:dir`.
The directory and case name come from the host. The capture runs that
agent's hooks and validators with synthetic dependencies and substitutes
its tools. `redact_eval(field, value)` follows the Capture redactor contract
and is required for export. It is independent of `:content`, so history
can stay hidden when export is enabled.

## Limits

- A table lists up to 10,000 processes per kind and node, then sorts and
  searches by id, namespace and start time. Only the rows on screen are
  summarized, at most 500 ms each.
- Each refresh shares a one-second deadline. Summaries that miss the deadline
  are unknown for that refresh.
- The Usage tab labels totals as a sample when the node has more than 500
  live conversations.
- The page refreshes with LiveDashboard's refresher and needs no PubSub.

## Development

The checkout tests the dashboard against the sibling core:

```sh
(cd dashboard && mix deps.get)
./bin/check-dashboard --no-deps-get
```

Pass `EXAGENT_DASHBOARD_PG_PORT` to include the PostgreSQL cases with a private
local database called `exagent_dashboard_test` owned by the current user.
The tests apply their migration to that database.

Build the Hex profile and test both archives in a fresh Phoenix consumer:

```sh
mix hex.build --output /var/tmp/exagent.tar
dashboard/bin/check-package /var/tmp/exagent.tar /var/tmp/exagent-dashboard-acceptance
```

The script builds the dashboard with `EXAGENT_DASHBOARD_HEX=1`, checks its Hex
metadata and runs LiveView tests from a fresh application that compiles the two
TARs. The evidence directory must be new. The script keeps the build and test
receipts there.

`./bin/check` runs the same format, strict compilation and offline LiveView
tests using the prepared dashboard dependencies. The test step requires a
completion receipt from Mix.
