# ExAgent 3.2.1

ExAgent 3.2.1 is a maintenance release for 3.2.0 focused on approval safety,
durable workflow recovery, streaming reliability, accounting accuracy and
dependency security. All stable 3.2 APIs, `ExAgent.Store` format level `1`,
and existing PostgreSQL schemas and continuation records remain compatible —
no database migration is required.

## Approvals, classifiers and evaluation

- **Stricter verdict parsing:** `ExAgent.Judge` now validates the full verdict
  boundary and rejects contradictory or hedged choices (such as `ALLOW→DENY`,
  `**ALLOW**?`, `ALLOW, DENY` or `PASS / FAIL`), triggering the format retry
  instead of accepting an ambiguous reply. Refresh evaluation baselines that
  use `Eval.judge/1` for scoring revision `2` (saved JSON reports stay on v1).
- **Shared review deadlines and isolated execution:** Tool reviewers share a
  single deadline across the initial attempt and any format retry, stop cleanly
  when time runs out, and run in a monitored task (pass state explicitly to
  custom approval models). Delayed Store clock replies can no longer extend an
  expired approval grant.
- **Fail-closed classifiers and admission checks:** Classifiers reject replies
  received after their deadline while keeping any measured usage. Missing token
  estimates, unconfirmed quota admissions and incompatible spending policies
  now stop output validation even under `on_error: :accept`.

## Execution, durability and runtime

- **UTC deadline preservation on workflow resume:** Resuming durable
  `Composition` and `Flow` workflows preserves the exact saved UTC deadlines of
  active ancestors (capped by any tighter host deadline), fixing millisecond
  rounding that could previously cause `invalid_record` after an approval.
- **Honest pre- vs. post-dispatch tool outcomes:** Tools stopped before
  dispatch report `:not_executed`, while interrupted writes after dispatch
  remain `:uncertain` (even without a heap limit) and preserve known usage.
  Standalone reads keep the previous tool outcome when admission refuses a
  retry.
- **Isolated workflow callbacks:** Candidate workflow mappers, selectors,
  merges and standalone tool argument mappers run in separate tasks so the
  Writer can renew its lease and enforce deadlines. Pass inputs explicitly and
  keep mappers pure; an interrupted admitted host phase requires recovery.
- **Complete response validation and strict permissions:** Responses with a
  malformed part or omission marker (`payload_omitted`) cannot dispatch tools,
  though omitted responses remain readable for diagnostics. Tool permission
  globs now match the entire tool name, including newlines.
- **Streaming, memory and accounting:** A queued tool event no longer hides a
  completed stream's terminal result. Small binary slices retained after
  decoding detach from large source buffers. Cumulative usage, cache hit
  ratios and OpenTelemetry now agree across aliased counter names, unavailable
  placeholders can no longer reset an estimated budget subtotal, and flat
  token pricing preserves partial subtotals on overflow.
- **OTP diagnostics, Jobs, signals and MCP:** OTP status summaries omit private
  execution state and host metadata keys (use `ExAgent.Runtime.info/2` for
  operational diagnostics). Volatile `Jobs` keep explicit IDs reserved until
  notification callbacks finish, `Bus.await/3` surfaces predicate failures as
  `{:error, :check_failed}`, invalid signals and timer replacements leave state
  intact, and the MCP HTTP endpoint handles quoted `Accept` parameters
  accurately.

## Upgrading

Run `mix deps.update exagent hpax decimal` (adding `plug` if your app uses it),
followed by `mix deps.get` on fresh checkouts before checking the lock.

- **Required floors:** HPAX `>= 1.1.1` (1.x), Decimal `>= 3.1.2` (3.1.x) or
  `>= 3.2.1` (3.x), and optional Plug `>= 1.20.6` (1.x) for MCP media
  negotiation. Keep stock ReqLLM on `~> 1.32.0`.
- **Igniter:** Versions `0.8.1` through `0.8.3` are excluded; upgrade before
  running Mix installers if your lock pins one of them.

See the
[3.2.0 → 3.2.1 upgrade guide](https://github.com/akorda-software/exagent/blob/v3.2.1/docs/guides/migration.md#upgrade-from-320-to-321)
and [changelog](https://github.com/akorda-software/exagent/blob/v3.2.1/docs/changelog.md)
for full details on custom adapters, permissions, baselines and companion
packages.
