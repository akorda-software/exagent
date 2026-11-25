# Changelog

## 0.1.0 (unreleased)

First version, for `exagent ~> 3.0` and `phoenix_live_dashboard ~> 0.9`.

- `ExAgent.Dashboard`, a read-only LiveDashboard page with tabs for live
  conversations, Sessions, Jobs and Usage.
- Optional Saved conversations and Continuations tabs with server-side Store
  cursors. Saved conversations page IDs, revisions and update times through
  `Store.list_agent_headers/2`. The Continuations tab distinguishes executing
  effects with unconfirmed outcomes from records that require reconciliation.
- A process detail with its summary, its recent events read by cursor, and
  a Server's pending approvals on demand.
- Events always use the typed, content-free Runtime projection, including
  rejected output candidates and typed job notifications. Existing
  `content: {:redact, {m, f, a}}` settings now apply only to pending arguments,
  which are redacted by default.
- Tagged read errors display bounded messages. Unknown usage is shown as `—`
  and a known subtotal with missing parts as a lower bound (`≥`).
- `bin/check` checks the dashboard against the local ExAgent source with its
  prepared dependencies.
