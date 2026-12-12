# Changelog

## 0.1.0 (unreleased)

First version, for Elixir `~> 1.18`, `exagent ~> 3.1`, LiveDashboard
`~> 0.8.7 or ~> 0.9` and Phoenix LiveView 1.x. The LiveDashboard range
resolves in a fresh Phoenix 1.8 app with its generated dependency.

- Minimum dependency floors raised for upstream security fixes: Phoenix
  `>= 1.6.19` / `>= 1.7.26` / `>= 1.8.18`, LiveView `>= 1.0.21` / `>= 1.1.35` /
  `>= 1.2.16`, Phoenix HTML `>= 3.3.5` (3.x) or `>= 4.4.0` (4.x), and test
  dependency LazyHTML `>= 0.1.13` (0.x).
- `ExAgent.Dashboard`, a LiveDashboard page with tabs for live conversations,
  Sessions, Jobs and Usage (including pull-only per-conversation prompt-cache
  hit ratios via `ExAgent.Message.Usage.cache_hit_ratio/1`, showing `"unknown"`
  when unavailable and never averaging across conversations). The default page
  is read-only.
- Optional Saved conversations and Continuations tabs with server-side Store
  cursors. Saved conversations page IDs, revisions and update times through
  `Store.list_agent_headers/2`. The Continuations tab distinguishes executing
  effects with unconfirmed outcomes from records that require reconciliation.
  It shows the migration or backfill action when run headers are unavailable.
  Server details surface the missing migration from checkpoint diagnostics.
- A process detail with its summary, its recent events read by cursor, and
  a Server's pending approvals on demand.
- Events use the typed, content-free Runtime projection, including rejected
  output candidates and typed job notifications. `:content` defaults to
  `false` and accepts a host redactor for pending arguments and inspector
  history.
- Tagged read errors display bounded messages. Unknown usage is shown as `—`
  and a known subtotal with missing parts as a lower bound (`≥`).
- Usage can display the balance and coverage of a host-authorized spend account.
- Page configuration is resolved on the server by name. Move options from
  the router to `config :exagent_dashboard, :pages` and pass `config: :name`.
  For a Phoenix-generated router, move its dashboard route to an
  operator-authenticated scope and add the ExAgent page there.
- Store inventories revalidate authorization on every read and bind their
  cursors to the resolved Store and namespace.
- Refreshes share a one-second deadline. Usage shows mixed token provenance
  when sources differ, and pending items show opaque call references.
- `bin/check` checks the dashboard against the local ExAgent source with its
  prepared dependencies and requires a Mix test completion receipt.
- Candidate `inspector: true` enables run and conversation timelines for
  scoped operators. Durable details show per-attempt use, exact host counts,
  unconfirmed outcomes, approval actors and reconciliation receipts.
  Delegated Frame3 approvals, deferred calls, timers and MCP forms show
  their route from the root and their state, including supplied and reconciled
  pauses. The rows omit form data, arguments, results and provider call IDs.
- Candidate `:inspector_actions` enables forking saved turns and capturing
  supported settled root-only C7 runs for Eval. Both actions reject a cut
  with an unconfirmed effect in a child. Each action rechecks the namespace
  and Store and calls the host's authorizer. Export uses its own required
  redactor.
- The Hex profile ships a versioned ExAgent requirement. The archive consumer
  check mounts the shipped page and exercises the inspector over ETS and an
  opt-in local PostgreSQL database.
