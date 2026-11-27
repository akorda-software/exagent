# Changelog

## 0.1.0 (unreleased)

First version, for `exagent ~> 3.0` and `phoenix_live_dashboard ~> 0.9`.

- `ExAgent.Dashboard`, a LiveDashboard page with tabs for live conversations,
  Sessions, Jobs and Usage. The default page is read-only.
- Optional Saved conversations and Continuations tabs with server-side Store
  cursors. Saved conversations page IDs, revisions and update times through
  `Store.list_agent_headers/2`. The Continuations tab distinguishes executing
  effects with unconfirmed outcomes from records that require reconciliation.
  It shows the migration or backfill action when run headers are unavailable.
  Server details surface the missing migration from checkpoint diagnostics.
- A process detail with its summary, its recent events read by cursor, and
  a Server's pending approvals on demand.
- Events always use the typed, content-free Runtime projection, including
  rejected output candidates and typed job notifications. Existing
  `content: {:redact, {m, f, a}}` settings now apply only to pending arguments,
  which are redacted by default.
- Tagged read errors display bounded messages. Unknown usage is shown as `—`
  and a known subtotal with missing parts as a lower bound (`≥`).
- Usage can display the balance and coverage of a host-authorized spend account.
- Page configuration is resolved on the server by name. Move options from
  the router to `config :exagent_dashboard, :pages` and pass `config: :name`.
- Store inventories revalidate authorization on every read and bind their
  cursors to the resolved Store and namespace.
- Refreshes share a one-second deadline. Usage shows mixed token provenance
  when sources differ, and pending items show opaque call references.
- `bin/check` checks the dashboard against the local ExAgent source with its
  prepared dependencies and requires a Mix test completion receipt.
- Candidate `inspector: true` enables run and conversation timelines for
  scoped operators. Durable details show per-attempt use, exact host counts,
  unconfirmed outcomes, approval actors and reconciliation receipts.
  `:content` also controls redacted history when the inspector is enabled.
- Candidate `:inspector_actions` enables forking saved turns and capturing
  settled C7 agent runs for Eval. Every action rechecks the namespace and
  Store and calls the host's authorizer. Export requires a redactor, and
  transcript display remains off by default.
- The Hex profile ships a versioned ExAgent requirement. The archive consumer
  check mounts the shipped page and exercises the inspector over ETS and an
  opt-in local PostgreSQL database.
