# Changelog

## 0.1.0 (unreleased)

First version, for `exagent ~> 3.0` and `phoenix_live_dashboard ~> 0.9`.

- `ExAgent.Dashboard`, a read-only LiveDashboard page with tabs for
  Conversations, Sessions, Jobs, Continuations (when configured) and Usage.
- A process detail with its summary, its recent events read by cursor, and
  a Server's pending approvals on demand.
- `content: false` by default; `{:redact, {m, f, a}}` is passed unchanged to
  `ExAgent.Runtime`, and a function is rejected.
- Unknown usage is shown as `—` and a sum with unknown parts as a lower
  bound (`≥`).
