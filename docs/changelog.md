# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project adheres
to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [3.2.2] - 2026-12-17

ExAgent 3.2.2 is a maintenance release over 3.2.1 that upgrades the runtime
stack to stock ReqLLM `1.33.0`, LLMDB `2026.12.2`, Zoi `0.20.0` and Mint
`1.12.1`, drops the transitive `toml` dependency and its compiler warnings, and
raises security floors across the core and companion packages. All stable 3.2
APIs, `ExAgent.Store` format level `1` and existing continuation records remain
compatible with no database migration. See the
[upgrade guide](guides/migration.md#upgrade-from-321-to-322).

### Dependencies and security

- **Stock ReqLLM `~> 1.33.0`, LLMDB `2026.12.2` and Zoi `0.20.0`:** Raises the
  root package's ReqLLM requirement to `~> 1.33.0`, resolving LLMDB `2026.12.2`
  (CDB catalog) and Zoi `0.20.0`. Because LLMDB `2026.12.2` drops `toml`, the
  unmaintained `toml 0.7.0` package and all of its compiler warnings disappear
  from clean ExAgent consumer builds. ReqLLM `1.33.0` also provides truthful
  `usage_reported` cache-count flags across built-in providers (automatically
  honored by `ExAgent.Models.ReqLLM`), Anthropic SSE stream error surfacing,
  thinking-block replay ordering, tools preserved during structured text
  generation and the refreshed December 2026 catalog.
- **Mint `~> 1.12 and >= 1.12.1` runtime floor:** Raises the Mint requirement
  for six HTTP/1, HTTP/2 and TLS `partial_chain` advisories fixed in Mint
  `1.12.0` (`CVE-2026-144982`, `CVE-2026-140329`, `CVE-2026-134902`,
  `CVE-2026-142018`, `CVE-2026-143856`, `CVE-2026-144881`) plus the OS trust
  store and per-connection memory fix in `1.12.1`.
- **Test and lockfile refreshes:** Raises the test-only Postgrex floor to
  `~> 0.23.1` (`CVE-2026-151446`, `CVE-2026-139965`; `0.23.0` is retired) and
  updates locked dependencies across all five repository graphs (`oban 2.24.3`,
  `ex_aws_auth 1.10.0`, `earmark_parser 1.4.48`, `sourceror 1.13.1`,
  `yaml_elixir 2.13.1`), with `mix hex.audit` clean everywhere.
- **Companion packages (source checkout):** `exagent_dashboard` raises its
  LiveView floor to `>= 1.0.22` / `>= 1.1.36` / `>= 1.2.17` (`CVE-2026-134907`,
  `CVE-2026-147458`, `CVE-2026-144882`, locked to `1.2.18`) and updates locked
  Phoenix to `1.8.19`. `exagent_ash` raises its Ash floor to
  `~> 3.42 and >= 3.42.1` (`CVE-2026-141257`, `CVE-2026-137151`,
  `CVE-2026-149518`, `CVE-2026-149755`, `CVE-2026-137158`).

### Tooling

- **`ExAgent.Mix.Doctor` CDB catalog inspection:** Reads the local catalog
  timestamp from the public `LLMDB.loaded_catalog_revision/0` API instead of
  the removed internal `LLMDB.Packaged` module, keeping `mix exagent.doctor`
  compatible with LLMDB `2026.12.2+`.

## [3.2.1] - 2026-12-12

ExAgent 3.2.1 is a maintenance release over 3.2.0 that hardens approval
decisions, durable workflow recovery, streaming, usage accounting and
dependency security. All stable 3.2 APIs, `ExAgent.Store` format level `1` and
existing continuation records remain compatible with no database migration. See
the [upgrade guide](guides/migration.md#upgrade-from-320-to-321) for dependency
updates, custom adapter checks and evaluation baselines.

### Approvals and evaluation

- **Strict verdict parsing:** Contradictory or hedged verdicts such as
  `ALLOW→DENY`, `**ALLOW**?` or `PASS / FAIL` now trigger the format retry
  instead of passing through. Prompt reviewers for a single-line verdict with
  one clear label; a second invalid tool verdict escalates or leaves a
  persisted review pending. Previously stored decisions are untouched (audit
  past approvals separately if your reviewer emitted ambiguous text).
- **Shared deadlines and task isolation for reviewers:** Initial tool reviews
  and format retries share a single deadline, and a blocked reviewer stops when
  time expires. Because custom approval models run in a monitored task, pass
  state explicitly. Delayed Store clock replies can no longer extend an expired
  approval grant.
- **Fail-closed classifiers and admission checks:** A late classifier reply can
  no longer authorize an action. Missing token estimates for quotas,
  unconfirmed admissions and incompatible budget policies now halt output
  validation even when `on_error: :accept` is configured; use `on_error: :fail`
  whenever an output review is mandatory.
- **Eval judge revision 2 and stricter report loading:** Refresh `Eval.judge/1`
  baselines for scoring revision `2` (saved JSON reports stay on v1 and earlier
  reports remain readable). Scripted cassettes that previously ended on an
  ambiguous verdict may need an extra reply for the format retry; see
  [replay in CI](guides/testing.md#replay-an-evaluation-suite-in-ci). The
  report reader now rejects duplicate grades and inconsistent token
  measurements.

### Execution and recovery

- **Exact UTC deadlines on workflow resume:** Resumed `Composition` and `Flow`
  steps now preserve the saved UTC deadlines of active ancestors (capped by any
  tighter host deadline), fixing millisecond rounding that could previously
  cause `invalid_record` after an approval.
- **Honest pre- and post-dispatch tool outcomes:** A tool stopped before
  dispatch now reports `:not_executed`, while interrupted writes after dispatch
  stay `:uncertain` even without a heap limit and preserve known usage. Always
  inspect `Continuation.get/2` first,
  [reconcile uncertain effects](guides/durability-and-approvals.md#recover-uncertainty-explicitly),
  and reserve `Continuation.recover/3` for expired claims.
- **Task-isolated workflow callbacks:** Candidate workflow mappers, selectors,
  merges and standalone tool argument mappers now run in separate tasks so the
  Writer can renew its lease and enforce deadlines while callbacks execute.
  Pass data explicitly and keep mappers pure. When admission refuses a retry on
  a standalone read, the receipt retains the previous actual outcome.
- **Whole-name permission globs, capability integrity and response validation:**
  Tool permission globs now match the entire name, including line breaks.
  Capability hooks must select tools from the inventory and preserve read-only
  fields. Malformed responses or responses marked `payload_omitted` cannot
  trigger tool calls (replace any recorded fixtures containing omitted
  responses before replay).
- **Streaming completion and Anthropic reasoning metadata:** A queued tool
  event no longer masks a completed stream's terminal result. The Anthropic
  Messages profile preserves signed and redacted reasoning when stock ReqLLM
  attaches native replay metadata.
- **Usage accounting, budgets and pricing overflow:** Unavailable token
  placeholders can no longer reset an estimated budget subtotal. Cache hit
  ratios and OpenTelemetry follow the latest measured counter (including zero)
  across aliased field names. If flat token pricing overflows floating-point
  arithmetic, the estimator returns a `{:partial, cents}` subtotal so budget
  checks keep working.
- **Bounded memory retention and continuation command checks:** Small binary
  slices retained after decoding now detach from large source buffers.
  Continuation commands verify the 8 MiB size cap without performing a second
  sorted JSON encoding (idempotency digests still use canonical JSON).
- **Jobs, signals, Bus and actor timers:** Volatile `Jobs` keep explicit IDs
  reserved until notification delivery completes, and registry lookups respect
  job and quota deadlines. Failing `Bus.await/3` predicates return
  `{:error, :check_failed}`, invalid signals and timer replacements leave
  existing state intact, and positive actor delays wait the full interval so
  the same cron instant is never scheduled twice.
- **Redacted OTP status summaries:** Server, Session and worker OTP status
  summaries omit private execution state and host metadata keys; use
  `ExAgent.Runtime.info/2` for operational diagnostics.
- **MCP HTTP `Accept` negotiation:** The MCP HTTP Plug preserves quoted
  `Accept` parameters; POST clients must offer both `application/json` and
  `text/event-stream` with positive weights.

### Dependencies

- **Consumer floors:** Run `mix deps.update exagent hpax decimal` (plus `plug`
  if installed), followed by `mix deps.get`. ExAgent now requires HPAX
  `>= 1.1.1` (1.x), Decimal `>= 3.1.2` (3.1.x) or `>= 3.2.1` (3.x, required
  even without Ecto), and optional Plug `>= 1.20.6` (1.x). WebSockex `0.5.2`
  verifies TLS peers by default and clears its Elixir 1.20 bitstring warnings.
- **Igniter and companion packages:** ExAgent and candidate `exagent_ash`
  exclude Igniter `0.8.1` through `0.8.3` (`CVE-2026-82584`), and `exagent_ash`
  requires Ash `3.41+` in 3.x. See the
  [upgrade guide](guides/migration.md#upgrade-from-320-to-321) for
  `exagent_dashboard`'s Phoenix and LiveView floors.

## [3.2.0] - 2026-12-07

ExAgent 3.2.0 is a strictly additive minor release over 3.1.0: all stable 3.0
and 3.1 APIs and `ExAgent.Store` format level `1` remain compatible, with no
database migration required for existing features. It adds opt-in `:max_queued`
FIFO queuing on stable `ExAgent.Jobs` (default `0`), candidate keyed actors,
fenced checkpoints (unified migration version `2`), DST-aware cron calendars
and team topologies (`ExAgent.Coordination.Actors*`, `Coordination.Testing`,
`mix exagent.gen.actor`), candidate domain signals, wildcard routing, local Bus,
bounded Journal and CloudEvents 1.0 webhooks (`ExAgent.Coordination.Signal`,
`Router`, `Bus`, `Journal`, `Webhook`), candidate model-free tool execution and
durable `ToolStep` leaves (`Tool.execute/3`, `execute_many/2`, `chain/3`,
`Coordination.ToolStep`), reasoning recipes, Claude 5.x automatic tool choice
support (`ModelProfile.forced_tool_choice`), and stock ReqLLM `~> 1.32.0`.
See [Upgrade from 3.1 to 3.2](guides/migration.md#upgrade-from-31-to-32).

### Fixed

- Tool-based structured output on Claude Sonnet 5.5, Opus 5.5, Fable 5.1/5.2
  and Mythos 5.1/5.2 (direct Anthropic, listed in
  `priv/anthropic-unforced-tools.txt`) — as well as Anthropic Messages or
  OpenRouter with `reasoning_mode: :enabled` — uses automatic tool choice and
  the existing output retry budget. Mythos 5.1/5.2 require a catalogue entry
  with tools enabled or an inline `LLMDB.Model` spec declaring tools (bare
  string IDs in the pinned catalogue return `{:unsupported, :tools}` before
  HTTP). The candidate
  `ModelProfile.forced_tool_choice` field (struct default `false`; ReqLLM
  resolves it per model) reports whether the configured adapter can force a
  tool. An inline llm_db model can supply `capabilities.tools.forced_choice`
  for a qualified endpoint.
- The Oban calendar recipe keeps one later successor when a job runs early
  and returns an error on a uniqueness conflict with its own fire instant.
- A queued actor job whose owner refuses its dispatch now reports
  `effect: :not_started`. In-flight interruption still reports `:unknown`.
  Jobs inspection and OTP status include `:queued` and `:max_queued`.
  The candidate queue-depth gauge now groups by `:store_label`. Use the
  registered name or set a stable `:store_label` on an anonymous store and
  select this dimension in dashboards that previously read one series.
- The refinement recipe returns the last unverified text draft alongside
  its exhaustion error. The observed-code selector sends its rule and
  confirmed enum using native JSON Schema when the child model supports it,
  with a typed output tool as fallback. It chose the first allowed code in
  10/10 Haiku 5.5 cases, and each selection request fell from 638 to 243
  input tokens and from 48 to 11 output tokens.
- Recording a catalog lock checks the active Mix project root before
  compiling, protecting an existing build when invoked from another directory.

### Added

- [Reasoning recipes](guides/recipes/reasoning.md) cover parallel candidates
  with a deterministic verifier, bounded Judge feedback, model routing,
  native reasoning, beam search with a map Flow and an output enum derived
  from confirmed tool results. The examples use existing APIs. The guide
  records accuracy and list cost per recipe on Claude Haiku 5.5 and Sonnet 5.5
  (2026-12-06). On 120 tasks, native reasoning solved 73/120 on Haiku 5.5 and
  72/120 on Sonnet 5.5. On Sonnet it lost 18 of 60 benign Game of 24 hands to
  Anthropic refusals categorized as `reasoning_extraction`. ExAgent keeps its
  request defaults; stock ReqLLM 1.32 reports these as `:content_filter`
  without the category.
- Stable volatile `ExAgent.Jobs` stores accept `:max_queued` at startup.
  The default of zero preserves immediate `:busy` at capacity. Opted-in
  hosts handle `:queued` in snapshots and `"queued"` in submission tools.
  The job deadline covers the FIFO wait and execution. Cancellation and
  actor retirement remove queued work before dispatch. Notification slots
  remain reserved at admission. Telemetry adds queue counts, wait duration
  and depth. Each store owns its node-local queue. No data migration is needed.
- Candidate `ExAgent.Coordination.Testing` tests actor callbacks without
  processes. `run_handler/3` folds `handle_signal/3` over a list of signals
  and returns the final data and directives; `assert_signal/3` waits for a Bus
  signal like `assert_receive/3`. Candidate `mix exagent.gen.actor` writes an
  actor with a heartbeat re-armed on `:recovered` and a `max_errors` stop, plus
  a test that passes as generated. It never overwrites a file. The new
  [Actor recipes](guides/recipes/coordination-actors.md) cover bursts of model
  work, subteams with a guardian, tenants, table state machines, host
  effects, state derived from tool returns, parts, pools and durable calendar
  work with Oban. The model burst recipe sizes Jobs for the burst and queues
  individual model calls with `RateLimiter` `concurrency:`.
- Candidate `[:exagent, :actor, :topology, :reconcile]` reports each
  `Topology.reconcile/4` and `ensure_node/5` with its duration, mode, outcome
  and counts of started, stopped, pending, uncertain and conflicting nodes.
  `ExAgent.Telemetry.metrics/0` now also defines the candidate actor,
  topology, router, Bus and journal series and the webhook delivery duration.
  Reporters built from `metrics/0` export these series after the upgrade;
  filter them out if you do not want them. `ExAgent.Telemetry` now documents
  three events already emitted in 3.1.0: `[:exagent, :continuation, :recovery]`,
  `[:exagent, :mcp, :validation_error]` and `[:exagent, :usage_limits, :wrap_up]`.
- `Continuation.retry_effect/4` keeps returning `{:error, :invalid_effect_retry}`
  for a refused retry, and now logs the failed check at debug level with a
  fixed reason that carries no arguments or key. Enable it for one process
  with `Logger.put_process_level(self(), :debug)`.

- Candidate `ExAgent.Coordination.Journal` retains recent signals under
  count and byte limits. Cursor pages, causal filters, ancestor traces and
  one-shot notices support consumers that resume from a checkpoint. Cursors
  expire on eviction or restart. The guide exercises crash recovery with an
  actor and a transactional PostgreSQL/Oban outbox.
- Candidate Bus hosts can set `before_publish:` at startup for direct and
  actor publications. A rejected batch returns `{:error, {:rejected, reason}}`
  before any delivery. Existing Bus hosts keep their delivery contract.
  `Bus.await/3` waits for a correlated signal under one deadline. Adoption
  requires no stored-data migration.

- Candidate coordination signals can exchange CloudEvents 1.0 with external
  queues and consumers, including 1.0.x producers. Set a source and use JSON
  data with string keys. Candidate `ExAgent.Coordination.Webhook` sends one
  binary or structured POST per call, optionally signed with HMAC-SHA256.
  Schedule it as a job and reconcile `:unconfirmed` by signal ID. The
  [signals guide](guides/signals.md) includes executable PubSub, Logger, job
  and receiver recipes. Adoption requires no stored-data migration.

- Candidate actors can supervise OTP children using `{:spawn_process, tag, spec}`.
  A spec factory receives a generation-bound handle for `Actors.relay/2`.
  A failed replacement preserves the previous process. The owner receives
  `:process_exit` and can re-arm the process on `:recovered`.
- Orderly actor retirement now cancels volatile actor jobs, including those
  with explicit IDs. Waiters receive `:cancelled` and the diagnostic
  `%{type: "actor_stopped", effect: :unknown}` for interrupted work. Missing
  usage and cost stay unknown. Prerelease hosts that share or outlive an
  actor's work should submit it with `Jobs.start/4` or `Jobs.Durable`.
  Crash recovery and pending-delivery protection continue to apply.

- Candidate `ExAgent.Coordination.Actors.CheckpointStore.store/2` supplies
  fenced actor checkpoints on the existing ETS and PostgreSQL Stores.
  PostgreSQL hosts apply a new unified migration pinned to version 2 (adding
  `exagent_actor_checkpoints`, or `exagent_actor_checkpoints_2` /
  `exagent_actor_checkpoints_3` automatically when `:table` or `:memory_table`
  already occupies that name, resolved consistently by `ExAgent.Store.Postgres`
  and rollback via the enrollment ledger). Roll
  back to version 1 only after retiring writers and emptying the checkpoint
  relation. ETF and host-mapped JSON encode the v1 data and calendar at Store
  format level 1. Existing host checkpoint maps continue to work. A writer
  returning `{:error, :conflict}` now retires its incarnation and reports
  checkpoint outcome `:conflict`. Hosts with a retryable failure should use a
  distinct error reason. To import a previous host checkpoint, quiesce the
  old writer and save its v1 envelope into an absent Store key.

- Candidate actors can stop themselves with `{:stop, reason}`. The runtime
  completes the directive batch and retires pending job deliveries as
  `:actor_stopped`. Actors and sources may implement `terminate/2` for
  bounded cleanup after the lifecycle checkpoint. The actor `:stop` and
  `:terminate` events report the reason class and cleanup outcome respectively.
  `Actors.list/2` pages through a partition and `Actors.count/1` counts it.
  A graceful stop updates both before it returns. After a `:kill` the
  Registry cleanup can lag briefly.
- Every activation from a v1 actor checkpoint now delivers `:recovered`
  with `%{from: :checkpoint}` after restoring the data and cron. Prerelease
  handlers should accept this signal with their saved data and use it to
  re-arm sources, children and volatile timers. The saved format is unchanged.

- Candidate model-free function tools now run through `ExAgent.Tool.execute/3`.
  The receipt describes the effect and carries any usage reported by the tool.
  Ordered concurrent batches (`execute_many/2`) and linear chains (`chain/3`)
  return an error report for incomplete work and compensate confirmed successes
  at most once in reverse confirmation order. A write timeout after dispatch
  remains `:unknown`. Run and tool telemetry identifies these local actions
  with `standalone: true`.
- Candidate `ExAgent.Coordination.ToolStep` builds a strict durable workflow
  leaf from a function tool without Oban. Its successful output is the JSON
  text of the tool content. Hosts adopting it supply versioned references and
  a JSON object prompt. Existing `Jobs.Durable.tool/4` users can keep their
  v1 continuations and status-envelope consumers without a data migration.

- Added candidate `ExAgent.Coordination.Actors.Topology` to validate an actor
  team, plan bounded startup and removal waves, reconcile eager nodes, ensure
  a lazy node and inspect live ownership. Reconciliation checks an optional
  expected revision and reports partial or uncertain effects. Adopted nodes
  accept a parent-loss policy, require temporary restart and count against
  the owner's `:max_resources` budget. For a transient node in a prerelease
  topology, use root ownership or change its restart to `:temporary`.

- `ExAgent.Coordination.Actors` (candidate) accepts optional budgets
  `:max_directives_per_signal`, `:max_resources` and `:max_state_bytes`
  (default `:infinity`, otherwise a non-negative integer; invalid values raise
  `ArgumentError` when the runtime starts). A transition whose directive batch
  exceeds the first two applies none of its directives, keeps the previous
  data and sends the actor `:directive_failed` with
  `%{target: :batch, reason: {:capacity, :directives | :resources, count}}`;
  the signal is consumed. `:max_state_bytes` bounds the external term size of
  the v1 checkpoint map at save and restore only: an oversized save writes
  nothing and returns `{:error, {:capacity, :state_bytes, bytes}}` (an idle
  root stays awake until its next signal), and an oversized restore fails
  before its calendar is armed.
- `ExAgent.Coordination.Actor` (candidate) adds the optional `validate/1`
  callback. `:start_source` calls it before touching the live source under
  the tag; an error keeps that source and reports `:directive_failed`.

- Added candidate `ExAgent.Coordination.Bus` for local, host-supervised pattern subscriptions. Publishers can deliver coordination signals to monitored processes and keyed actors, optionally activating an actor with its lifecycle policy. A batch uses a shared deadline and returns a receipt for each destination, including busy and unconfirmed outcomes. Consumers opt in by supervising a named bus and registering subscriptions.

- **Coordination domain signal envelope and pure pattern router (candidate):**
  - `ExAgent.Coordination.Signal` introduces a lightweight domain input envelope (`id`, `type`, `source`, `subject`, `time`, `correlation_id`, `causation_id`, `data`, `metadata`) distinct from `ExAgent.Event`, with boundary validation (`new/3`, `new!/3`, `valid_type?/1`), causal chaining (`child/4`, `child!/4`) preserving `metadata[:traceparent]` verbatim without creating spans, content redaction (`strip_content/1`) retaining only correlation metadata keys, and zero dynamic atom creation.
  - `ExAgent.Coordination.Router` introduces a pure wildcard pattern router (`new/2`, `new!/2`, `add/2`, `add!/2`, `remove/2`, `matches?/2`, `route/2`, `routes/1`, `size/1`, `valid_pattern?/1`) supporting literal segments, `*`, and `**` in any position through a single shared matcher, strict total ordering (`priority` descending, pattern specificity descending with or without `:where`, registration FIFO ascending), atomic validation before compilation, bounded `:max_routes` (default `1024`), ID-scoped removal, and isolated `:where` guard evaluation emitting `[:exagent, :coordination, :router, :predicate_error]` on exceptions/throws/exits.

- Added candidate `ExAgent.Coordination.Actors.Calendar`, an optional cron and
  time zone adapter for the `:next_fire` field of `Coordination.Actors`. It
  accepts five-field expressions, six fields with leading seconds and the
  usual nicknames except `@reboot`. It takes an IANA zone and an injectable
  clock and returns the first UTC instant strictly after the clock. The
  required `:fold` option (`:first` or `:second`) selects which occurrence of
  a repeated wall time fires. A wall time skipped by a forward transition fires
  once at the transition. Add the optional `{:crontab, "~> 1.2"}` dependency and
  configure an IANA time zone database. `new/1` raises `ArgumentError` when
  either is missing. Use `Actors.Calendar.scheduler(fold: :first)` as the
  runtime's `:next_fire`.

- Added candidate `ExAgent.Coordination.Actors` and `ExAgent.Coordination.Actor`
  for opt-in local supervision by key. Hosts using the previous example can
  supervise an `Actors` runtime, implement the actor callbacks, supply their
  calendar scheduler, and route slow work through the `:job` directive.
  Signals enforce a single deadline covering both admission and wait, preserve
  FIFO order, report saturation (`:busy`) and uncertain delivery
  (`:delivery_unconfirmed`), and hold each admitted ingress slot until the
  receiving actor consumes the message or exits. An admitted `:send` survives
  its sender. A live sender receives `:directive_failed` for an expired relay
  (`:timeout`) or a target that exits before acknowledging it
  (`:delivery_unconfirmed`). Queued calls and dispatches still require a live
  caller and time remaining. Job notifications bind to the admitted
  `ExAgent.Jobs` execution (unaffected by FIFO eviction or ID reuse, covering
  `:succeeded`, `:failed`, `:timeout`, `:cancelled`, store loss, and uncertain
  admission without enabling replay), preserve single-slot job chaining, retain
  pending delivery reservations until consumption or exit, and emit a single
  `:job_stop` on settlement. Invalid job directives report `:directive_failed`
  with reason `:invalid_job`. After a crash, reactivate the same key before job
  completion to receive the result. If the key is inactive at delivery,
  `:job_stop` reports `:undelivered`. Explicit stop retires the incarnation.
  Hibernation returns `{:error, :jobs_pending}` for unconsumed jobs. The actor
  discards a queued hibernation whose caller died or whose deadline passed.
  Once the save starts it may finish after a caller timeout. Activation and
  ingress see `:hibernating` through the closing PID's exit. Jobs and actor
  results remain volatile. The
  candidate reads and writes the v1 actor checkpoint envelope. Declarative Pod
  topologies, pre-warmed worker pools, and a wildcard/journaled signal bus were
  outside the initial supervision candidate.

- Added candidate `Actors.get_or_start/5`, `attach/3` and `detach/2`. Existing
  four-argument activations keep their on-demand lifecycle. To opt in, pass
  `restart: :transient` or a finite `idle_timeout:` and provide the checkpoint
  store. Supply the same policy on subsequent activations. With `attach: pid`,
  match `{:ok, actor_pid, attachment}`. Release the handle to allow idle sleep.
  Client exit releases it automatically. A crash restores the last checkpoint or
  the initial input within a per-key restart budget. A job that finishes during
  the recovery load can still be undelivered. Idle save errors keep the live
  state and retry. Orderly runtime shutdown attempts a time-limited checkpoint
  for eligible managed roots. The candidate `[:exagent, :actor, :checkpoint]`
  event reports the trigger and outcome of each completed write attempt.

- `ExAgent.Coordination.Actor` (candidate) adds the
  `{:publish, tag, bus, signal | [signal]}` directive. It publishes to a
  `Coordination.Bus` from a runtime task outside the handler, with the
  runtime `:timeout`. Its receipts return as the signal `:published`
  (`%{tag: tag, deliveries: deliveries}`), and failures return as
  `:directive_failed` with target `{:publish, tag}`. It counts in
  `:max_directives_per_signal`. At most `:max_pending` publications run per
  actor, and the next one reports `:busy`. Use it instead of calling
  `Bus.publish/3` from a handler: two actors that publish to each other that
  way block until the deadline.
- A `:transient` root recovered from its seed receives `:recovered` with
  `%{from: :input}` after `init/1`. Arm volatile calendar entries on both
  `:started` and `:recovered`.
- Telemetry (candidate) adds the ingress outcome `:parent_retired`,
  `kind: :publish` on `[:exagent, :actor, :directive_failed]`, and the
  `:job_stop` outcome `:unconfirmed`.

### Changed

- Partitioned `bin/check` caps each test VM at its share of the available
  CPUs, including when a shell profile sets Erlang scheduler flags.
  The gate records the partition runtime in `runtime.txt`.

- The root package now requires stock ReqLLM `~> 1.32.0`. Update your
  `:exagent` requirement if pinned to `~> 3.1.0` and run
  `mix deps.update exagent req_llm`. Buffered OpenAI Chat errors now report a valid
  `Retry-After` through `RequestError.retry_after_ms`, so fallback can skip
  a retry when the provider's delay exceeds the configured budget.
  The lock also updates complex to 1.1.0 and test-only ex_aws_auth to 1.8.0.

- **Corrections from the V1 review of the coordination candidates.** These
  change unreleased candidate contracts. The migration for each is below.
  - `Actors.stop/2` on a key that has crashed but still has pending job
    deliveries retires that identity and returns `:ok`, not
    `{:error, :not_found}`. A later actor for the key never receives the job
    result.
  - A start whose `init/1` raises, throws or exits returns
    `{:error, {:start_failed, %{callback: module, error: error}}}`. `error` is
    the exception module, `:throw` or `:exit`. The same shape appears in Bus
    receipts and in `:directive_failed`. It replaces the raw OTP reason, which
    carried the seed and the stacktrace. Match the new shape. A value thrown
    from `init/1` no longer becomes the GenServer's init return.
  - The configuration validated when the `Actors` runtime starts is
    authoritative. Only `:registry` and `:partition` are read from the struct a
    caller passes, so a struct rebuilt with `registry`/`supervisor` is enough.
    A different `:timeout`, store or budget in the caller's struct no longer
    has any effect. Calling a runtime that is not running raises
    `ArgumentError`.
  - A finite `:idle_timeout` without the runtime's `:checkpoint_store` raises
    `ArgumentError` in `get_or_start/5`, `Topology.reconcile/4` and
    `Bus.subscribe_actors/3`.
  - `Topology.reconcile/4` reports a live node with a different callback or
    lifecycle as a conflict, for example
    `%{expected: {:lifecycle, opts}, observed: {:lifecycle, opts}}`, and
    leaves the node alone. A node this call started whose adoption fails is
    stopped and reported under `failures`. If that stop is unconfirmed, it is
    reported under `uncertain` as `{:withdraw, :stop_unconfirmed}`. Adoption
    is checked against `:max_resources` only. A topology with no nodes stops
    the team and forgets it: use `expected_revision: nil` next time.
  - A `{:parent, signal}` relay is bound to the parent process. When another
    process holds the parent's key, the relay is rejected with
    `:parent_retired`.
  - When a job's watcher is lost, the actor receives `:directive_failed` with
    `%{target: {:job, tag}, reason: {:result_unconfirmed, job_id}}`, and
    `:job_stop` reports `:unconfirmed`.
  - A restored cron entry that cannot be armed stays in the calendar and in
    checkpoints. It is retried with a backoff from 1 s to 60 s.
  - Before saving for `hibernate`, idle or shutdown, an actor handles its
    own queued `:directive_failed` signals. When the idle timer fires, the
    actor answers queued attaches first.
  - `Signal.time` is converted to UTC. `Signal.child/4` raises
    `ArgumentError` for an explicit invalid `:correlation_id`, such as
    `false`. A router keeps any explicit non-nil route `:id` exactly,
    including `false`. `Bus.publish/3` raises `ArgumentError` for a signal
    whose envelope is invalid.

- `:start_source` with a different source ID starts the replacement before
  stopping the current source and keeps the current one if the start fails.
  With the same ID the current source still stops first; implement
  `validate/1` to protect it. Relays already admitted from a source that its
  owner stopped or replaced are discarded for the runtime timeout instead of
  reaching the owner (ingress outcome `:source_retired`).

### Documentation

- Added the [Keyed actors and teams](guides/actors.md) and [Signals, Bus,
  Journal and webhooks](guides/signals.md) guides, [Actor recipes](guides/recipes/coordination-actors.md), and the
  `exagent-actors` package skill (12 skills in total). The coordination guide
  now routes to these pages.
- Added the checkout-only `coordload32` qualification suite for coordinated
  jobs on direct Anthropic Haiku 5.5. It measures provider concurrency,
  cancellation at four boundaries, checkpoint recovery on private PostgreSQL,
  repeated workflow resume, process relay retirement and ten minutes of
  mixed traffic. [Cases and budget](../test/support/live_qualification/README.md#coordination-under-load-on-direct-anthropic-haiku-55)

- Added the checkout-only `stress32` qualification suite for the agent loop
  with direct Anthropic Haiku 5.5. Its receipts compare each Messages response
  with the host's accounting and record long-history restoration, retention,
  tool execution and stream cancellation. [Cases and budget](../test/support/live_qualification/README.md#agent-core-stress-on-direct-anthropic-haiku-55)

- Added the checkout-only `coord32` qualification suite for coordinated agents
  on Anthropic Haiku 5.5. Its seven cases cover keyed job delivery, topology,
  workflow resume, actor checkpoint recovery, bounded fan-out, tool errors and
  in-flight cancellation. Offline mode exercises the same paths with synthetic
  responses. [Runner and budget](../test/support/live_qualification/README.md#coordination-on-direct-anthropic-haiku-32)

- Documented [durable coordination of domain events](guides/recipes/framework-integrations.md#coordinate-a-long-lived-entity-from-domain-events) using host-owned entity state and Oban delivery, with ExAgent jobs and approvals for the steps that need an agent.
- Documented how to verify recovery after losing the host VM between the external commit and the local confirmation.
- Documented how the host reports a recoverable C7 review to the entity while it awaits resolution.
- Documented how a recovered shipment distinguishes a booking that may still be active from one that requires reconciliation.
- Included an offline supervisor example that routes results from background model work and declines admission when its job slot is full.

## [3.1.0] - 2026-12-04

ExAgent 3.1.0 is a strictly additive minor release over 3.0.0: all stable 3.0
APIs and `ExAgent.Store` format level `1` remain unchanged. It adds candidate
structured-output controls (`output_strict`, lenient repair across all
structured modes, compact prompted schemas, prompted unions, non-blocking
`output_checks`, dynamic `OutputSchema.Builder`, semantic `output_stream`
previews, `preview_request`), structured-output evaluation and optimization
(`Eval.output_checks/1`, `Eval.tool_sequence/2`, `Eval.budget/1`,
`Usage.cache_hit_ratio/1`, `Case.assert_stable_prefix/2..3`,
`mix exagent.qualify --suite structured_output`, `ExAgent.Optimize.reflect/3`),
per-run and guarded `Server` per-turn output overrides, declarative subagents
(`Coordination.subagent_tool/2`, bounded `history: :transcript`, volatile
relative `:max_depth`), and opt-in `strict_tools: true`.
See [Upgrade from 3.0 to 3.1](guides/migration.md#upgrade-from-30-to-31).

### Added

- **Provider-constrained function tools (candidate).** Opt in with
  `strict_tools: true` on the agent and check `Model.profile(model).strict_tools`.
  Tool-capable OpenAI and Azure Responses and the default Test profile declare
  support. Each Fallback leaf must qualify. Optional fields must already
  accept null. If a schema cannot project, configuration reports the tool and
  path. A late request error reports `{:unsupported, {:strict_tools, name, pointer}}`.
  Local validation uses the full declared schema. Frame 3 supports changing
  the policy on approval resume with the same logical inventory. Durable
  Composition and Flow reject it with `{:unsupported, :continuation_strict_tools}`.
  The default `false` preserves existing wire behavior and recordings. When
  opting in, record new fixtures and version a changed pinned root definition
  through the normal catalogue lock workflow.

- **Per-run and per-turn output overrides, Kino playground streaming, and check/cache observability (candidate):**
  - `ExAgent.run/3`, `ExAgent.run!/3`, `ExAgent.run_stream/3`,
    `ExAgent.preview_request/3`, and `ExAgent.Server` (`chat/3`, `send_message/3`,
    `regenerate/2`) accept seven candidate output override options (`:output`,
    `:output_mode`, `:output_repair`, `:output_schema_format`, `:output_strict`,
    `:output_stream`, `:output_checks`) outside the durable leaf option set.
    Passing `:output` resets the other six keys to `%ExAgent{}` defaults before
    applying call-supplied keys; omitting `:output` inherits remaining policies
    from the base agent. Rejected on durable runs (`ArgumentError`), durable or
    catalog `Server`s (`{:error, {:unsupported, :continuation_output_override}}`),
    and plain unguarded text `Server`s when requesting guarded structured output
    (`{:error, {:unsupported, :output_override_unguarded}}`).
    A live `Server.regenerate/2` source validates overrides before creating the
    branch. If the destination rejects an override, regeneration discards an
    eligible unused branch and reports the validation failure.
  - `KinoExAgent.playground/2` (`kino_exagent 0.2.0`) delegates to override
    options, adds `:tool` repair, `output_strict` + `wire_schema` preview, and a
    non-blocking `:stream` action (when `:cassette_path` is unset).
  - `ExAgent.Telemetry.metrics/0` adds `exagent.output.checks.count`,
    `exagent.output.checks.failed`, and `exagent.output.checks.error` tagged by
    `:mode`. `exagent_dashboard` displays per-conversation prompt-cache hit
    ratios via `Message.Usage.cache_hit_ratio/1` (`"unknown"` when unavailable,
    never averaging ratios across rows) while remaining strictly pull-only.

- **Declarative subagent catalog, bounded transcript delegation, and relative `max_depth` (candidate):**
  - `ExAgent.Coordination.subagent_tool/2` exposes 1–32 named specialists under
    one tool with a closed all-required `{"agent": enum, "prompt": string}`
    schema (`additionalProperties: false`, compatible with `strict_tools: true`).
  - `Coordination.delegation_tool/2` and `subagent_tool/2` add volatile
    `history: :none | :transcript` sharing `ExAgent.Handoff`'s bounded
    provider-neutral view and explicit attachment grants (`share_images`,
    `share_audio`, `share_file_references`, `max_history_bytes`), always
    preserving the subtask prompt intact and omitting in-progress tool calls and
    signed reasoning.
  - `ExAgent.run_child/4`, `delegation_tool/2`, and `subagent_tool/2` add
    volatile relative `max_depth: pos_integer()` enforced in `ExecutionScope`
    without changing `%ExAgent.UsageLimits{}` (tightest ancestor wins; counts
    Judge, Advisor and MCP children; returns `{:max_depth_exceeded, n}` in
    `run_child/4` and a model-visible `{:tool_error, ...}` in delegation tools).
    Volatile-only: rejected in durable continuations before the first model
    request (`:tool_continuation_binding_required` / `:continuation_max_depth`).

- **Reflective Pareto prompt and tool-description optimizer (candidate):**
  `ExAgent.Optimize.reflect/3` and `ExAgent.Optimize.Result` optimize one static
  `:instructions` string and/or user-owned `{:tool, name}` descriptions in
  memory (never writing to disk; excluding capability/skill/toolset/MCP tools)
  using a bounded Pareto frontier, functional `:rand` seeding, optional
  `validation_cases:` holdout, structured diffs, separate `target`/`reflection`
  usage accounting, and a `budget: [requests:, cost_cents:]` cap that stops with
  `:unknown_cost` whenever cost is unknown (`unknown != 0`), without altering
  `%Eval.Result{}` or published `Eval.Report` JSON v1.
  Keep training and validation case names distinct and set `:max_candidate_bytes`
  high enough for the current text of each selected parameter. Both checks run
  before evaluation.

- **Shared skill tools.** Identical tools shared by skills deduplicate even when
  one has passed through a `Toolset` operation that leaves its definition intact.

- **Provider-constrained structured output (candidate).** Set `output_strict: true`
  on `ExAgent.new/1` to constrain native output on OpenAI Chat, OpenAI Responses
  and qualifying Anthropic Messages models, or output tools on OpenAI Responses.
  `ModelProfile.strict_output_modes` advertises the modes. Fallback checks every
  leaf before dispatch. `ExAgent.preview_request/2..3` exposes `output.strict`
  and `output.wire_schema`. ExAgent validates the original schema with JSV and
  any Ecto changeset and preserves returned nulls. OpenAI Responses refusals
  exposed by ReqLLM report `{:unsupported, :refused_output}` under strict output.
  Frame 3 root and delegate runs bind the option in the output policy. The
  default `false` preserves existing fingerprints, cassette keys and wire
  behavior. To resume a paused strict run after rolling back to `3.0.0`, restore
  the strict-capable release and the same agent definition. `3.0.0` rejects the
  resume with `:continuation_output_changed` before changing the record.
  Composition and Flow durables reject the option with
  `{:unsupported, :continuation_strict_output}`.

- **Lenient structured output repair and Ecto field aliases (candidate).** Opt in
  with `output_repair: :lenient` on `ExAgent.new/1`. For completed `:prompted`
  and `:native` answers, lexical repairs include UTF-8 BOM, one initial
  `<think>…</think>` block, unique object extraction, Markdown fences, comments,
  trailing commas, raw `\n`/`\r`/`\t` in string values, and bounded interior
  quotes verified against string schema properties. Object keys require valid
  JSON escapes. A leading `<think>` block requires a closing tag and a valid
  object in the suffix. The history retains the raw text.
  All structured modes support schema-aligned numeric and boolean strings,
  single-value arrays, unambiguous ASCII case/trim enum matching, and Ecto
  `exagent_field_aliases/0` key remapping. Output tools align the decoded map
  after it passes R1.2, including named branches and `Output.function/4`.
  Function tools and free-text union branches follow their usual paths.
  History and spans use original call arguments. A collision or an aligned
  value that fails JSV or Ecto preserves the strict result. Host validators
  and guardrails still run on accepted schema data. Exposes candidate receipt `Result.output_repair`
  (`%{kinds: [...], repair_version: 1}` or `nil`), candidate Telemetry event
  `[:exagent, :output, :repaired]` (content-free, with run lineage), and counter
  metric `exagent.output.repaired.count` tagged by `:mode` in
  `ExAgent.Telemetry.metrics/0`. Supported in volatile runs, Frame 3 root/delegate
  continuations and `ExAgent.Catalog`; rejected in Composition (Frame 10) and
  Flow (Frame 11).
- **Compact prompted output schemas and prompted unions (candidate):** opt-in
  `output_schema_format: :compact` on `ExAgent.new/1` for `output_mode: :prompted`
  (default `:json_schema` keeps byte-identical 3.0.0 instructions and retry text).
  Renders a deterministic TypeScript-style schema with required/optional markers,
  enums, arrays, nested objects, `format`, numeric/length bounds, exclusions,
  patterns and field descriptions while keeping JSV and Ecto as the validation
  authority. Non-representable shape keywords (`$ref`, `allOf`, `oneOf`,
  `if`/`then`/`else`, `dependentSchemas`, `patternProperties`, `prefixItems`,
  draft-7 tuple `items`/`additionalItems`, `contains`) raise `ArgumentError` at
  construction. `output_mode: :prompted` now also accepts lists of two or more
  structured schemas using an explicit single-key branch envelope
  (`{"<branch>": {...}}`), selecting `Result.output_name` in O(1) without guessing
  unlabelled objects. Supported in volatile runs, Frame 3 root/delegate
  continuations and `ExAgent.Catalog`; rejected in Composition (Frame 10) and
  Flow (Frame 11).
- **Frame 3 durable output policy binding without bumping Store format:**
  `ExAgent.Store` remains at format level `1` (no table-wide upgrade lock). When
  an agent enables non-default candidate output policies (`output_strict: true`,
  `output_repair: :lenient`, `output_schema_format: :compact`, or lenient Ecto
  field aliases), Frame 3 binds a `"policy"` block inside the persisted
  `output_descriptor`. Default `3.0.0`
  agents produce byte-identical descriptors, fingerprints and catalog locks.
  Migration / rollback note: rolling back an application to `3.0.0` while a Frame 3
  run with a non-default output policy is paused fails closed on resume with
  `{:error, :continuation_output_changed}` without mutating the stored record;
  deploying `3.1.0` again resumes cleanly.
- **Non-blocking `output_checks` (candidate):** opt-in
  `output_checks: [{name_atom, fun/2 | {:pure, fun/1}}]` runs soft checks after
  `output_validators` and output guardrails, before final commit (preserving
  deadline and cancellation checks before acceptance). Checks return `:ok` or
  `{:fail, message}` (other returns, exceptions and `ModelRetry` record
  `%{status: :error, message: ...}` bounded to 512 UTF-8 bytes). Exposes live-only
  verdicts in `Result.output_checks` (`nil` when empty or on restored results) and
  counts in `[:exagent, :output, :checks]` with `failed_checks` and `error_checks`
  metadata listing names in declaration order. Supported in volatile
  runs, Frame 3 root/delegate continuations (re-run on unfinished response cursor
  recovery) and `ExAgent.Catalog` (folded into the catalog fingerprint when
  non-empty); rejected in Composition (Frame 10) and Flow (Frame 11).
- **Dynamic runtime schema builder (candidate):** `ExAgent.OutputSchema.Builder`
  provides a pure, immutable JSON Schema map builder (`new/0`, `from_schema/1`,
  `put_field/4`, `drop_field/2`, `put_enum/3`, `add_enum_values/3`,
  `put_description/3`, `build/1`, `build!/1`) with nested and nullable path edits,
  JSV preparation and the 64 KiB schema ceiling. `put_field/4`, `put_enum/3`
  and `add_enum_values/3` raise `ArgumentError` on enum values outside the
  field's declared type. Use `nil` for nullable fields only.
- **Semantic structured streaming controls and lenient streaming previews (candidate):**
  opt-in `output_stream: [stream_text_fields: [...], not_null: [...]]` streams
  plain top-level string fields mid-value (stopping safely before incomplete JSON
  escapes and UTF-8 boundaries) and withholds `:output_partial` events until listed
  `not_null` fields are complete and non-null, without changing `Event`, `Server`
  or `Chat` event shapes. Prompted `:lenient` streaming previews share the prefix
  scanner with `OutputRepair`, select prompted union branches from the outer
  envelope key and wait for the first `</think>` if a leading block is open.
- **Field descriptions on Ecto output schemas (candidate):** optional
  `exagent_field_descriptions/0` convention on `embedded_schema` modules (and
  embedded child schemas), validated at construction and reflected as JSON Schema
  `"description"` across `:tool`, `:native`, `:prompted` and `:compact`.
  Migration note for durable hosts: adding or changing descriptions alters the
  derived schema fingerprint (`continuation_output_changed` / `mix exagent.catalog.lock`).
- **No-IO request preview and Livebook playground (candidate):**
  `ExAgent.preview_request/2..3` renders projected instructions, system parts,
  messages, output configuration, `skipped_hooks`, pre-wire `projection_bytes`
  and `estimated_tokens` (`:bytes_div_4`) using the same pure projection path as
  the run loop, without calling models or consuming budgets/quotas (distinct from
  streaming `:output_partial` previews). `kino_exagent` 0.2.0 adds
  `KinoExAgent.playground/2` for side-by-side `:json_schema` vs `:compact`
  previews (including prompted unions and `OutputSchema.Builder` schemas),
  raw-to-repaired inspection with `output_name` and `output_checks`, `Eval.Case`
  export and optional `ExAgent.Fixture` recording.
- **Structured-output evaluation, cache hit ratio, prefix stability and qualification suite (candidate):**
  - `ExAgent.Eval.output_checks/1` scores `Result.output_checks` verdicts by name
    (`:only`, `:require_present`); `ExAgent.Eval.tool_sequence/2` asserts called tool
    order (`:exact | :in_order | :any_order`); `ExAgent.Eval.budget/1` checks
    `:requests`, `:tool_calls` and `:cost_cents` while treating unknown cost as a
    failure (`unknown != 0`).
  - `ExAgent.Message.Usage.cache_hit_ratio/1` returns `{:ok, float()} | :unknown`
    according to `"input_semantics"` (`"inclusive"` vs `"exclusive_cache"`) without
    altering `%Message.Usage{}`, `%Eval.Result{}` or the published v1 `Eval.Report`
    JSON format.
  - `ExAgent.Case.assert_stable_prefix/2..3` checks offline with `Models.Test` that
    repeated runs produce identical first projections and consecutive steps preserve
    `:system`, `:tools`, `:output` and `:history` prefixes, reporting the first
    diverging request and section.
  - `mix exagent.qualify` adds opt-in `--suite structured_output | all` (default
    `protocol` keeps exact 3.0.0 behavior and JSON v1 keys) exercising a 5-schema
    matrix across applicable modes, formats, repair and strict decoding with
    explicit `:not_applicable` rows, adjusted consent limits and `--json` receipts.

### Maintenance

- Updated the checkout locks to JSV 0.28.3 and, where used, Ecto and Ecto SQL
  3.15.0, Igniter 0.9.0, OpenTelemetry API 1.5.1, llm_db 2026.11.6,
  lazy_html 0.1.16, ex_aws_auth 1.7.0 and tls_certificate_check 1.37.0.
  The ExAgent dependency requirements are unchanged.
- When resolving JSV 0.28.2 or newer on OTP 28+, review JSON Schema patterns
  that relied on `\d`, `\w` or `\b` matching Unicode. Use explicit Unicode
  properties when needed. Ecto 3.15 counts codepoints by default in
  `validate_length/3`. Pass `count: :graphemes` to retain the earlier behavior.
- The candidate Ash integration requires Ash 3.39.1 or later in the 3.x
  series for upstream authorization fixes. Its checkout locks yaml_elixir
  at 2.13.0 for the upstream YAML fix.
- Retired the local Unicode length workaround. Stock JSV counts codepoints in
  both supported drafts. Its diagnostic includes the bound and actual length;
  match on the public `keyword` string (`"minLength"` / `"maxLength"`), and
  refresh any 3.0.0 `ExAgent.Fixture` cassette containing a length-rejection
  retry with `mode: :record_missing`.
- Added a weekly and manually triggered maintenance workflow for Hex audits,
  dependency update reports and the offline ReqLLM main canary.
  [Maintenance guide](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/development/maintenance.md) · [Workaround ledger](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/development/dependencies.md#ledger-de-retirada-de-workarounds)

## [3.0.0] - 2026-11-28

ExAgent 3.0.0 expands durable OTP execution with persisted approvals, deferred work
and explicit effect reconciliation. It defines stable and candidate API tiers and
unifies PostgreSQL installation and upgrades in migration 1.
See [Upgrade from 2.x to 3.0](guides/migration.md#upgrade-from-2x-to-30) before
switching writers.

- Documentation is reorganized into two dedicated HexDocs tracks: concise,
  example-first human guides starting with
  [Mental model and architecture](guides/mental-model.md), and an LLM-optimized
  track (`docs/guides/agents.md`, `usage-rules.md`, 11 package skills under
  `usage-rules/skills/`, dense contract references under `docs/guides/llm/`,
  `llms.txt` and single-fetch `llms-full.txt`).

- The README's typed output example runs offline. Doctor names the credential
  variable and qualification command and ends its text report with a summary.
  Run `mix exagent.qualify --help` for the qualification task's usage.

- ReqLLM can correct an invalid tool envelope when every call contains a
  complete JSON object with unique keys and stock reports no argument error.
  The whole batch is blocked and each call receives a retry notice. The
  run uses its existing tool or output retry budget. Frame 3 persists the
  correction with the original argument shapes. With no correction budget
  left, or in Frame 10/11, the request fails with `:invalid_tool_arguments`
  and emits a request exception before `on_model_request_error`. Live
  capabilities can recover from that failure.
  [Migration](guides/migration.md#account-for-tool-envelope-retries)

- `:chat_tools_v1` preserves plain thinking in buffered and streamed responses
  and omits it from subsequent requests. Read `Part.Thinking` or
  `:thinking_delta` for display. Ollama, LM Studio and vLLM use stock inline
  resolution for deployment IDs absent from LLMDB. Local adapters store the
  resolved model. Read its ID through `Model.model_name/1`. `qualify` allows
  up to 2,048 output tokens for ordinary Chat cases and requires invalid argument
  evidence at zero effects for the truncation case.
  [Local models](guides/models-and-limits.md#local-models)

- Supervised recovery with `:on_ready` can deliver an initial Frame3
  conversation revision when the request committed and its first claim
  was interrupted. `Server.resume/3` verifies that revision and acquires a
  new claim before executing. Existing recovery callbacks can authorize it
  through `:resume` and schedule the same exact reference.
  [Failed saves and recovery](guides/durability-and-approvals.md#handle-a-failed-save)

- PostgreSQL installations and 2.x upgrades use unified migration 1.
  `Store.Postgres.migrate/1` and `migrate/2` replay legacy host migrations.
  Doctor's `--check-store` detects missing recovery and timer indexes on empty
  tables. [PostgreSQL upgrade](guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

- Persisted delegation preserves the bounded cause of a child tool rejection
  confirmed before dispatch, including `{:store_migration_required, 7}`.
  An unconfirmed effect or open deferral in the subtree keeps
  `:execution_uncertain`. Inspect the journal for the remaining work.
  [Timer migration and error handling](guides/migration.md#schedule-durable-timer-deferrals)

- The generated Phoenix chat, background agent and approvals inbox use
  `Catalog.cast/1` and `Store.namespace/1` to work with opaque runtime values.
  The checkout checks the four Mix projects with Dialyzer, and `gen-live`
  runs Phoenix's `mix precommit`, Dialyzer and Credo on the generated host.

- `profile: :auto` selects `:chat_tools_v1` for Ollama, LM Studio, vLLM,
  Groq, DeepSeek, Mistral and xAI Chat Completions. Stock ReqLLM 1.31.0
  loopback fixtures verify the mandatory tool argument envelope, parallel
  call identity and SSE terminal. Ollama runs key-free and can resume
  persisted approvals. Cerebras stays on `:text_v1` because stock rewrites
  the wrapped schema.
  [Migration](guides/migration.md#use-tools-on-more-chat-completions-providers)

- `bin/check --chaos-long` now includes a 20-minute soak of the generated
  chat, background jobs and approval inbox on three VMs with PostgreSQL
  and Models.Test. `bin/soak` also supports longer runs with a dated
  resource report and an independent effect journal.

- The maintainer scorecard covers twelve blind consumer tasks, including
  generated apps, write recovery, MCP approvals, a PostgreSQL upgrade from
  the published 2.3.0 TAR and an Ollama tool call over loopback. The offline
  scorer grades the first submission for each task. The trial preflight
  compiles and runs a C program inside the sandbox.

- The approvals guide provides an executable policy that filters self-grants
  before inbox listing and signed-link lookup. The tools skill shows
  `Tool.new/1` with a required argument and `parameters_json_schema:`.

- The approvals generator checks the chat decision guard and notifier hooks
  before installing the inbox. The generated inbox skips pages without
  pending requests and supports named Oban instances for background workers.
  [Migration](guides/migration.md#enable-a-separate-reviewer-for-generated-chat)

- `Continuation.supply_result/4` rejects results that exceed the paused
  return slot, the projected checkpoint budget, or the journal limit.
  The same request remains open for a smaller result.
  [Migration](guides/migration.md#handle-deferred-result-retention-errors)

- The failed-turn capture guide describes which diagnostic bodies survive
  a history reset. A new turn or subject erasure clears the old journal
  when C7 allows it.
  [Retention](guides/durability-and-approvals.md#reset-history-after-a-failed-turn)

- `Eval.run/3` now suggests `ExAgent.new(model: model)` when its target is
  invalid. Missing-option errors from `Continuation.decide/4` list the
  missing keys and link to the migration guide. The run-ID diagnostic
  points approval and denial callers to `Continuation.pending/2`.
  [Eval targets](guides/testing.md#score-a-set-of-cases) ·
  [Approvals and continuation administration](guides/migration.md#approvals-and-continuation-administration)

- `profile: :auto` enables tools and streaming on Azure OpenAI Chat and
  Responses and on Vertex AI Gemini and Claude. The existing profiles
  use stock credentials and bind the deployment or project and region.
  All four routes pass `mix exagent.qualify` in loopback and are pending
  live G3 qualification.
  [Migration](guides/migration.md#enable-azure-openai-and-vertex-ai-tools)

- R1.2 requires a complete, non-empty JSON envelope whose only field is an
  `"arguments"` object. An invalid envelope blocks the entire tool batch.
  Stock ReqLLM 1.31.0 preserves the original argument string on buffered
  OpenAI and Azure Responses, where ExAgent rejects duplicate keys. The
  other tested routes normalize duplicates to their first occurrence.
  Use buffered Responses when your application requires duplicate-key
  rejection at the wire boundary. [Argument envelope](guides/models-and-limits.md#tool-argument-envelope)

- `profile: :auto` enables tools for Bedrock Claude models with catalogue
  tool capability through InvokeModel and its AWS EventStream route.
  Claude Haiku 4.5 passed all seven loopback qualification cases and
  approval and resume on ETS and PostgreSQL. Converse remains on
  `:text_v1` because stock can merge parallel calls and lose execution
  ownership. Live G3 qualification is pending for InvokeModel.
  Bedrock instances with `api_key:` require `provider_options: [region: region]`.
  Use the original region when resuming an InvokeModel continuation.
  [Migration](guides/migration.md#enable-tools-on-bedrock-claude)

- Generated PostgreSQL hosts supervise cleanup of expired finite erasure
  fences and retired ordinary Jobs admissions. New job IDs use an opaque
  format that can be compacted into a durable expiry watermark. A live
  conversation owner can resume an exact ready revision once the Store
  supersedes its interrupted Writer checkpoint. The generated resume worker
  cancels with `:checkpoint_pending` after 15 minutes from job insertion
  and emits checkpoint expiry telemetry.

  `ExAgent.Store.Postgres.Maintenance` exposes the stable supervisor child
  used by generated hosts. Unified migration 1 installs partial indexes for
  finite tombstones, fork links and retired Jobs. The child pages through fork
  links, backs off on empty passes and emits failure telemetry. Doctor checks
  the indexes. Recreate schemas installed by an unpublished 3.0 build.
  [Migration](guides/migration.md#apply-postgresql-retention-and-resume-recovery)

- Candidate `mix exagent.gen.approvals` generates an authenticated Phoenix
  inbox for pending approvals, deferred results and MCP inputs. A separate
  reviewer decides at an exact revision and the existing Oban worker
  resumes the run. Cards show the policy rule, budget holds and delegation
  path. Signed links open requests and decisions use LiveView submissions.
  [Setup](guides/getting-started.md#generate-an-approvals-inbox) ·
  [Migration](guides/migration.md#enable-a-separate-reviewer-for-generated-chat)

- Candidate `mix exagent.qualify` checks the deployed model's tool
  round trips, streaming, typed output, truncated arguments, cancellation
  and usage with stock ReqLLM. The task asks for consent before model IO
  and reports HTTP attempts and an estimated cost ceiling in text or JSON.
  The `--base-url` prompt explains that the endpoint receives configured
  provider credentials. Use HTTPS for overrides outside loopback.
  [Usage](guides/troubleshooting.md#qualify-a-model-endpoint)

- The chat, background agent and approvals generators can load temporary
  Igniter through the `igniter_new` archive after `igniter.install --chat`.
  The commands retain the host's ExAgent dependency source.
  [Setup](guides/getting-started.md#generate-a-phoenix-chat)

- Candidate `retain_failed_turn: true` keeps bounded C7 diagnostic evidence
  for failed root agent turns. Eval capture can reproduce an output guardrail
  rejection or confirmed tool failure offline. Missing bodies identify the
  affected prompt, reply or return and the reason it is unavailable.
  [Migration](guides/migration.md#capture-failed-agent-turns)

- The coding skills resolve guides from the installed ExAgent dependency
  root. The installation guide shows how to test the core, dashboard and
  Ash candidates together from local Hex TARs.
  [Local candidates](guides/getting-started.md#try-local-release-candidates-together)

- The Hex package includes eight ExAgent coding skills under
  `usage-rules/skills/` alongside `usage-rules.md`. UsageRules 1.3.1 can
  sync the published skills and rules into a consuming app.
  [Sync guidance after an upgrade](guides/migration.md#sync-coding-agent-guidance)

- Candidate `exagent_ash` 0.1.0 adds `ExAgentAsh.tools/2` for public actions
  from a domain or an explicit list. It requires approval for writes by
  default. Ash policy denial and invalid write input detected before execution
  return a confirmed tool error. On resume, the host supplies the approved
  continuation's original tenant and an authorized Ash actor.
  `mix igniter.install exagent_ash` composes the PostgreSQL Store migration
  in an AshPostgres host. The package check runs approval across a VM restart
  and policy denial from both Hex TARs.
  [Migration](guides/migration.md#offer-ash-actions-with-durable-approval)

- Candidate `mix exagent.gen.agent Name` generates a background agent with
  typed output, a reviewed write, run limits, a replayable offline Eval and
  an Oban worker that recovers through C7. The deployment lock accepts
  multiple background definitions and preserves the chat entry.
  [Setup](guides/recipes/continuation-jobs.md#generate-a-background-agent) ·
  [Migration](guides/migration.md#adopt-a-generated-background-agent)

- C7 groups its Store reducers by transition phase and its frame code by
  delegation, cursor restoration and workflow validation.

- Frame3 delegates can pause for approvals, deferred results and MCP forms
  through the root inbox. The candidate `:delegation_path` identifies the
  requesting child in pending items, authorization targets and Chat events.
  Recovery authorizes child timer wakes with the child's definition and
  policy. Resuming a bound delegation rechecks its current permissions,
  approval and call binding without repeating preparation hooks. Revoking
  the delegation closes an attempt with an unfinished child as
  `:execution_uncertain`.
  AG-UI keeps the child's activity ID across the pause and resume. Existing
  Store level-1 records remain readable.
  [Migration](guides/migration.md#resolve-pauses-in-delegated-frame3-runs)

- Candidate `mix igniter.install exagent --chat` installs Oban when needed,
  generates `/chat`, supervises Recovery and records the initial catalogue
  lock. The starter uses Models.Test by default. `bin/ttfa` times a fresh
  Phoenix app through approval and resumption in a second VM and runs in
  `gen-live` with a five-minute warm-cache limit.
  Generated review forms keep their issued request across view refreshes
  while the approval binding and available decisions still match.
  [Setup](guides/getting-started.md#generate-a-phoenix-chat) ·
  [Migration](guides/migration.md#update-a-generated-phoenix-chat)

- Candidate `Tool.CodeMode` checks the entire program against the current
  tool offer before dispatch and refuses tools that require durable
  deferrals. Intermediate values needed by bindings share the effective
  tool-return byte cap. Nested events, telemetry and spans correlate every
  admitted call with its program, step and declared effect. Use ordinary
  tool rounds for persisted approvals and recovery.
  [Migration](guides/migration.md#set-tool-heap-thresholds-and-adopt-code-mode)

- Candidate `Chat.SSE` accepts host-owned turn dependencies and permissions.
  Snapshots restore eligible drafts, C7 controls and observed activity.
  Replay carries public approval, deferral and activity identifiers.
  Candidate `Chat.AISDK` adds native tool and approval parts, opt-in
  reviewed reasoning, finish reasons and qualified message metadata.
  On C7 resume, pass the preceding pause cursor as `:resume_after` and
  replay from the first attempt. The rebuilt message keeps earlier tool
  results and approvals. Refresh the chat snapshot if the run prefix expired.
  [Migration](guides/migration.md#consume-the-candidate-chat-streams)

- Media, embedding and rerank tools preserve unknown usage on unconfirmed
  provider requests. A run with measured model tokens and an unconfirmed
  tool request reports partial usage.
  [Migration](guides/migration.md#preserve-non-token-media-usage)

- Stabilized native OpenTelemetry, Catalog, Chat, Chat.Reader, Chat.InputForm,
  Guardrail, DeferredCall, Recovery and its Policy, Budget and its adapters,
  and subject erasure and inventory. `Continuation.adopt/4`, `census/2` and
  `reconcile_tool/4` follow stable SemVer. Candidate extensions include
  scheduled follow-ups, Chat activity, native OTel metrics and service tier,
  and budget thresholds and attribution.
  [Support](guides/support.md#api-stability)
- `Chat.Reader.admission/5` returns `{:error, :idempotency_conflict}` when a
  receipt belongs to another request ID. `Chat.InputForm.responses/3`
  returns `{:error, :invalid_mcp_input}` for a malformed projection.
  [Migration](guides/migration.md#use-the-stable-operational-apis)

- The offline approval notebook crashes the original Server after persisting
  the edited approval. A new owner resumes the same run and verifies one
  publication after duplicate delivery. It shows token usage and estimated
  spend with an ETS Budget. The candidate `kino_exagent` package includes
  Hex metadata and a packaged notebook check.
  [Livebook walkthrough](guides/durability-and-approvals.md#choose-what-must-survive)

- The candidate run inspector in `exagent_dashboard` shows turns, model
  attempts, tools, approval actors and reconciliation receipts. Candidate
  `Continuation.get/3` option `:timeline` reads the projection from one
  revision, with qualified usage and optional redacted history.
  Frame3 child pauses include their delegation path and the retained state
  of approvals, deferred calls and MCP forms. Bound resolution receipts
  keep a deferred pause visible after the tool result replaces it.
  Candidate `:inspector_actions` opts in to forking from saved turns and
  exporting a supported root-only C7 run as a redacted Eval case and
  cassette. Both actions reject unconfirmed effects in the selected run,
  including in a child. The host authorizes the selected Store and namespace.
  [Migration](guides/migration.md#enable-the-run-inspector)

- Candidate `mix exagent.eval.capture --run ID --suite NAME` and
  `Eval.Capture.from_run/3` export an authorized, settled C7 agent turn to
  a redacted Eval case and cassette. The test harness uses an isolated
  ETS Store, recorded review decisions, TestModel and strict tool substitutes.
  Replay discovers captures in the suite's fixture directory. Captured usage
  retains unknown dimensions and qualified subtotals.
  [Set up capture](guides/testing.md#capture-a-persisted-turn-for-ci)

- `mix exagent.upgrade` pins rollback to the prior unified version found in
  the selected Repo's migration files. An upgrade from 2.x rolls back to 0
  and preserves the legacy tables. Check the pin in any pending migration
  generated by an earlier candidate. The task reminds 2.x hosts with C7
  journals to rebuild and verify run headers on each enrolled Store table
  after `mix ecto.migrate`. Complete the backfill before starting Recovery
  or relying on run pages and the catalogue census.
  [Migration](guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

- Doctor reports the backfill action when a run header is missing. For custom
  Stores whose summaries omit saved version references, `Continuation.census/2`
  counts those records as `:unclassified` and Doctor reports incomplete coverage.
  [Catalogue census](guides/durability-and-approvals.md#deploy-with-open-continuations)

- **PostgreSQL and stored formats for 3.0.** Upgrade from 2.3.0 or 2.2.x
  with `mix exagent.upgrade`. Keep the published migrations. The generated
  migration installs the complete unified schema v1 and rolls back to 0,
  preserving the adopted tables and their data. Unified version 1 reserves
  `exagent_follow_ups` for scheduled follow-ups. 3.0 starts with Store write
  level 1, JSON report and cassette v1, run header v1, indexed admission
  watermark v1 and job notice v1. Published permissions and approvals remain
  readable. Argument-based permissions use policy v2. Recreate PostgreSQL
  schemas from 3.0 development, replace their unpublished migration pins,
  regenerate their reports and record their cassettes again.
  [Migration](guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

- URL permission rules with DNS or IPv4 hosts now identify `{:idna, "~> 8.0"}`
  when the optional dependency is absent.
  [Migration](guides/migration.md#use-structured-permission-comparators)
- Candidate `ReqLLM.Maintenance.start_link/1` raises `ArgumentError` for
  invalid configuration and accepts a local atom as `:name`. It registers
  under the module by default. [Migration](guides/migration.md#validate-reqllm-maintenance-at-startup)

- The release gate reports metadata, companion dependency and Hex TAR
  blockers together. Local preparation now requires the verified Elixir
  and Hex toolchain. RC tags can run the GitHub checks and retain preview
  artifacts. Stable GitHub releases trigger Hex publication.
  [Release procedure](https://github.com/akorda-software/exagent/blob/main/docs/development/releasing.md#lanzar-la-versión-oficial)

- The Server delegates turn admission, lifecycle, event delivery and
  persistence to internal modules behind its existing API.

- `Classifier.NxServing` accepts optional Nx `~> 0.5 or ~> 1.0`. Its
  constructor raises `ArgumentError` with installation instructions when
  Nx is absent. Local serving tests cover batching, deadlines and bounded
  results.
  [Migration](guides/migration.md#adopt-decision-classifiers)

- Candidate Media cancels its local ReqLLM worker with the tool, inherits
  run quota, and preserves HTTP 5xx and lost responses as unconfirmed
  effects. Media and Embeddings apply HTTP 429 cooldowns to their bucket.
  Media adds redacted request Telemetry and OpenTelemetry with qualified
  usage and cost. `Media.Images.image()` replaces the separate
  `Media.Image` struct with an item map.
  [Migration](guides/migration.md#update-media-calls-from-earlier-30-candidates)

- The continuation writer groups claims, checkpoints, effects, workflow
  steps and follow-ups in internal modules. The MCP client groups
  catalogue discovery, tool calls and transport requests in internal modules.

- Generated chat adoption fixes. With `child_events: :all`, a C7 Server
  reports the candidate lifecycle of each executed delegate. A
  `projection: :chat` page restores the transcript, cursors and active
  root run ID so later events can settle the view. With the default
  `include_draft: false`, drafts start empty at the page's cursor.
  `include_draft: true` also restores any eligible answer and commentary
  drafts up to that cursor and reports whether a checkpoint is pending.
  [AG-UI recipe](guides/recipes/framework-integrations.md#serve-ag-ui-from-phoenix)
- AG-UI identifies each `exagent.child_run` activity by `exagent:child:`
  followed by the unpadded Base64url encoding of the child run ID.
  With `child_events: :all` on resume, a replacing snapshot updates the
  paused activity. If you saved activities with the former per-attempt
  IDs, rekey them from `content.runId`.
  [Migration](guides/migration.md#render-ag-ui-activity-and-summaries)
- Candidate `Tool.FollowUp.tools/2` can build catalogue descriptors from
  an unscoped ETS or PostgreSQL Store. Execution still requires the
  conversation's scope. The generated chat recipe binds Recovery delivery
  to the host's per-turn permissions and shows the saved `JobNotice` topic.
  [Follow-up recipe](guides/recipes/framework-integrations.md#schedule-follow-ups-in-the-generated-chat)
- The erasure receipt's candidate `:follow_ups` field lists the sorted
  IDs removed by the fence. Read it alongside `:jobs`, which reports the
  job associations passed by the host.
  [Migration](guides/migration.md#erase-a-conversation-by-subject)

- Wave 33 QA fixes. Scheduling follow-ups from any job notice turn
  requires `:allow_chaining`. A follow-up refused before dispatch is
  visible as a failed turn and releases the conversation for new sends.
  The host can abandon a failed follow-up with an unconfirmed model
  request by its run ID.
  [Follow-ups](guides/migration.md#enable-scheduled-follow-ups)
- Search bridge honors request capability filters on deferred tools.
  `--min-pass-all` replaces the implicit pass-rate threshold when passed
  alone. A stream guardrail suppresses AG-UI reasoning summaries.
  [Bridge](guides/tools-and-output.md#keep-tool-declarations-fixed-with-bridge-mode) ·
  [Eval](guides/migration.md#read-reliability-and-simulated-turns-in-eval-reports) ·
  [AG-UI](guides/migration.md#render-ag-ui-activity-and-summaries)

- Candidate `Tool.Search.new/1` accepts `mode: :bridge`. Search, describe
  and call stay in the offered tool list while discoveries arrive. The
  inner tool retains its argument schema, permissions, identity and effect
  in events, persisted approvals and Chat.
  [Bridge mode](guides/tools-and-output.md#keep-tool-declarations-fixed-with-bridge-mode)

- Candidate Eval reports publish pass@k and pass^k by case and suite.
  `mix exagent.eval --min-pass-all` gates the largest shared `k`.
  `Eval.tool_arguments/1` grades observed arguments field by field.
  `Eval.Simulator` plays the user in a bounded scenario. Record and
  replay both roles in one cassette. Report JSON includes reliability
  and simulated-user usage.
  [Migration](guides/migration.md#read-reliability-and-simulated-turns-in-eval-reports)

- Persisted resumes reuse the history decoded during snapshot validation
  and release temporary journal allocations before dispatch. Frame3
  writers compact their heaps after tool and model intent admission.

- Candidate scheduled follow-ups let a conversation keep accepting messages
  until a new, budgeted turn is due. Recovery restores its owner and dispatches
  a job notice by reference. Subject inventory and cancellation cover pending
  jobs. PostgreSQL uses unified migration 1.
  [Migration](guides/migration.md#enable-scheduled-follow-ups)

- Wave 32 QA fixes. Budget operations on SQL Sandbox Repos bypass local
  admission so the lock owner can write again. Budget checks for an explicit
  Repo transaction before handing a PostgreSQL write to a task. The catalogue
  lock task redacts nested argument strings and omits exception terms. Unpinned MCP
  clients accept explicit `connect_on_start: false`. Recovery can deliver a
  timer's ready revision again, including after a failed queue insert.
  The generated chat gives pending approval and input priority in the
  paused turn label. [Sandbox testing](guides/testing.md#settle-a-development-budget) ·
  [Timer delivery](guides/migration.md#schedule-durable-timer-deferrals) ·
  [Generated chat](guides/migration.md#update-a-generated-phoenix-chat)

- The catalogue lock task reports callback failures with their exception
  type and message. The deployment guide covers replacing a draft lock
  before the first deployment. A supervised pinned MCP client can verify
  its peer on startup with candidate `:connect_on_start`.
  `Recovery.sweep/2` counts an applied timer independently of delivery
  through `:on_ready`. Candidate `deftool/3` accepts `:effect` and
  `:requires_deferral`. A nil output points to `:text` or an output schema.
  The guides show TestModel spend settlement, timed reminders and erasure
  of host records for a conversation family.
  [Migration](guides/migration.md#update-adoption-checks-and-fixtures)

- Recovery authorizes an expired claim from the journal it already checked
  against the candidate page. PostgreSQL can reuse the indexed page
  statement while sampling the database clock on each execution. The Store
  still checks the lease and revision and returns the original receipt on
  replay.

- PostgreSQL spend writes wait before checkout and reuse the prepared
  reservation statement. Subtotals that fit their hold use only the
  receipt row lock. Stream guards reuse delta tuples in the current window
  and batch SHA-256 updates across small approved windows.

- Wave 31 QA fixes. AG-UI can commit client answers while timers and
  host-owned deferrals remain pending. Regeneration releases unused
  destinations after a confirmed refusal. A full family reports
  `:fork_limit` in the API and generated LiveView. An authorized host can
  call candidate `Conversations.discard_fork/2` to reclaim an unused slot.
  A settled snapshot-only prefix can carry earlier unknown tool returns.
  PostgreSQL checks the timer index before dispatch and protects open
  timers during downgrade. Doctor reports stranded waits and the Budget
  writer's v2 requirement. Command comparators reject Unicode separators.
  [Migration](guides/migration.md#apply-the-wave-31-qa-fixes)

- Use the candidate `:catalog` option for Server startup, approvals,
  model effect reconciliation, retries and the durable Jobs worker macro.
  Edited Server approvals can use the configured catalogue to resolve the
  saved tool. The generated input lookup reports the missing saved
  definition reference. Remove the reserved ReqLLM `:speed` option.
  Spend ledger pages return `:items` and `:cursor`. Budget events use the
  `[:exagent, :usage_limits, :budget]` prefix. The local gate runs a cached
  Hex advisory audit and checks for unused lock entries.
  [Migration](guides/migration.md#update-the-final-30-candidate-contracts)

- `Budget.balance/2` reads window charges and outstanding holds
  on PostgreSQL and a supervised local ETS account. Unified schema v2 adds
  bounded receipt labels to `Budget.Postgres.statement/2` and claims optional
  spend thresholds once per account and window. Apply v2 before deploying
  the new PostgreSQL reservation writer. Settlement events expose known
  amounts and coverage.

- Candidate `Budget.balance/2` reads window charges and outstanding holds
  on PostgreSQL and a supervised local ETS account. Unified schema v1
  includes bounded receipt labels for `Budget.Postgres.statement/2` and optional
  spend threshold claims per account and window. Settlement events expose
  known amounts and coverage.

  [Migration](guides/migration.md#read-the-spend-ledger)

- A durable root tool can return a candidate `:timer` deferral with `:wake_at`.
  The Store clock and revision arbitrate early results and expiry. Recovery
  settles elapsed timers once in the journal. Jobs snooze until `:retry_at`.
  Chat, AG-UI and retention inventory expose the wait. PostgreSQL hosts need
  unified migration 1 before writing timers.
  [Migration](guides/migration.md#schedule-durable-timer-deferrals)

- Candidate `Conversations.fork/3` copies a settled prefix and its accepted
  rows into a fresh conversation with zero accumulated usage. The Store
  rejects open effects, retires prefix-bound reasoning and keeps all branches
  under the original retention boundary. `Server.regenerate/2`, AI SDK 7
  and generated LiveView chat admit the original or edited prompt on a new
  branch. [Migration](guides/migration.md#fork-and-regenerate-conversations)

- The lock uses LLMDB 2026.11.6 with stock ReqLLM 1.31.0. OpenAI Flex requires
  model and API eligibility from LLMDB. Switch ineligible configurations to
  Standard or an eligible model. A 429 fallback from Flex to Standard on the
  same model and endpoint shares a C7 binding. Doctor keeps catalogue
  retirement warnings when the selected profile cannot run and warns about
  the OpenAI EU retirement of `fast` and `priority` for applicable models.
  [Migration](guides/migration.md#check-flex-eligibility-and-eu-service-tiers)

- The versioned API manifest records the public surface of stable modules.
  ExDoc labels candidate functions and callbacks within those modules.
  Stable contracts follow strict SemVer from 3.0. Candidate functions, options,
  fields and variants can change in a minor release with a documented migration.
  `Jobs.Durable.recovery/2` is stable for the qualified Oban Lifeline path.
  [Migration](guides/migration.md#check-the-api-stability-tier)

- Candidate `ExAgent.Chat.AGUI` encodes one root Server attempt as
  AG-UI 1.0 events. It projects text, admitted tool arguments and
  results, step state, errors and C7 interruptions. The host supplies
  the transport and authorizes review decisions.
  [Migration](guides/migration.md#adopt-the-ag-ui-encoder)

- Chat and AG-UI project delegated run status, acknowledged background
  submissions and terminal job notices as activity. The Server publishes
  candidate `:child_run_stopped` and `:job_started` events. AG-UI can show
  reviewed provider summaries through a candidate `:reasoning` redactor.
  The option defaults off. An authorized C7 resume accepts a reasoning tail.
  Stock Responses accepts candidate
  `provider_options: [reasoning_summary: :auto]` with reasoning enabled.
  [Migration](guides/migration.md#render-ag-ui-activity-and-summaries)

- Chat projects external and input deferrals by ID. The approval event adds
  candidate `deferral_kind`. AG-UI exposes an input interrupt and SSE helpers,
  and its candidate decoder binds replies to the host's thread, attempt and
  inbox revision. The generated Phoenix chat reviews flat MCP forms with
  tool-output guardrails before rendering and queues the committed resume.
  Volatile runs can use candidate `:on_input` to answer within the tool worker.
  [Migration](guides/migration.md#expose-paused-input-at-the-chat-boundary)

- `Catalog.fingerprint/1` derives durable agent references from
  their restore contract. Phoenix chat generation keeps the legacy
  definition and adds a deployment lock checked by the generated test and
  Doctor. Oban records an expired wait for a missing definition and
  preserves the approved continuation for redelivery.
  [Migration](guides/migration.md#lock-durable-agent-definitions-before-deployment)

- Candidate `MCP.Client.snapshot/1` and `mix exagent.mcp.lock ENDPOINT`
  record canonical declarations, the negotiated revision and a SHA-256
  digest. Pinned clients construct tools offline and check for drift before
  dispatch. The default rejects drift. `:serve_pinned` preserves reviewed
  descriptions and blocks incompatible declarations. Doctor checks the
  lock files and the deployment lock task warns about unpinned MCP tools.
  [Migration](guides/migration.md#pin-mcp-declarations-before-locking-a-definition)

- The default MCP Streamable HTTP client probes `2026-07-28` and negotiates
  supported legacy peers with `initialize`. Bind a recorded run's original
  revision when restoring it. A bound C7 root can pause on an MCP form
  and send a new round after `Continuation.supply_result/4` with
  `{:input, responses}`. The stateless Plug supports signed, single-use
  approvals through the server's candidate `:mrtr_approval` option.
  Candidate `ExAgent.MCP.OAuth` supplies issuer discovery, PKCE and
  authorization-response validation for host-owned OAuth.
  [Migration](guides/migration.md#migrate-mcp-http-negotiation-and-input)

- `Retention.erase/3` returns an ordered keyword receipt instead of
  a map. It accepts scoped Session, Composition and Flow subjects, and can
  erase durable online grades by evaluated run. `Retention.inventory/2`
  pages retained run IDs, Job IDs, result references and provider copies.
  Provider rows carry the IDs for host-led deletion. An optional finite
  tombstone TTL starts after local cleanup. Generation-bound tombstones
  use the existing PostgreSQL schema.
  Doctor can warn about Files
  API and saved response retention. Custom Store adapters with subject
  erasure need the updated candidate callback.
  [Migration](guides/migration.md#erase-a-conversation-by-subject)

- QA-w29a scopes live MRTR approval receipts by principal. Capacity
  rejection returns retryable `-32040`. OAuth metadata must
  advertise PKCE S256. C7 MCP input rounds accept form responses or can
  settle locally as denied or not executed. Agent fingerprints include
  root settings and the deployment lock reads prior fingerprints. Each
  AG-UI encoder defaults to a fresh wire run ID.
  [Migration](guides/migration.md#apply-the-wave-29-qa-fixes)

- QA-w28c keeps externally deferred C7 effects and associated data under the
  erasure fence. Settled fatal tool returns can close the root claim immediately.
  A warm scoped PostgreSQL agent renewal uses five SQL statements, including
  the shared lock on the retention marker.
  Reviewer edits must keep their winning permission rule. Judge review and
  commit accept a catalogue, and Server uses its configured catalogue for
  decisions and names the option when reopening adopted records requires it.
  Strict token limits refuse normalized Embeddings, rerank and Media tool
  requests before dispatch. MCP omits the response accumulator from Finch
  telemetry and tolerates empty elements in authorization challenge lists.
  The chaos gate finds PostgreSQL on PATH, and the offline embeddings CLI names
  its required artifact directory. [Migration](guides/migration.md#apply-the-wave-28-qa-fixes)

- ReqLLM accepts candidate OpenAI `:service_tier` and prompt-cache TTL
  options. `Usage.service_tier/1` reads the returned tier. Unresolved
  tariffs keep costs partial. Background submission, lookup, cancellation and
  lost acknowledgements are checked by the ReqLLM main canary.
- Embeddings can price reported input tokens with `:price_per_token_cents`.
  Anthropic Messages accepts the qualified version `2023-06-01`. Native
  OpenTelemetry can opt in to the draft returned-tier attribute.
  [Migration](guides/migration.md#configure-provider-pricing-options)

- Stores can cap writes at a shared format level during a rolling deploy.
  Level 1 covers the full 3.0.0 format for new and enrolled tables.
  3.0 writes approval v2 and census header v1, and reads published approval v1.
  PostgreSQL's `segments: true` controls the write layout. Both
  descriptors read inline and fragmented rows. When a future release adds
  a level, `Store.finalize_format/2` can advance the table and store an
  audit receipt. Readers diagnose a format newer than their binary.
  [Migration](guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

- ReqLLM accepts the default empty tool parameter schema (`%{}`) as an
  open object inside the required arguments envelope.
  [Migration](guides/migration.md#declare-closed-tools-explicitly)

- `bin/check --chaos` checks one seeded history on three BEAM peers and
  private PostgreSQL. It interleaves conversation, workflow and Job operations
  with faults and checks effect keys, revisions, write authority, sealed
  tombstones, unknown usage and shared reservations. `--chaos-long` checks
  eight seeds by default and saves one JSONL history per seed.

- `Permissions` can match validated text arguments with globs. C7 retains
  argument rules in its permission floor across resumes. Explicit approval
  rules publish a reference in the request and event. Existing journals
  still restore.
  [Migration](guides/migration.md#adopt-argument-based-permission-rules)

- Candidate `:command`, `:url` and `:path` permission predicates compare argv,
  HTTP origins and path segments, or absolute filesystem paths. A supplied
  malformed operand denies the call. C7 writes policy format 3 for
  comparator rules. Rule and catalog
  fingerprints include canonical data.
  [Migration](guides/migration.md#use-structured-permission-comparators)

- `ExAgent.Retention.erase/3` drains a scoped conversation,
  fences redelivery and returns per-store outcomes. Uncertain effects keep
  their journal for reconciliation. PostgreSQL Recovery skips invalid lease
  projections and reports their keys. Doctor detects them on demand.
  [Migration](guides/migration.md#erase-a-conversation-by-subject)
- Doctor reports the installed LLMDB version, snapshot date and a configurable
  age warning. Known Google Gemini Developer API redirects have their own row.
  The ReqLLM main canary recipe archives the tested SHAs. The persistence
  design records which control fields a future host content codec must expose.
  [Migration](guides/migration.md#read-doctors-catalogue-and-redirect-checks)

- `ExAgent.Catalog` resolves exact bindings for approvals,
  continuation resume and recovery, durable Jobs and workflows. Missing
  versions can snooze a delivery. Jobs retain a diagnostic for incompatible
  bindings. The generated chat derives definition versions and retains
  earlier bindings for pending approvals. `Continuation.adopt/4` authorizes
  settled chat history for a new definition. `Continuation.census/2` counts
  references by status across scoped Store headers, and Doctor reports missing
  or incompatible versions. Custom Recovery decisions now use
  `Recovery.Policy.new/2` with the version and function.
  Subject erasure blocks adoption, clears the Jobs delivery diagnostic and
  cancels late delivery of a generated chat resume.
  [Migration](guides/migration.md#deploy-versioned-definitions-and-recovery-policies)

- CodeMode binds nested arguments and reports the affected step when a
  program stops. A failed batch exposes confirmed step effects in the host
  run error. Durable Servers reject CodeMode at startup. Doctor's
  required `json.jason_decimal` check reports a Jason build lacking Decimal.
- Ash writes pass the runtime idempotency key in action context and accept
  a declared reconciler. Missing lookup support returns `:no_reconciler`.
  Existing PostgreSQL spend accounts can change their ceiling with
  `Budget.Postgres.update_limits/2`. Stale policies have a distinct error.
- The generated chat resolves host dependencies for new turns and resumes
  and offers a pre-admission prompt hook. Settled durable Server failures
  close the turn and release the claim. Live classifier guards support
  reviewed stream windows. Tool-stage classifier guards require a
  projector at construction.
- Eval case capture reads accepted output from trusted C7 diagnostics.
  Portable cases can round-trip through a versioned JSON map. The framework
  guide covers rolling deploys and AI SDK reconnects, and installer help
  lists the non-interactive flag and install switches.
  [Migration](guides/migration.md#apply-the-wave-26-adoption-fixes)

- C7 rejects static delegates with unsupported guards at admission. A
  delegate returned by a builder records its guard refusal before dispatch.
  Model retries at an exhausted request limit return the limit diagnostic
  and leave the original effect available for reconciliation. A known kill
  of a heap-capped write can release the claim as uncertain after workers drain.
- Signed reasoning survives JSON and Server restoration of structured tool
  results. Summary reports when a protected prefix prevents compaction.
  Classifier tools count toward live request limits and preserve incomplete
  usage after a lost result, including after C7 reconciliation.
- Doctor warns about deprecated models without a retirement date and invalid
  catalogue dates. The ReqLLM main canary is executable. The Broadway recipe
  treats missing Jobs migrations as admission configuration failures.
  [Migration](guides/migration.md#apply-the-wave-26-qa-fixes)

- Resuming a reconciled model response applies buffered stream checks and
  the final output guard. A veto closes the run with the provider outcome
  and usage preserved. PostgreSQL and ETS report `:stale_owner` for a
  renewal that names a superseded epoch.
- Chat exposes a failed turn with a public diagnostic. Its SSE transports
  disable proxy buffering. AI SDK 7 uses its protocol headers, opens a step
  before resetting the draft and assigns replay-stable IDs to narration.
- A stream fragment overflow reports `chunks` and live request limit failures
  consistently report `:requests`. Durable admission details retain their
  `request_limit` key value. Units-only usage is partial coverage.
  Media preserves a normalized zero duration and finalizes open RIFF
  lengths in buffered WAV output.
- Classifier guards and tools reserve the inherited spend budget before
  inference and settle with qualified usage. Eval refuses a baseline file
  addressed by either write flag, including through filesystem aliases.
  The design stability map lists each public module with its tier.
  [Migration](guides/migration.md#apply-the-wave-25-qa-fixes)

- Guarded `Server.history_page/2` projections restore bounded accepted
  output from the conversation's checkpoint. C7 adds this data to the
  existing finish CAS, including runs started directly with `ExAgent.run/3`.
  A protected or unknown legacy policy still hides
  assistant rows without acceptance evidence. Custom Stores should
  round-trip the optional `accepted_rows` snapshot field.
  [Migration](guides/migration.md#phoenix-chat-and-job-integrations)

### API stability

- The 3.0 adoption path is stable. This includes the installer's `--chat`,
  `--model`, `--auth`/`--no-auth` and `--scope` switches, the chat,
  background agent and approval inbox generators, the catalogue lock,
  chat regeneration, and offline testing with Case, Testing, Fixture, core
  Eval and `mix exagent.eval`. The guarantee also covers `deftool/3`,
  `Tool` effect and reconciliation controls, uncertain results with
  usage, the tool call identity from first dispatch and the agent catalogue
  for Server, approval, resume and durable Jobs. The generated host uses
  stable `Catalog.cast/1` and `Store.namespace/1` to access opaque values.
  Existing applications can keep their code, cassettes and persisted data.
  [Support policy](guides/support.md#api-stability)

- `Server.regeneration_target/1,2` and `Server.regenerate/2` share source
  checks for the latest user turn. An unconfirmed checkpoint returns
  `:checkpoint_pending`, an active run returns `:busy`, and a selected
  turn awaiting approval returns `:open_effects`. Both use
  `:turn_not_found` when there is no stored user turn. The manifest
  records the six top-level regeneration options and the target read's
  `:timeout`. The usage-rule and skill check rejects undeclared Mix
  switches and literal option keys in published schemas.
  [Migration](guides/migration.md#fork-and-regenerate-conversations)

- `ExAgent.Migration` is stable. Published unified PostgreSQL versions
  retain their DDL in both directions. The standalone adapter helpers
  carry a 4.0 removal notice. Existing 2.x host migrations can still
  replay the Store and Memory helpers. Doctor names the unified version
  alongside the historical Store SQL version.
  [Migration](guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)
- Calls emitted by the 3.0 installer and Phoenix generator are covered
  through 3.x by a deprecation cycle or a rewrite via `mix exagent.upgrade`.
  The deployment lock uses the current definition fingerprint. Hosts
  upgrading from 2.3 keep their exact saved definition, policy, model and
  codec bindings. [Support policy](guides/support.md#api-stability)
  · [Catalog migration](guides/migration.md#lock-durable-agent-definitions-before-deployment)

- Public module docs and ExDoc identify stable and candidate APIs. Stable
  contracts follow strict SemVer. Candidate contracts can break in a minor
  release with migration instructions. Composition, Flow, Sandbox and durable
  online Eval are candidate APIs. Internal modules and hidden functions carry
  no compatibility guarantee. [Support policy](guides/support.md#api-stability)
  · [Migration](guides/migration.md#check-the-api-stability-tier)

### Agent, models and tools

- `ExAgent.Embeddings` adds bounded embedding and rerank requests over stock
  ReqLLM with quota, spend admission, qualified usage and request telemetry.
  The tools retain results by run-scoped reference. Rerank can report
  `rerank_search_units` in `Usage.units`. Embeddings use the GenAI v0.1.0 span
  and histogram names.
  [Migration](guides/migration.md#adopt-accounted-embeddings-and-rerank)

- C7 run workers receive the confirmed attempt ID from their writer when
  opening a claim. Scope checks reuse the empty usage aggregate. Stream
  guardrails hash accepted windows by phase and reuse intact deltas.
  [Offline measurements](guides/observability.md#continuation-transition-load)

- C7 admission uses one internal capability matrix. The
  [frame support table](guides/support.md#persistent-execution-by-frame)
  describes the existing contract. Transition properties exercise ETS and
  PostgreSQL with the test-only StreamData dependency.

- `mix exagent.doctor` reports an optional `model.lifecycle` warning when
  the selected model is retired or has a retirement date in the local LLMDB
  catalogue. JSON v1 keeps the same overall verdict and exit-code rules.
  [Migration](guides/migration.md#read-model-retirement-warnings)
- `bin/check-req-llm-main` records the upstream revision, checks the R1.2
  envelope and runs the offline suite against ReqLLM `main` in a temporary copy.

- `Judge.approver/1` and `Judge.output_validator/1` accept a decision classifier.
  `Verdict` projects allow, deny and ask into existing guardrail and Eval
  contracts. `Judge.Approval` certifies a decisive review in the C7 approval
  inbox with its reviewer identity, policy version, verdict and confidence.
  Resume consumes the stored decision.
  [Migration](guides/migration.md#review-answers-and-persisted-approvals-with-a-classifier)

- `UsageLimits.WrapUp` adds a closing request near a configured run limit.
  It appends an instruction, removes function tools and reports the trigger
  in telemetry and the retained closing response. Ordinary admission and C7
  recovery rules apply.
  [Migration](guides/migration.md#close-before-a-run-limit)

- `ModelProfile.reasoning_binding` declares prefix-bound reasoning on
  supported Claude Messages and GPT-6.2+ Responses models. ReqLLM keeps proven
  append-only reasoning and reports a reset when edits, missing evidence or a
  portable model switch require it to retire blocks. `Compaction.Summary`
  preserves the protected prefix by default on these routes.
  [Migration](guides/migration.md#preserve-prefix-bound-reasoning)

- `Guardrail.stream/3` reviews provisional answer and commentary in byte- and
  time-bounded windows. A veto stops model consumption and withholds the
  rejected window from events, partial responses, OTel content and cassettes.
  Root C7 records the guard policy and closes a confirmed veto with qualified
  usage. The generated chat shows reviewed drafts while the final guard
  continues to control delivery.
  [Migration](guides/migration.md#enable-reviewed-stream-drafts)

- `ExAgent.Classifier` adds bounded choice classification with stock
  `ReqLLM.evaluate/4` and host-owned Nx Serving. Live guardrails contribute
  a request and qualified usage, Eval records grading usage, and Flow can
  select from a confirmed input label. A durable classifier tool journals
  its result and retains an uncertain outcome for reconciliation.
  [Migration](guides/migration.md#adopt-decision-classifiers)

- **Bounded tool programs and heap thresholds.** The candidate
  `ExAgent.Tool.CodeMode` capability chains explicitly enrolled, offered JSON
  function tools in sync and streaming runs. Each step is admitted through
  the regular tool pipeline and spends a tool call. The program returns its
  last accepted value, and C7 rejects the capability at admission.
  `Tool.max_heap_bytes` sets an optional BEAM task threshold in all agent
  tool batches. A timer expiry and an unconfirmed task kill retain distinct
  diagnostics. [Migration](guides/migration.md#set-tool-heap-thresholds-and-adopt-code-mode)

- `UsageLimits.Budget` reserves shared tenant funds before each
  physical model attempt. The first acknowledgement precedes C7 intent.
  PostgreSQL keeps unpriced holds across billing windows and settles
  qualified costs. An effect-free durable Job can wait for a confirmed
  renewal. [Migration](guides/migration.md#enable-a-shared-spend-budget)

- Shared budget APIs take cents, including fractional cents, in
  `reservation_cents`, PostgreSQL `limit_cents` and `Budget.reconcile/3`.
  `Postgres.pending/2` reports `held_cents`. Shared refusals use the
  `usage_limit_exceeded` and `accounting_unavailable` reasons. Media
  requests and tools with `reservation_cents` reserve against the same
  account. Incomplete prices keep their hold. PostgreSQL checks account
  policy and reserves in one statement after acquiring the lock. A final
  charge within its hold locks only the receipt row. Existing balances and
  C7 refusal receipts remain readable.
  [Migration](guides/migration.md#enable-a-shared-spend-budget)

- **Bounded logical model labels.** The `model` metadata on logical request
  events uses the same 256-byte bound and `"other"` fallback as model attempts.
  [Migration](guides/migration.md#measure-model-attempts)

- `Message.Usage.units` carries qualified audio milliseconds, input characters,
  generated images and OCR output pages. C7, events and cassettes preserve
  these measurements. Historical records restore with an empty map.
  `ExAgent.Media` adds buffered transcription, speech, image generation and
  text OCR over stock ReqLLM. Opt-in tools return scoped result-store references.
  The explicit audio preprocessor prepares clips for text-only models.
  Anthropic Messages accepts Files API IDs using v1 prompt references.
  [Migration](guides/migration.md#preserve-non-token-media-usage)

- The opt-in media G3 suite qualified OpenAI Whisper, TTS-1 and GPT-Image-2
  on 2026-11-26. It also qualified hosted PDF, plain text and PNG in
  buffered and streamed Anthropic Messages across C7 approval and resume.
  Strict WAV decoders need finalized lengths on open-ended TTS-1 files.
  Vertex Mistral OCR remains covered by loopback and requires regional
  credentials for live verification.
  [Media qualification](guides/models-and-limits.md#qualify-media-providers)

- Logical requests, model attempts, runs, Jobs and terminal events share
  usage coverage. `:unknown` means there are no measured counts, `:partial`
  carries a subtotal and explicit zero is preserved. A buffered OpenAI Chat
  reply without `usage` yields `:unknown` with `"unknown"` accounting quality
  and nil token counts. Price coverage is independent.
  C7 cancellation reports the journal's admissions and usage
  after owner replacement. `usage_limits:` tightens direct runs, streams
  and resumes just as it does for Server turns.
  [Migration](guides/migration.md#read-qualified-usage-and-tighten-run-limits)

- Tools declare `effect: :read | :write` and default to `:write`. Context-aware
  tools receive the call reference and idempotency key on the first attempt.
  An authorized C7 operator can retry a read or use `reconcile_tool/4` to
  look up a write by its original key. Frames 3, 10 and 11 retain the effect
  class. Earlier bindings restore as writes. MCP imports a literal
  `readOnlyHint: true` as a read classification.
  [Migration](guides/migration.md#declare-tool-effects-and-recover-by-key)

- MCP stdio answers recognizable server requests with invalid `params`
  or an invalid ID with `-32600`. The response preserves a usable ID or uses null.
  [Migration](guides/migration.md#handle-malformed-mcp-stdio-requests)

- OpenAI Responses retains assistant phases in `Message.Part.Text.phase`.
  `Response.text/1`, validation and final output use answer text. Narration
  publishes `:commentary_delta` and a narration-only step advances under
  the same run limits. C7 and cassettes preserve the phase. Chat drafts
  take answer deltas. Stock annotations without phase attribution are
  omitted when the response contains narration.
  [Migration](guides/migration.md#consume-assistant-narration-separately)

- The provider qualification runner checks OpenAI Responses phases in
  buffered and streamed runs. The cases cover a local tool round trip and
  advancement after a commentary-only terminal. Loopback passes and live
  phase evidence is pending.

- `max_concurrent_tools:` sets a positive limit per parallel tool group. A run
  override takes precedence over the agent default and is retained on resume.
  Queued calls use the remaining run deadline. Exclusive calls still run alone.
  [Migration](guides/migration.md#limit-parallel-tool-calls)

- TestModel shorthand reports unknown usage by default. Supply explicit
  `Message.Usage` in usage and cost assertions. Exhausted output retries
  retain their reason and expose the schema, attempt count and validation
  paths in the error message. `Fallback.codec/1` persists ordered leaf
  state for C7. [Migration](guides/migration.md#operate-tenant-jobs-and-http-turns)

- File reference construction names the invalid field. Pre-dispatch provider
  and capability errors identify the rejecting Fallback leaf and provider in
  `RequestError.details`.
  [Migration](guides/migration.md#use-gemini-provider-file-references)

- TestModel accepts `system:` and `model_name:` for separate test quota
  buckets. Existing scripts default to `"test"` for both fields.
  [Migration](guides/migration.md#declare-a-testmodel-profile)

- Shared PostgreSQL quota admission checks occupancy and inserts an eligible
  permit in one statement after taking the bucket lock. The adapter confirms
  the grant after commit. [Quota measurements](guides/models-and-limits.md#offline-limiter-measurements)

- `Models.Fallback.new/1` accepts `fallback_on_quota_denial: true` for
  confirmed local and shared limiter refusals in buffered and streamed runs.
  Opted-in leaves check immediate local capacity, including without a run
  deadline. When the limiter lacks a delay estimate, it returns `:unknown`
  and durable Jobs retain the claim for host recovery.
  All-leaf refusals before the first intent keep the shortest certified
  retry delay for durable Jobs.
  [Migration](guides/migration.md#route-fallback-around-quota-refusals)

- Attach a Gemini-hosted PDF with `Message.Part.User.file_reference/4`.
  `ModelProfile.file_references` declares supported provider and MIME pairs.
  ReqLLM qualifies Gemini PDFs with catalogue PDF input. Custom models and
  TestModel can declare their own pairs. ExAgent lowercases MIME types in
  reference parts and in the pairs returned by `Model.profile/1`.
  History and C7 retain the versioned metadata. An incompatible model or
  Fallback leaf fails before dispatch. Handoffs require the destination's
  `share_file_references: true` grant. The host owns file validity and access.
  [Migration](guides/migration.md#use-gemini-provider-file-references)

- `%ExAgent.Models.Test{}` accepts a `:profile` for testing model capabilities
  such as audio input. Existing templates keep their defaults. A run returning
  `:model_continuation_preflight_required` now points to `validate_resume/4`.
  [Migration](guides/migration.md#declare-a-testmodel-profile)

- Opt in to cross-replica provider quotas with `RateLimiter.Adapter` and the
  PostgreSQL adapter. Each physical attempt uses an expiring permit with
  idempotent, qualified settlement. The first permit is acknowledged before
  writing the C7 intent. Local limiter configurations keep their FIFO queues.
  [Migration](guides/migration.md#share-provider-quotas-in-postgresql)

- A confirmed shared quota schema problem reports
  `{:rate_limiter_migration_required, 1}` in the run error and cooldown reset.
  Admission, reset and Doctor also verify `settled NOT NULL DEFAULT false`.
  Reapply quota migration 1 on the limiter Repo's search path to repair the
  schema. Null settlement flags become unsettled. Lost counts on live
  settlements hold TPM until the charge expires. Invalid `migration_sql/2`
  versions raise `ArgumentError`. Configure `:quota_repo` for `--check-quota`.
  [Migration](guides/migration.md#share-provider-quotas-in-postgresql)

- Shared quota settlement errors and backend timeouts retry in the background
  with the original attempt ID and qualified outcome. Each retry emits
  `[:exagent, :rate_limiter, :settlement_retry]` with the configured quota key
  and backoff. [Migration](guides/migration.md#share-provider-quotas-in-postgresql)

- Sandbox read and capture tools bound each lookup to 5,000 ms or half the
  remaining tool budget, whichever is shorter. A timeout is a confirmed
  query error in C7. [Migration](guides/migration.md#opt-in-to-isolated-code-execution)

- Use local via names for dynamically supervised rate limiters and local PIDs
  to address a specific owner. Registry names support one limiter per tenant.
  Queue cancellation and expiry are indexed, and one timer follows the
  earliest deadline. Owner death releases quota without rescanning its notification.
  [Per-tenant quotas](guides/migration.md#register-per-tenant-limiters)

- Attach audio to a `:gemini_v1` turn using a portable Base64 file part.
  The profile requires catalogue audio input, an allowed MIME and at most
  1 MiB decoded per clip. Prompt validation checks Base64 without decoding it.
  Offline fixtures verify buffered and streamed
  encoding, tool history and C7 replay. The Gemini WAV integration test
  requires explicit opt-in.
  [Migration](guides/migration.md#models-one-line-form-profiles-and-reasoning)

- `Model.profile/1` exposes `supports_audio_input`, which defaults to false.
  ReqLLM reports support for Gemini with catalogue audio input. Fallback
  requires support from every candidate. Attachment validation still
  applies each profile's MIME and size requirements. Existing C7 handoff
  catalogs retain their fingerprint.
  [Migration](guides/migration.md#models-one-line-form-profiles-and-reasoning)

- MCP HTTP accepts a deadline-bound `:headers_provider` for rotating credentials
  on the same client and session. The returned principal must match its C7 binding.
  Callback headers stay in the worker's direct HTTP connection. Credential
  failures before upload have fixed receipts. Expiry before upload returns
  `:http_pre_dispatch_timeout` without a cancellation notification. A lost
  acknowledgement still requires reconciliation. A callback error during C7
  resume spends the approval even when the POST never started. Start a newly
  approved execution after restoring credentials. The opt-in MCP client and Plug
  spans carry W3C Trace Context through `params._meta`. The Plug applies its trust policy after
  authenticating the peer. Propagation excludes baggage.
  [Migration](guides/migration.md#rotate-mcp-credentials-and-propagate-trace-context)

- MCP clients can opt into the candidate Tasks extension with `tasks: true`
  on HTTP `2026-07-28`. The peer can complete the original call or return a
  task handle. A live agent polls within the call deadline. A root C7 run
  stores the acknowledged ID in its deferral and reconciles it through the
  tool's read-only lookup before resuming. Move host calls to `start_tool/3`,
  `get_task/2` and `cancel_task/2` to the candidate module `MCP.Client.Tasks`.
  An arity-two `Tool.reconcile` receives the stored external deferral metadata.
  A lost creation acknowledgement remains uncertain. Enable Tasks for new runs
  and restore existing runs with their original tool discovery profile.
  A rejected task ID returns `:mcp_task_unknown`. The operator recipe shows
  how to settle the original deferral with independent evidence.
  [Migration](guides/migration.md#opt-in-to-mcp-tasks)

- MCP HTTP returns `{:error, {:authorization_required, challenge}}` for a
  401 or 403 with a Bearer challenge. Hosts can obtain a token, rotate it
  via `:headers_provider` and explicitly retry a confirmed rejection once.
  The server Plug's `:protected_resource` option serves RFC 9728 metadata
  and uses the host's token verifier to emit Bearer challenges.
  [Migration](guides/migration.md#handle-mcp-authorization-challenges)

- MCP clients cache bounded tool catalogues when every page advertises a
  positive TTL and matching cache scope. Direct July HTTP calls reuse
  routing declarations in the same session and credential context. Credential
  changes, received list changes and confirmed protocol rejections expire
  cached declarations. Continuation-bound discovery reads live schemas.
  [Migration](guides/migration.md#use-mcp-tool-catalogue-caching)

- Cold MCP catalogue reads share one traversal per client and current
  identity when its result can be cached. All JSON-RPC 2.0 notifications
  decode with object params, defaulting to `%{}`. Messages with an ID
  are requests or responses. Stdio and `2025-06-18` HTTP SSE return JSON-RPC
  `-32601` for unsupported server requests. The `2026-07-28` revision places
  requests on the client side.
  [Migration](guides/migration.md#use-mcp-tool-catalogue-caching)

- MCP servers accept a deadline-bound `:catalog_policy` per authenticated
  principal for tools, resources and prompts. Both HTTP revisions filter
  before pagination, lookup and tool dispatch. Hidden and absent entries
  share the same JSON-RPC errors. July checks tool-specific routing headers
  after lookup. Catalogue cursors bind the principal and current view
  across replicas. Restart discovery when an old numeric or stale cursor
  is rejected. A correlated denial is a confirmed C7 rejection.
  [Migration](guides/migration.md#scope-mcp-catalogues-to-authenticated-principals)

- Root Frame3 runs bind tool and output guardrails to the versioned policy.
  Tool checks cover approved arguments, including edits, and certified
  returns. A veto preserves any confirmed effect and leaves the chat
  candidate unpublished. Settled vetoes close as `:failed`. A handoff
  checkpoint now binds the destination's versioned rules and any input
  verdict with the transfer. Tool and output certificates use the active
  phase's policy. Resume under the saved policies. A settled legacy
  handoff can reopen before a new turn enables destination guardrails.
  `Continuation.get/2` returns the saved definition and policy references,
  including policies by destination path, for host catalog lookup.
  [Migration](guides/migration.md#version-guardrail-policies-for-c7)

- MCP discovery imports object `outputSchema` declarations. A successful
  discovered tool callback returns the validated map. Invalid structured data in a complete,
  correlated result yields a confirmed `:tool_error`. Lost acknowledgements
  remain uncertain. New C7 bindings include the schema. Earlier MCP bindings
  retain their text or image projection.
  [Migration](guides/migration.md#consume-mcp-structured-results)

- MCP clients return `{:error, :result_unconfirmed}` for a peer's uncertain
  effect in stdio and both Streamable HTTP profiles. Match this receipt in
  place of the legacy `-32004` error. Server `handle/4` and `close/3` return
  typed receipts for owner absence or acknowledgement loss. Named calls
  always project text or opted-in images. Use the discovered callback for a
  schema-validated map. Its client span records a bounded schema rejection.
  [Acknowledgement migration](guides/migration.md#handle-process-and-mcp-acknowledgements)
  [Result migration](guides/migration.md#consume-mcp-structured-results)

- `Tool.new/1` accepts only public fields. Use the MCP, Sandbox and
  delegation constructors for adapter bindings. HexDocs and usage rules
  follow the public routes for demand delivery, handoff, Sandbox, online
  evaluation and PostgreSQL segments.
  [Migration](guides/migration.md#tools-and-runtime-inspection)

- Root agent continuations, Server and durable Jobs can resume a
  model-directed handoff. A Frame 3 transition binds the catalog,
  destination, authorized arguments and settled batch. Changing the
  catalog rejects resume with `:continuation_handoff_catalog_changed`.
  `Handoff.tool/1` supplies the tool definition for approval edits.
  Competing transfers reject the whole batch before structured output.
  Rejected tool calls expose fixed notices in the portable view.
  [Migration](guides/migration.md#conversation-lifecycle)

- `Handoff.new/1` accepts `share_audio: true` for an authorized destination.
  Current clips share the bounded attachment budget with images. Audio
  filenames are redacted from the view. The effective model and every
  Fallback leaf must support audio before a request carries a clip.
  Frame 3 binds the grant and the exact view to the transfer. Existing
  catalogs without a grant retain their fingerprints.
  [Migration](guides/migration.md#grant-audio-on-a-handoff)

- Add opt-in `ExAgent.Sandbox` tools for isolated execution, scoped reads
  and typed captures. The host selects the adapter, policy and scope. Code
  execution and Jobs submission require review. C7 uses the same operation
  ID and requires reconciliation after an uncertain execution. The local
  Docker reference and memory fixture retain bounded, volatile results.
  [Migration](guides/migration.md#opt-in-to-isolated-code-execution)

- Clarify that sandbox reservation deduplication lasts while the backend
  retains the record. Host calls use a fresh operation ID.

- Use `Sandbox.new_id/0` for new host operations. Rename the CPU limit
  to `:cpu_millicores` in configuration and custom adapters. Sandbox
  distinguishes an existing reservation, an unavailable read and an
  unconfirmed outcome with tagged errors carrying the original ID.
  Mutation tools carry existing reservations or lost acknowledgements in
  `{:unknown, reason}`. `sandbox_read` and `sandbox_capture` now report an
  unavailable backend or an unconfirmed execution as a bounded
  `:tool_error`. C7 confirms the query failure. Existing incidents and
  bindings restore with their original evidence.
  [Migration](guides/migration.md#opt-in-to-isolated-code-execution)

- New model replies require `:stop` or `:tool_calls`. A missing finish or
  `:cancelled` yields `{:incomplete_response, finish}` before after-model hooks,
  tool execution or history writes. Available usage still counts. Qualify
  explicit responses from custom adapters, Test scripts and C7 reconciliation.
  Capability `skip` and `recover` replies require `finish_reason: :stop`.
  Re-record cassettes with missing finishes. Existing snapshots and C7
  journals still read historical replies.
  [Migration](guides/migration.md#emit-explicit-model-finishes)

- Enforce `Tool.result_schema` after tool result hooks and before projecting
  previews or references. A mismatch is a confirmed `:tool_error` with a fixed
  notice. MCP uses `isError: true`. Background jobs check the job result
  independently of the submission receipt. New C7 bindings include the schema
  and earlier definitions still restore. [Migration](guides/migration.md#enforce-tool-result-schemas)

- Composition and Flow withhold unchecked tool results on failures before
  schema validation. The effect receipt remains confirmed. C7 recovery
  applies output limits and ResultStore offload to checked raw results without
  repeating the effect or host callbacks. Domain errors still pass through
  hooks and guardrails when their text matches an internal notice.
  Reconciliation receipts bind the normalized proposal. Exact retries replay
  the receipt and changes return `:operation_conflict`.
  [Migration](guides/migration.md#enforce-tool-result-schemas)

- Volatile `:handoffs` catalogs generate a transfer tool per destination.
  The specialist takes over when the tool batch settles and supplies the
  same run's answer. The turn retains its permissions, deadline and usage
  ledger. The specialist receives bounded portable history and explicitly
  authorized images on models that support image input. `Result.handoff_target`
  and `:run_handoff` expose destination identity. `Session.chat/4` also
  checks the roster and turn policy. [Handoff guide](guides/coordination.md#let-a-model-hand-off-the-turn)

- `Message.new_response/2` names the invalid `Usage` field, for example
  `:usage.accounting.source` for a missing source. Rescue `ArgumentError`
  by class or update comparisons against its old generic message.
  [Usage example](guides/models-and-limits.md#qualify-usage-in-an-adapter)

- Forced ReqLLM stream cleanup shuts down the stock stream server before
  killing an exit-trapping producer, avoiding OTP reports with request data
  on that shutdown path.
- A `Models.Test.stream/2` error with only unknown usage keeps a nil
  `partial_response`, matching a stock transport timeout. Scripts that need
  a partial response can supply it on the `RequestError`.

- `Message.Response.citations/1` and `Result.citations/1` expose bounded URL,
  document and attachment references with source excerpts and verified answer
  ranges when available. The optional history field passes through snapshots
  and C7, and terminal event export strips citation content. Histories without
  citations load with an empty list. Use the typed accessors in place of
  provider citation keys in text-part metadata. [Migration](guides/migration.md#read-typed-citations)

- Buffered and streaming model dispatch discard invalid optional citations
  while preserving the terminal finish reason and validated usage. Stock
  OpenAI Responses citations keep source references without answer ranges.
  Successful results and terminal events expose `output_mode`. Use
  `Result.citations/1` to highlight unchanged text from a text completion.
  [Migration](guides/migration.md#read-typed-citations)

- Added an opt-in `citations` suite for buffered and streamed Responses,
  Gemini and Messages. It checks source evidence, accepted citations,
  content-free export and C7 restoration. Live verification is pending.
  [Citation profiles](guides/support.md#citation-profiles)

- `Models.Test.stream/2` scripts a model request with exact deltas, tool argument
  previews, cumulative usage and a terminal response or typed error. Existing
  scripts need no migration. [Streaming failure example](guides/testing.md#script-a-streaming-failure)

- Rejected response hooks release their candidate before terminal progress.
  Usage receipts own their binary slices. When a delegated run ends or its owner
  dies, the ledger releases its callbacks and open model cursors and keeps the
  observed usage and ancestor prices available for snapshots and C7 export.

- Run-stop telemetry retains qualified availability, cost and known numeric
  detail counters. In `[:exagent, :run, :stop]` handlers, match string keys
  such as `"cached_tokens"` in `metadata.usage.details`. Skip a missing
  counter and retain a reported zero. [Migration](guides/migration.md#telemetry-and-traces-without-content)
- Composite Session participant IDs export as null and only `agent` and
  `session` checkpoint operation labels are exported. Match malformed Store,
  Memory and model replies by reason atom.
- Manual histories now reject unreadable fields and colliding JSON keys
  before model dispatch. Report exports validate their advertised version.
  The installer verifies an explicit Repo and the Live generator requires
  exactly one positional argument. [Migration](guides/migration.md#validate-public-values-and-export-events)
- Durable job waits include SQL and pool checkout in their millisecond
  budget. They return the last confirmed state or `{:error, :timeout}` if no
  read completed. Replace zero-budget reads with `Durable.status/2`.

- Long runs now index settled usage, history size, image presence and omitted
  payloads. Context-free live tools can avoid copying the conversation. The
  ledger preserves historical floating-point prices and C7 receipt encoding.
  [50, 200 and 800-step measurements](guides/observability.md#offline-load-measurements)

- Long runs release earlier step frames and model cursors after use. Settled
  requests keep their priced usage per ancestor, and synchronous tool batches
  skip progress projections when there is no sink. [Offline load measurements](guides/observability.md#offline-load-measurements)

- Validate model settings supplied as structs, maps and keywords at definition
  and run admission. Replace zero token limits and invalid timeouts. Sampling
  and penalty settings accept integers or floats.
- Message constructors raise `ArgumentError` for the wrong part role or a
  message the history reader cannot restore. Supply successful, valid bounded
  image results in memory as well as on disk. Match `:invalid_json` and
  `:invalid_history` when reading histories. Retained strings own their bytes.

- Fallback now enforces its full capability intersection in direct requests,
  replay and continuation preflight. A capability change can leave an approved
  batch ready for a compatible model group even when its static binding still
  matches. Strict fixtures require a substitute for each invoked output
  function under its offered name. Supply a callback accepting the validated
  output and optionally the context. Multimodal tool results require a PNG,
  JPEG or WebP signature matching the declared MIME type. Replace mislabeled
  data in tools and fixtures. MCP detaches retained image data and captions
  from the response body.

- Amazon Bedrock Converse stays on buffered `:text_v1` after offline Claude 3
  Haiku testing. Defining tools explains the loss of call identity and
  execution ownership. This route rejects streaming tools and C7 tool
  approvals. Live qualification is pending. When migrating error handlers,
  match `:context_overflow` for Bedrock's specific HTTP 400 input-length
  rejection. Treat zero token counts without presence evidence as unknown
  (`nil`) in Bedrock usage. [Profile](guides/models-and-limits.md#amazon-bedrock-converse)

- Set `Tool.new(requires_deferral: true, ...)` when a callback hands work off
  and needs to return `{:defer, meta}`. Incompatible runs reject the call
  with `{:tool_requires_deferral, name}` before dispatch. The flag defaults
  to `false`. It binds the tool in new continuations, so finish pending
  runs with their original definition before enabling it.
  `Jobs.background/2` raises `ArgumentError` for such a tool, because a job
  runs outside any continuation inbox.

- Function tools can declare `result_mode: :multimodal` and return
  `{:content, parts}` to send inline images to OpenAI Responses, Anthropic
  Messages and Gemini 3+. Unsupported models reject this before dispatch.
  Upgrade history and C7 readers before enabling these tools. New results use
  the history part tag `tool_return_content_v1` and multimodal tools bind
  their result mode in durable fingerprints. Existing JSON histories and
  published 2.x records retain their previous encoding. [Tool example](guides/tools-and-output.md#return-an-image-to-the-model)

- Window errors use the same provider evidence in buffered and streamed
  requests. Fallback counts usage-only rejections when another leaf answers.
  Gemini rejection reports retain reasoning, cache reads and reported totals.
  Live recovery preserves accepted steering through later tool rounds.
  Durable admission rejects the policy before opening or claiming the workflow.

- Draft 2020-12 `contains` bounds now apply in tools, partial output and final
  validation. Map outputs require object data and enforce the 64 KiB encoded
  schema limit on workflow leaves. Textual numeric input that loses decimal
  precision requests correction or fails the tool envelope. Use strings for
  arbitrary-precision decimals. Responses tools need explicitly closed objects
  and must fit the provider's schema-wide budgets to qualify for strict mode.
- Frame 10/11 rejects prompted map steps before opening the workflow. Use tool
  mode for durable map results. A Plan with a tool preparation hook accepts
  approval or denial of its prepared arguments. Inspect the review's
  `:decisions` before presenting an edit option. A pre-release journal with
  a different recorded Plan policy fails the definition check on resume.

- Provider input-window rejections now carry `RequestError.reason == :context_overflow`.
  Applications matching the generic `:model_request_failed` atom inside
  `RequestError` should handle the new reason. Opt in to one smaller request
  per live run with `context_overflow: {compactor, options}`. The retry gets
  a separate usage entry and quota admission. Stream consumers can observe
  `:context_compacted`. Durable agents reject the option before dispatch.

- Pass an object JSON Schema map as `:output` to receive string-keyed maps in
  tool, native and prompted modes without Ecto. Map branches support output
  functions, tool unions, bounded validated previews and MCP structured
  results. Durable Frame 10/11 leaves require an output tool for map results.
  Continue pending runs with their original schema and representation.
  Existing Ecto definitions require no migration for map output support.

- Use `Server.steer_run/3` for live corrections and `Server.steer/3` for a
  queued priority turn. Volatile direct runs, streams and children can publish
  a handle with `:on_steering`. The next model step admits user parts under
  input guardrails and history limits. Event v2 adds `:steering_applied`
  with the step and correction ID. Continuations reject live steering.

- **Breaking (3.0)** — Ecto is now optional. Applications using Ecto
  output schemas or importing Ecto through ExAgent must declare
  `{:ecto, "~> 3.14 and >= 3.14.3"}` in their own dependencies and recompile
  ExAgent. Text agents, JSON tools, MCP and text continuations can omit Ecto.
  Structured output keeps its changeset validation in every mode.

- Terminal observers run in monitored processes with 250 ms per callback.
  Pass host context through the capability. A stream worker lost during
  run-start telemetry now yields the admitted attempt's error terminal.
  Structured previews include advertised virtual fields and must fit the
  JSON event budget after conversion.
- Plan now appends its reminder as a user message after tool returns.
  Update hooks that previously searched system instructions for the checklist.
  Workspace counts hidden directory contents against quotas and limits each
  grep read to the remaining budget. Stored slices own their charged bytes.

- A live Server with guardrails advances conversation history on successful
  turns. Read failed-turn evidence from `RunError.partial`. Tool input guards
  receive nested JSON string keys for hook and reviewer edits. A failed
  post-tool hook terminates a correctable retry.
- Opt in to Streamable HTTP `2026-07-28` on the MCP Plug. It
  discovers a matching revision, authenticates each request and checks routing
  headers against the body. The profile pins the revision and principal in C7
  tool fingerprints. The default Plug profile is `2025-06-18`.
  [Migration](guides/migration.md#opt-in-to-stateless-mcp)

- MCP startup names the tool and schema field for invalid publication.
  Correct malformed `x-mcp-header` declarations before startup. The
  corrected Plug router example compiles with Plug 1.20.
  [Migration](guides/migration.md#opt-in-to-stateless-mcp)

- The default MCP tools server uses JSON-RPC `-32004` for unconfirmed effects.
  Generated tools record these as `:unknown`. Direct clients receive the code
  and should reconcile before retrying. Sessions default to 120 admitted tool
  calls per minute. Configure `:max_calls_per_minute` for other workloads.
  Discovery pages honor the byte budget including the envelope. Increase
  `:max_payload_bytes` if an individual descriptor no longer fits at startup.

- The first provider quota grant now precedes the durable intent. Expiry while
  awaiting the grant leaves the request count unchanged. An unschedulable
  cooldown returns `{:rate_limited, key, :infinity}` until the host clears it
  with `ExAgent.RateLimiter.reset_cooldown/2`. Fallback selection errors reach
  model error hooks. Durable workflow steps reject edited projections before
  waiting for quota.
- Offloaded previews fit the retained return and the durable outcome slot.
  Re-record cassettes with offloaded results to use request-local references
  for matching and replayed reader calls. Context estimates include native
  reasoning payloads. An unsigned stateless Responses ID permits context editing.

- Capabilities can observe each closed attempt with `after_run/2`, including
  a durable pause. Register observers in reverse of their desired call order.
  Structured streams add `{:output_partial, %{step: step, output: struct}}`
  before validation. Keep a catch-all clause when matching stream elements.
  The corresponding Event v2 payload treats `:output` as content.
  `ExAgent.Telemetry.metrics/0` supplies bounded reporter definitions when
  compiled with the optional `:telemetry_metrics` dependency.

- Add the opt-in `ExAgent.Plan` and `ExAgent.Workspace` capabilities.
  `Result.plan` exposes the run's checklist. Workspace mounts provide bounded
  file operations over run-local scratch, scoped Memory, an optional native
  POSIX directory backend or known result references. Agent continuations restore working
  data from confirmed tool arguments using the existing persisted format.
  Existing definitions require no migration. [Plan and workspace](guides/memory.md#give-a-run-a-plan-and-a-workspace)

- Add blocking `ExAgent.Guardrail` capabilities for user input, validated
  output, effective tool arguments and confirmed tool results. A trip returns
  `{:guardrail_tripped, name, stage, info}` and emits a content-free Event v2
  element and telemetry. An agent continuation supports root input. Composition
  and Flow confirm tool tripwires using their existing journal. Older readers
  cannot read records containing the new portable error code.

- Publish function tools and one-shot agents with `ExAgent.MCP.Server` and the
  optional Streamable HTTP Plug. The server negotiates revision 2025-06-18,
  validates structured results declared with `Tool.result_schema`, applies
  tool hooks, tool guardrails, permissions and retention, and supports
  per-session cancellation.
  Adoption is opt-in. See [Publish tools and agents](guides/mcp.md#publish-tools-and-agents).

- MCP HTTP consumers must read the response Content-Type. Ordinary calls return
  JSON. Progress and negotiated tool approvals use a POST SSE stream. Clients can supply a progress token
  for content-free milestones. Hosts may explicitly delegate live tool approval
  to an authenticated MCP client with `elicitation: true` and publish static
  text `:resources` and `:prompts`. Approvals default to disabled. No stored
  data migration is required.

- MCP approval binds the exact validated map, including nested key types.
  A schema failure after a hook rewrite yields a generic client diagnostic.
  Use the server's `:on_validation_error` callback for private host evidence.
  Static catalogues detach their strings and advertise an empty template list
  when resources are configured.

- Agents accept an optional local `:rate_limiter` name. A host-supervised
  `ExAgent.RateLimiter` shares RPM, TPM, concurrency and 429/503 cooldowns
  across runs, stream dispatches, Fallback leaves and delegated agents.
  Admission can return `{:rate_limited, key, wait}` or `:rate_limiter_unavailable`.
  Google quota errors also expose a bounded, typed RetryInfo delay. Existing
  definitions and persisted continuations require no migration.

- Quota reservation, authorization and settlement replies share the effective
  run deadline. Handle `:deadline_exceeded` when a reply or queue wait expires,
  including waits formerly reported as `{:rate_limited, key, :unknown}`.

- `RateLimiter.reset_cooldown/3` accepts `:timeout`, with a 5,000 ms default.
  Match `:rate_limiter_unavailable` for absence before dispatch and
  `:result_unconfirmed` for a lost acknowledgement. Pass `timeout: :infinity`
  to retain the former indefinite wait.
  [Migration](guides/migration.md#set-otp-control-timeouts)
  Unused permits expire. Late settlement preserves dispatched quota, reported
  usage and open C7 intents.
  [Migration](guides/migration.md#handle-provider-quota-deadlines)

- `Tool.OutputLimit.new(offload: {module, handle})` stores large callable results
  by run and contributes `read_result` and `grep_result`. The included
  `Tool.ResultStore.ETS` enforces byte, entry and TTL limits. Durable records
  carry a preview and reference for ordinary callables. Existing truncation
  and published continuation formats require no migration.
- `Compaction.ClearToolResults` replaces older tool content in a request while
  preserving recent, pinned and signed exchanges. A following Summary can set
  `preserve_signed_prefix: true`. Compaction telemetry adds
  `estimated_tokens_saved`. Both editing and signed-prefix pinning in Summary
  are opt-in.

- Constructors and call boundaries validate known, unique options before IO.
  Invalid configuration raises `ArgumentError`. Operational failures retain
  their cause and partial result in `RunError`. Agent terminals use `ExAgent.Result`.
- `%ExAgent{}` fields match their options: `output_type` → `output`,
  `settings` → `model_settings`. Old fields raise `KeyError`. Persisted records
  do not change.
- `:instructions` accepts functions
  `(ExAgent.RunContext.t() -> String.t() | [String.t()] | nil)`, alone or mixed
  with strings. Functions run once per attempt, in list order, before capability
  `instructions/2`. They are recorded in the persisted request, never in the
  history. An exception or invalid return gives
  `{:capability_failed, ExAgent, :instructions, reason}`. Durable Composition and
  Flow steps reject them.
- Stock ReqLLM selects profiles from provider and wire protocol. OpenAI Chat,
  Responses, OpenRouter and Anthropic have explicit capabilities and history
  bindings. Migrate the old profile keys, reasoning options and request
  timeouts. Keep the mandatory tool arguments envelope. Token usage and cost
  preserve missing or partial evidence.
- `output_mode: :native` (additive) works on `:anthropic_messages_v1` when the
  catalogue declares `json.schema`. It sends `output_config.format` through
  stock's `output_config` option, next to the reasoning effort, with a copy of
  the schema reduced to what constrained decoding accepts; the full schema is
  still checked locally and a failed check asks the model for a correction. A
  schema with dynamic or free-form object keys raises in `ExAgent.new/1`.
  Gemini has no native mode.
- `output_mode: :prompted` (additive) returns a single Ecto schema without
  tools or native support, also on Gemini, OpenRouter and `:text_v1`. Each
  request carries a System instruction with the schema in canonical JSON;
  history never keeps it. Models receive a text request
  (`ModelRequestParameters.output_mode` stays `:text | :tool | :native`). The
  whole answer, or one Markdown fence around it, must be the JSON object; other
  text, schema and changeset errors ask for a correction within
  `:output_retries`. Durable composition steps refuse it with
  `{:unsupported, :composition_request_projection}`. Native-mode
  `ArgumentError`s now end with `use :tool or :prompted`.
- Google models resolve to the new `:gemini_v1` profile (Gemini API) with
  tools, streaming and both reasoning modes. Thought signatures on thought,
  text and function-call parts are stored in the continuation and replayed
  byte for byte; a changed or lost signature fails `:invalid_history` before
  IO, and with reasoning a response whose first call is unsigned rejects
  before any effect. Only `finishReason: STOP` authorizes tools or output, a
  named tool choice is sent as `ANY` with `allowedFunctionNames`, and
  `presence_penalty`/`frequency_penalty` reject (stock drops them). Parallel
  calls after the first carry stock's placeholder signature. A text or thought
  signature is bound to a SHA-256 of its content (`content_sha256` in the
  `gemini_signature` item): edited content is sent unsigned. Thoughts come
  from stock's reasoning details, one per part buffered and closed by a signed
  fragment when streamed. `reasoning_effort` accepts only the levels that reach
  the wire unchanged (`none`, `xhigh` and `max` raise). A Google text
  conversation saved on `:text_v1` reports `{:continuation_mismatch, :target}`
  under the new profile: continue it with `profile: :text_v1` or pass
  `foreign_history: :portable`.
- `prompt_cache` supports the Anthropic API: `true` or `[ttl: "5m" | "1h"]`
  enables stock ReqLLM's `anthropic_prompt_cache` and `anthropic_cache_messages`
  (breakpoints on the last tool, the last system block and the newest message).
  Cache reads are exact `usage.details["cached_tokens"]`; `[key: _]` raises.
  The cache options are merged into `provider_options` and win on their keys.
- `Models.ReqLLM.new/1` validates `:prompt_cache` against the resolved
  provider. A provider without prompt caching (Google, Groq…) or an option the
  provider cannot honour (OpenAI `ttl`, an OpenRouter or Anthropic `key`, an
  unknown `ttl`) raises `ArgumentError` at construction instead of returning
  `RequestError` `{:unsupported, :prompt_cache}` (or `:invalid_option`,
  `:unsupported_options`) from the first request. The request keeps the check
  for structs changed after `new/1`. Build models in a `try` or validate
  configuration at boot if the cache settings come from user input.
- `:skills` adds one constant instruction line per request pointing at
  `load_skill` (`ExAgent.Skills.Gate.instructions/2`). The catalog stays in the
  tool description and `agent.instructions` is unchanged. With an agent
  instruction that restrained tool use, GPT-6 Luna answered a matching request
  without loading the skill (0 of 3); with the line it loaded it (3 of 3).
- `:openai_responses_v1` sends a tool with `strict: true` when OpenAI strict
  mode leaves its envelope schema unchanged: every object property required, no
  additional properties and only common keywords (`type`, `properties`,
  `required`, `additionalProperties`, `items`, `anyOf`, `enum`, item counts,
  numeric bounds, `pattern`, `description`, `title`). Without it GPT-6 Luna
  dropped the mandatory `{"arguments": ...}` envelope on parallel calls and the
  run failed with `:invalid_tool_arguments`. Other tools keep `strict: false`;
  make optional properties required (nullable if needed) to opt in. The envelope
  check is unchanged.
- PDF parts reach OpenAI on `:openai_responses_v1` as a stock `input_file`
  (qualified live with `openai:gpt-6-luna`). OpenAI Chat and the OpenAI
  `:text_v1` profile still reject them with `{:unsupported, :modality}` before IO.
- An `image_url` part with a base64 `data:image/...` URL is sent inline as image
  bytes: an Anthropic base64 source, a data URL on OpenAI. Anthropic used to
  receive it as a URL source and answered HTTP 400. A data URL that is not a
  base64 image fails with `:invalid_image_url` before IO.
- A tool call's timeout counts from its dispatch. Its admission (preparation
  hooks, argument validation, permissions, a synchronous `:approve`) has a
  separate budget of the same length, within the run deadline. A call stopped
  during admission is recorded `:not_executed` and the run fails with the new
  reason `{:tool_admission_timeout, name}`; it used to be `:unknown` with
  `{:tool_execution_failed, name, {:exit, :timeout}}`. A call can take up to
  twice its timeout end to end.
- Tools validate logical arguments and results. Use `requires_approval: true`
  for mandatory review. Toolsets compose names, selectors and approval floors.
  Reserve the `final_result` prefix for typed output, including unions;
  Toolset names with that prefix raise `ArgumentError`.
- `ExAgent.Output.function(name, schema, fun, opts \\ [])` (additive) is an
  output function: the model fills `schema` through the output tool `name`, and
  `fun.(struct, ctx)` runs once, after `:output_validators`, to produce
  `Result.output`. `{:retry, message}` or a raised `ExAgent.ModelRetry` counts
  toward `:output_retries`; `{:error, reason}`, an exception or another return
  fails with `{:output_function_failed, name, reason}`. With a continuation or
  in a durable composition the value must be exact JSON, or the run fails with
  `{:output_not_persistable, name}`. Tool mode only. A crash before the result
  is persisted calls the function again, so it must be pure or idempotent.
  `ExAgent.ModelRequestParameters` adds `output_functions` (default `[]`).
  Persisted format: an output function forces the named output descriptor
  (version 2) and marks its branch `"kind": "function"`; descriptors without
  functions are unchanged, and resuming with a function swapped for a plain
  output (or the reverse) fails with `:continuation_output_changed`.
- Capability v2 replaces state callbacks with phase hooks and a model-request
  projection. Migrate custom hooks and handle confirmed tool returns separately
  from failures and uncertain outcomes.
- `Memory.capability/2` reads through the tool by default. `preload: true`
  and preload options without a mode now place bounded notes in the user
  projection once per attempt. System preload requires `mode: :system`,
  a read-only tool and an operator-managed scope. New agent C7 records bind
  the versioned projection policy. Earlier records keep their original tool
  schema and captured intents. [Migration](guides/migration.md#preload-memory-at-user-authority)
- `Memory.preload/3` applies `:max_bytes` to the full block, like the
  capability. It returns an empty string when the framing cannot fit.
  Agent C7 frames with `memory_preload` also bind an absent Memory capability.
  Use a new definition for future runs that add Memory. Legacy frames without
  `memory_preload` can resume after adding Memory if their existing checks pass.
  [Migration](guides/migration.md#preload-memory-at-user-authority)
- `Memory.Postgres` disables Ecto query logging and query telemetry on scope
  reads and writes. Count commands with `[:exagent, :memory, :command]`,
  which exposes only the command and status.
- Tools stream application data with `ExAgent.RunContext.emit/4` (additive):
  `{:tool_data, %{step, call_ref, tool, part_id, name, data,
  transient}}` in `run_stream/3` and as an `ExAgent.Event` (content `data`).
  `data` is a JSON object of at most 64 KiB, `id:` reconciles a UI part and
  `transient: true` keeps it out of a Server's replay buffer. Up to 256
  emissions per call; then `{:error, :tool_data_limit}`, and the call's
  outcome never changes. The new run and Server request option
  `child_events: :all` streams the elements of `run_child/4` children as
  `{:child, lineage, element}` (Server: Events with the child's lineage).
- Capabilities can answer and deny (additive): `before_model_request/3` may
  return `{:skip, response}` and `on_model_request_error/4`
  `{:recover, response}`, with a final text-only answer validated like a
  model's, which `after_model_request/4` cannot extend with tool calls or
  thinking and whose recovered request keeps its accounting checks; `before_tool_call/3` may return `{:skip, {:deny, message}}`, which
  settles the call `:denied` without consulting permissions or the approver.
  A skip makes no request (zero usage, no model telemetry, not counted in
  `request_count`); a recovered request keeps its recorded usage and the
  answer has `usage: nil`. Both fail a durable run with
  `{:unsupported, {:capability_skip | :capability_recover, :continuation}}`.
  Durable compositions record a denial as the new `call_reject` reason
  `"capability_denied"`. Behaviour change: `on_model_request_error/4` now runs
  after the failed request's span and telemetry close, so the `reason` of
  `[:exagent, :model, :request, :exception]` is always the request's failure.
- ReqLLM usage counts a dimension only with provider evidence. Zero-filled
  counters are unavailable, and Anthropic never reports reasoning separately.
  A cost with an unknown billed dimension is partial: `cents` is nil and the
  known subtotal is kept. With no billed dimension known (for example a zero
  report alongside output) the cost is unavailable, never a zero subtotal. This includes OpenAI responses without cache
  evidence. Profiles declare input semantics, so `gen_ai.usage.input_tokens`
  is exported. An incomplete adapter terminal emits
  `[:exagent, :model, :request, :stop]` with its `finish_reason` and tokens.
  A report with one measured token total and the other missing has
  `usage_status: :partial`.

### Stateful runtime, events and workflows

- Model attempts prepare their Telemetry metadata directly. Demand streams
  checkpoint accepted fragments and assemble the binary response if the
  guardian has to report a worker exit. Progress callbacks receive complete
  binary prefixes.
  [Load measurements](guides/observability.md#model-attempt-and-stream-load)

- **Durable tool batches and confirmed cancellation.** Composition and Flow
  use the bound for escaped canonical JSON in the journal reservation. A
  rejected batch reports required bytes and the configured checkpoint cap.
  If an operator wins cancellation, the live C7 agent or workflow returns
  `:cancelled` with the confirmed partial.
  [Migration](guides/migration.md#handle-durable-workflow-tool-batches-and-cancellation)

- Native OpenTelemetry pins `exagent.gen_ai.v3` to GenAI v0.1.0. Flow and
  Composition emit `invoke_workflow`. Inference records proven compaction and
  correlates each dispatch with Telemetry. Memory and Plan report their
  operations. Optional metrics include split input and output token
  histograms and workflow/tool durations. Opt-in redacted JSON now lives
  under `exagent.content.*`. Trace joins use `exagent.call_ref`.
  [Migration](guides/migration.md#move-dashboards-to-genai-v0-1-0)

- If C7 finish commits before an active abort, the Server publishes the
  finish and returns `{:error, :run_not_active}` to the abort caller.
  The owner observes external cancellation and reconciliation, emits the
  confirmed cancellation and allows the queue to advance. The cancellation
  partial includes committed model admissions. A replacement owner shows a
  blocked turn and accepts its original run ID for cancellation. A blocked
  owner refuses fresh admissions until recovery.
  [Migration](guides/migration.md#cancel-an-agent-turn-with-a-lost-model-response)

- `Flow.new(kind: :map, template: step, ...)` runs a versioned branch template
  for each item in a bounded JSON manifest. The create CAS confirms the
  ordered inputs. Results, cassette paths and recovery use the item IDs.
  [Migration](guides/migration.md#map-a-flow-over-a-list)

- A tool-output veto or a missing verdict withholds the tool return from
  progress, partial results, finish events and traces. The receipt keeps its
  effect status and available usage. Event v2 adds `content_withheld` and
  `usage` to `:tool_call_finished`. Frame3 retains private evidence for
  reconciliation and reads earlier records. Use `content_withheld` to detect
  a withheld receipt, including one with `status: :succeeded`.
  [Migration](guides/migration.md#read-withheld-tool-returns)

- Server turn options accept additional `:usage_limits`. The original
  limit is available across C7 resume. Admission keys can be encoded for
  HTTP clients. Run and logical model requests carry bounded
  `:namespace` metadata without adding a metric tag.
  [Migration](guides/migration.md#operate-tenant-jobs-and-http-turns)

- C7 closes an agent turn when cancellation leaves only unconfirmed model
  requests. The journal keeps their unknown cost. The Server removes the
  provisional turn, emits `payload.status: :cancelled` and drains the queue.
  Unconfirmed tools and callbacks still require reconciliation.
  [Migration](guides/migration.md#cancel-an-agent-turn-with-a-lost-model-response)

- A recovered Flow exposes retry bindings for eligible branch model
  intents. An authorized retry requires explicit acceptance of possible
  duplicate cost. Resume sends the saved request and reuses confirmed work.
  [Migration](guides/migration.md#retry-a-lost-flow-branch-request)

- Read every `:server_request_cancelled` from `payload.status`. Active
  turns keep partial accounting. C7 reports `:uncertain` at the journal
  revision when an effect still needs reconciliation. Eval Online grades
  confirmed cancellation events and keyed queue receipts.
  `Conversations.stop/3` confirms the owner exited and the queued live
  keys were resolved. An unconfirmed write emits an event with unconfirmed
  persistence and returns `{:error, :result_unconfirmed}`. The original key
  remains available for receipt lookup. Event v2 and Store formats stay the same.
  [Migration](guides/migration.md#read-cancellation-and-orderly-stop-acknowledgements)

- `Continuation.get/2` exposes the stored path and versioned references
  of an effect's leaf. Effect authorizers receive the same `:leaf` in
  their target. Pass a terminal workflow's `:continuation` directly to
  `Flow.resume/3` or `Composition.resume/3` to read the stored result.
  [Migration](guides/migration.md#recover-or-close-a-lost-workflow-model-request)

- C7 confirms keyed queue cancellations by CAS on the admission receipt.
  `Server.receipt/3` and same-key retries return `:cancelled_before_start`
  until the original expiry. Its event shares the positive receipt revision.
  An unconfirmed write fences the turn while the owner checks the receipt.
  Generated LiveView and Eval.Online consume the recovered terminal.
  [Migration](guides/migration.md#recover-a-queued-cancellation-by-its-admission-key)

- Observed Fallback requests have an internal `exagent.model_request`
  span for the logical accounting and a client `chat {model}` span per
  observed leaf. Count attempts with the boolean
  `exagent.attempt.dispatched=true`, set at model callback entry. A
  redactor can exhaust the deadline before entry. The integrated ReqLLM
  bridge enriches each dispatched leaf's span.
  [Migration](guides/migration.md#query-fallback-traces-by-request-or-attempt)

- Model attempt Telemetry emits a start and stop at each adapter dispatch,
  including each Fallback leaf and retry. The events identify the leaf and
  report its outcome, elapsed time and qualified usage. Cassette replays
  count only as logical requests. Fixed `exagent.model.attempt.*` series
  have their own source alongside logical requests and ReqLLM histograms.
  [Migration](guides/migration.md#measure-model-attempts)

- Stop, Server attach/detach, Jobs cancel and MCP server close accept the
  demand ACK's relative `timeout:`. The 5,000 ms default includes owner
  lookup. Migrate positional stop reasons to `reason:`. Conversations
  validates its required start options in the caller with `ArgumentError`.
  [Migration](guides/migration.md#handle-process-and-mcp-acknowledgements)

- Event v2 adds optional `payload.output_name` to successful tool-output
  terminals. It is the selected branch and survives content stripping.
  [Migration](guides/migration.md#typed-streams-and-event-v2)

- Error counters tag typed Store, quota and handoff diagnostics by reason.
  The internal emitter `Telemetry.execute/3` is hidden from HexDocs.
  [Migration](guides/migration.md#telemetry-and-traces-without-content)

- A confirmed `Server.abort_run/3` for a paused or resumed C7 turn emits
  `:server_request_cancelled` with the original run and request IDs.
  The event carries the cancellation revision, including after a
  `Server.checkpoint/2` retry. Its status is `:cancelled` or `:uncertain`
  when an effect still needs reconciliation. Eval Online accepts the
  confirmed `:cancelled` event. The CAS retires the unfinished turn
  and preserves earlier accepted history. Queued turns can start
  once the cancellation and any outstanding effects are settled.
  When `Server.supply_result/4` closes an uncertain cancellation, a
  confirmed `:cancelled` event carries the reconciliation revision.
  [Migration](guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)

- After a Composition or Flow owner dies during a model request,
  `Continuation.reconcile_model/5` accepts a verified response and portable
  model state for that leaf. Cancel and overdue expiry can close a workflow
  with only model intents unconfirmed. A terminal read preserves confirmed
  steps, and the journal keeps uncertain intents until explicit pruning.
  [Migration](guides/migration.md#recover-or-close-a-lost-workflow-model-request)

- `Server.abort_run/3` accepts the run ID from an admission receipt.
  Cancelling a queued turn frees its bytes and emits
  `:server_request_cancelled` with status `:cancelled_before_start`.
  A paused C7 turn cancels against the observed journal revision and run ID.
  [Migration](guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)

- `Conversations` shares one cold activation per key and node.
  `max_activations:` caps cold keys (default 16). The per-key
  `max_activation_waiters:` limit (default 128) returns
  `{:error, {:start_failed, :activation_queue_full}}` at capacity.
  Caller expiry releases its wait slot. The independent `factory_timeout:`
  (default 5,000 ms) stops option preparation with
  `{:error, {:start_failed, :factory_timeout}}`. If OTP may still complete
  a dispatched start, the key stays reserved and later admission checks
  the registered owner. Activation metrics tag only a fixed status.
  [Migration](guides/migration.md#cancel-turns-by-receipt-and-bound-cold-activation)

- `Conversations.ensure/3` and `call/4` share one caller deadline across
  owner lookup and activation. `call/4` uses the remainder when it waits
  for a superseded owner or retries on a replacement. A new key at
  `max_activations:` returns `{:error, {:start_failed, :activation_capacity}}`.
  A missing manager returns `{:error, :unavailable}`.
  [Migration](guides/migration.md#handle-conversation-activation-limits-and-deadlines)

- A durable Flow branch can certify a pure validator's veto of a confirmed
  output-tool response. The branch closes after its subtree drains.
  `:collect` retains the failure for merge and `:fail_fast` stops admitting
  branches. Recovery after certification closes the branch from the journal.
  Declare pure validators and version their chain in the branch's
  `:output_ref`. [Migration](guides/migration.md#certify-flow-output-vetoes)

- Flow adds `RunError.hint` when an undeclared validator blocks certification.
  The live error tells callers when to declare validators with `{:pure, fun/1}`
  and carries the original failure reason.
  [Migration](guides/migration.md#certify-flow-output-vetoes)

- Opt in to OpenTelemetry links across C7 pause and resume with
  `OpenTelemetry.new(link_continuations: true)`. The pause CAS stores just
  the recording span's identifiers. The next attempt uses its current
  parent context and links to that span. Existing records restore as before.
  Upgrade every reader and writer of the shared Store before opting in.
  [Migration](guides/migration.md#link-paused-and-resumed-traces)

- `Server.send_message/3`, `steer/3` and `receipt/3` accept a caller
  `:timeout` (default 5,000 ms). The run deadline governs execution.
  A keyed submission can change its caller timeout across attempts and
  recover the same receipt.
  [Migration](guides/migration.md#set-otp-control-timeouts)

- Server and Session use a compact buffer for short event histories. They
  build the sequence index after 32 retained events to seek deep pages.
  [Load measurements](guides/observability.md#offline-load-measurements)

- `Server.receipt/2` returns `{:error, :receipt_not_durable}` for a missing
  process-local receipt, including with a snapshot Store. Reconcile after
  owner loss before resending. Recovery across restarts requires C7 and
  the same retained atomic Store. `Server.new_admission_key/1` now names its
  positional integer TTL in the error for invalid input.
  [Migration](guides/migration.md#recover-a-turn-admission)
- The keyed resend still checks `:max_input_bytes` before receipt lookup.
  Request options and the request ID count toward the limit. Query
  `Server.receipt/2` with the key alone to recover the admission.
  [Migration](guides/migration.md#recover-a-turn-admission)
- Flow's concurrent resume tests synchronize before minting the claim lease.
  The approval-drain tests observe branch exit before releasing its sibling.
  Auxiliary PostgreSQL test repos use the configured test connection.

- Flow's offline approval-drain tests synchronize branch progress explicitly.
  Checkpoint retry tests expire the fixture lease after replay.

- Tool observations use one opaque `call_ref` per model request and provider
  call in a run. Events, pending items, handoffs, telemetry, OTel, Eval and
  the dashboard share it. C7 reconstructs it from stored request evidence
  and uses the legacy projection when the evidence is absent.
  [Migration](guides/migration.md#correlate-tool-invocations)

- The generated LiveView reads Server events on demand. One ready notice per
  attached reader replaces per-event messages in the chat mailbox. Batches
  support event and ETF byte limits. On a gap the view reloads its history
  page, the bounded root draft, pending approvals and any unresolved admission
  receipt. The chat projection includes Jobs activity. Existing host views
  can adopt the same loop. [Migration](guides/migration.md#phoenix-chat-and-job-integrations)

- A retained root terminal from the same conversation owner and request can
  unlock the generated chat after its admission receipt expires. Port the
  terminal matching and expired-receipt recovery to previously generated hosts.
  [Migration](guides/migration.md#phoenix-chat-and-job-integrations)

- Terminal events and the `:visible_text` and `:chat` history projections use
  declared Jason encoders for accepted structured values, including embedded
  structs. The Ecto embedded dump is the fallback. Both paths use the run's
  payload byte limit. An oversized projection yields
  `%{serialization_error: true}` in `payload.output` and a hidden history row.
  `Server.chat/3` returns the original value. `Event.strip_content/2` clears
  the projected value. [Migration](guides/migration.md#results-and-output-unions)

- The runtime guide has a runnable POSIX Mix batch with a Ctrl-C bridge, a batch
  deadline and atomic publication after the final accepted output. It also
  shows how a tool return closes a delegation tracked from stream progress.
  [CLI recipe](guides/runtime-and-events.md#cancel-a-mix-batch-with-ctrl-c)

- `:run_finished` projects an accepted Ecto value to JSON. Read the object from
  `payload.output`. A schema's custom Jason encoder still applies. The default
  Ecto dump observes the run's payload byte limit. `Server.chat/3` returns the
  original value. `Event.strip_content/2` clears the projected value.

- When a Server's `:model_codec` map omits `:dump` or `:load`, its startup
  `ArgumentError` names the missing field. Handle the exception by class or
  update checks for the generic continuation error text.
- The offline `examples/supervised_approval.exs` script restores a supervised
  conversation, recovers its admission receipt and resumes the reserved run.
  The documentation gate checks runtime API references and model setting names.

- Job completions start a Server turn with `Message.Part.JobNotice` containing
  `job_id`, terminal `status` and `tool_name`. Bind `Jobs.tools/2` or
  `Jobs.Durable.tools/2` to the originating scope so the model can fetch
  results and diagnostics with `job_status` and the notice's `job_id`.
  Replace parsing of `Jobs.notification/1` and
  tagged user messages with typed matching. In a Server `:run_started` event,
  the notice prompt is a map with `"type" => "job_notice"`. The generated
  chat shows a job activity row through the new `:chat` history projection.
  Existing histories and durable delivery receipts restore directly.

- Both Jobs backends return `%Jobs.Job{}` from `status/2` and `wait/3`.
  Volatile snapshots keep their timestamps. Durable snapshots keep the
  persisted `:notification` receipt. `wait/3` and `wait_job` leave configured
  completion notices active. For query-only delivery, use `notify: nil`
  for volatile jobs or a `nil` Server destination for durable jobs.
  [Migration](guides/migration.md#job-queries-retry-measurements-and-mix-arguments)

- **Breaking** — Replace zero-budget waits with `status/2`. Both backends
  accept positive millisecond budgets in `wait/3`. The `job_status` and
  `wait_job` tools share one JSON projection. Read `job_id`, `code` and
  `message` when `status` is `"unknown"`. Confirmed snapshots omit absent
  optional fields. An unavailable PostgreSQL Repo returns `:unavailable`.
  [Migration](guides/migration.md#job-queries-retry-measurements-and-mix-arguments)

- An exit reason alone no longer permits retry after dispatch, including an
  explicit stop with `:normal` or `{:shutdown, :idle}`. Remote commands pin the
  owner before dispatch. Losing a steering handle lookup returns `:unavailable`.
  Update generated chat views to carry the unconfirmed request ID across
  reconnects and keep Send disabled until admission is confirmed.
- MCP stdio now requires JSON-RPC 2.0 and the same typed result blocks as
  HTTP. Fix peers emitting untyped content. Both transports redact OTP crash
  diagnostics. Treat unrecognized HTTP 5xx responses and a forwarded direct
  `{:error, {:jsonrpc_error, -32004}}` as unconfirmed effects to reconcile.

- `Server.chat/3` waits for the run outcome. `send_message/3` and `steer/3`
  always return the same receipt shape with the reserved run and request IDs.
  Replace keyed chats from earlier candidates with `send_message/3` and
  `queue: false` to preserve idle-only admission and the stored fingerprint.
  Keep the original key and input for retries or `Server.receipt/2`.
  Process and Store admission uncertainty return
  `{:delivery_unconfirmed, request_id}`. The default conversation window
  holds 256 live chat and Jobs keys. New chat keys default to 15 minutes.
  Stored key expiries and Jobs notice keys are preserved.
  [Migration](guides/migration.md#recover-a-turn-admission)

- New receipts require an expiry at most 4,381,367,295 ms ahead of the admission
  clock. Handle `:idempotency_expiry_out_of_range` for hand-built keys. Expiry
  responses commit the clock watermark and prune expired entries. Queue
  and cancellation events carry the reserved run ID. A supervised ETS table
  identifier supports keyed C7 admission, and generated chats validate the key's
  timestamp when restoring it from the URL. [Migration](guides/migration.md#recover-a-turn-admission)

- Replace `max_wait: n` in `Jobs.tools/2` and `Jobs.Durable.tools/2` with
  `max_wait_seconds: n`. The model still calls `job_status` and `wait_job`
  with the same schemas. In earlier 3.0 candidates, rename Elixir calls to
  `Durable.job_status/2` and `Durable.wait_job/3` to `Durable.status/2` and
  `Durable.wait/3`. Direct waits take milliseconds.
- Fallback retry handlers now read `delay_ms` in place of `delay` (same
  millisecond value). Metric reporters give known run failures such as
  `tool_requires_deferral` and `deferral_unsupported` distinct series.
  Update dashboard filters that previously counted these under `other`.

- `Server.Snapshot.new/1` checks the v4 reader's fields before returning.
  Pass a binary ID, a nonnegative revision and JSON objects for metadata and
  optional provider state. The returned objects have string keys.
- `Event.new/1` checks the v2 envelope. Handle a `nil` cursor on events without
  an emitter. Exporters should consume only documented fields for their event
  type. `strip_content/2` projects atom- and string-keyed payloads, including
  nested errors. Terminal and partial usage and `Runtime.info/2` preserve
  qualified counts and omit arbitrary model details.

- **Breaking.** Server attach/detach, Conversations stop and MCP client operations
  return `{:error, :unavailable}` for an absent owner. Replace OTP exit handlers,
  MCP's `:client_not_running` and stop's `:not_found` with this match. An
  unacknowledged command or a timed-out conversation activation returns
  `{:error, :result_unconfirmed}`. Direct MCP calls with a known uncertainty cause
  wrap it as `{:error, {:result_unconfirmed, cause}}`. Generated tools return
  `{:unknown, cause}`. Reconcile before retry. Valid JSON-RPC errors retain their codes.
  Configure HTTP through `MCP.Client.start_link/1`. The worker helpers are internal.

- `Event.strip_content/1` now returns empty envelope metadata for every event
  type. Migrate external consumers that need trusted host fields to
  `Event.strip_content(event, metadata_keys: [:region, "release"])`. Keys match
  exactly and each selected value travels in full.
- Message, participant, event, run context, Server snapshot and skill builders
  now reject unknown and repeated keyword options with an `ArgumentError`
  naming the keys. Correct misspellings such as `:finish_reasn`, supply each
  option once, and pass a keyword list to `RunContext.new/1`.
  Existing conversation histories and checkpoints require no conversion.

- Server and Session reads return `{:ok, value}` and accept `timeout:`.
  Handle `{:error, :unavailable}` on owner loss or timeout. Event replay now
  returns `{:ok, %{items: events, cursor: cursor}}`. Use `Server.history_page/2`
  for recent and earlier byte-bounded history. Update host-owned generated
  chats to page by revision and render accepted finals under an output guard.
  See [runtime migration](guides/migration.md#runtime-reads).

- Composition and Flow steps now accept `ExAgent.Plan.capability/1`. Each
  request binds the checklist reminder to its node's confirmed effective
  tool arguments. A reviewer can edit the pending checklist when the step
  has no tool-input guardrail. Existing workflow records require no migration.

- Composition and Flow persist a failed step when model request admission
  refuses its usage limit, step deadline or provider quota before an intent
  and the branch has drained. Collect can run the remaining branches. Read
  the portable reason from the step's `error["details"]["reason"]` on run
  and resume. The Writer binds the refusal to the node, attempt and live
  owner. An ordinary agent continuation refused before its first model
  intent stays claimed. Reconcile host callbacks before recovering its lease.
  Existing records need no conversion.

- Streaming emits typed elements. Server text events use
  `send_message(stream_text: true)`. Update Event v2, terminal and telemetry
  consumers, including request correlation and content-redacted observability.
- Local Conversations activate keyed Servers, track attachments and stop idle
  conversations. Snapshot writers use revisions and replay identical saves.
  Runtime inspection exposes redacted summaries and persisted expiration.
- `ExAgent.Conversations` takes `registry: :local | :global | {module, opts}`
  (an `ExAgent.Conversations.Registry` adapter). `:global` names owners across
  connected nodes and requires a durable `:continuation` on an atomic, durable
  Store; `ensure/3` raises `ArgumentError` otherwise. When a partition heals,
  the owner that is not kept finishes its current run, cancels its queue with
  reason `"superseded"` and stops with `{:shutdown, :superseded}`.
  `Conversations.via/2` raises `ArgumentError` for a manager that is not
  running, and `whereis/2` no longer returns an owner that already exited.
- Composition and Flow are stable APIs. Use `steps:`, tagged callback returns
  and `ExAgent.Coordination.Result`. Preserve compatible callback versions for
  in-flight workflow records.
- `Coordination.handoff(session, to)` is removed; use `ExAgent.Session.handoff/3`,
  which also accepts `:timeout`.
- A Server without `:pubsub` keeps `:text_delta` events for `events_since/2`.
  It drops them only with `event_buffer: false`.
- `[:exagent, :run, :exception]` `reason` and `Event.strip_content/1` carry
  the bounded diagnostic instead of the UI projection. `Event.error_payload/1`
  and `persistence.error` add `diagnostic`. Match `reason.type`.
- **`ExAgent.Jobs` replies are tagged and name an unreachable store.** `list/1,2`
  returns `{:ok, jobs}` or `{:error, :unavailable}` instead of a bare list.
  `status/2` and `wait/3` add `{:error, :unavailable}` (the store did not reply
  in time; a read has no effect to confirm). `cancel/2` adds `:unavailable` (the
  store was absent before sending) and `:result_unconfirmed` (the call exited
  without a reply; the job may have stopped). `start/4` adds `:unavailable` and
  `{:delivery_unconfirmed, id}`. Migration: match `{:ok, jobs}` from `list`, and
  after `:result_unconfirmed` or `{:delivery_unconfirmed, id}` read `status/2`
  with the same id instead of retrying blindly.
- Server, Session and Jobs states inspect with identifiers and status only, so
  crash reports omit content. An unknown Server call returns
  `{:error, :unsupported_request}`.
- An owner explicitly discarding an unread call on shutdown returns
  `{:error, :unavailable}`, and
  `ExAgent.Conversations.call/4` retries it on a new owner. Idle eviction waits
  for an empty mailbox. A waiting continuation Server rereads its writer fence
  and cancels a superseded queue; `send_message`/`steer` can return
  `{:error, :superseded}`. A Server adopts its own interrupted attempt.
  `Conversations.stop/3` defaults to `{:shutdown, :stopped}` and emits
  `:server_request_cancelled` and `:server_stopped` with reason `:stopped`.
  Match `{:shutdown, :stopped}` in monitors and treat `:unavailable` as not
  delivered.
- A step or branch that exhausts `max_steps` is a confirmed `:failed` node.
  A `:collect` Flow runs the other branches, and rereading returns
  `{:workflow_failed, error}`. Durable composition records gain the
  `node_fail` operation without a new version; 2.x readers reject such records, so do not mix
  versions during a deploy. Usage limits before IO, a validator `{:fail}` and
  model errors still leave the step running and the record claimed. A live
  failed Flow branch returns its own reason. `step_result` adds `output_name`.
- A call naming a tool the request did not offer gets one correction in durable
  Composition and Flow too, as in a plain run, instead of ending the run. The
  tool batch persists `max_retries: 1` for that name; 2.x readers reject such
  records, so do not mix versions during a deploy. A batch that 2.x opened keeps
  its zero budget when 3.0 resumes it. Migration: a durable workflow that relied
  on the immediate failure now sees a `:validation_error` with
  `{:unknown_tool, name}` first, and `{:tool_retries_exhausted, name, _}` on a
  repeated call.
- Tool observation uses declared names and opaque, run-scoped references.
  **Migration:** match `:tool` instead of `:name` on tool previews and
  `:tool_name` on tool Event payloads, and `:call_ref` instead of
  `:tool_call_id` or `:call_id`. Older JSON exports omit the legacy tool
  fields. `Runtime.pending/2` reports `:call_ref` and a fresh per-read
  `:operation_id`. Telemetry tool stops use `:call_ref`. OTel puts that same
  reference in `exagent.call_ref`. Use the trusted
  `Server.pending/2` or `Continuation.pending/2` request for decisions.
  Stored records and trusted model messages keep their original provider IDs.
- The read-only `exagent_dashboard` 0.1.0 companion package in `dashboard/`
  follows the 3.0 Runtime event projection. Move configured redactors and
  inventory callbacks to a named entry under `config :exagent_dashboard, :pages`
  and pass `config: :name` in the router. Authorization is refreshed for each
  Store read, and cursors belong to the resolved Store and namespace.
  Continuations indicate outcomes that require reconciliation. Each refresh
  has a one-second read budget, and Usage shows mixed token provenance.
  Prepare dashboard dependencies for the offline `bin/check` stage, which
  requires an ExUnit completion receipt.

### Persistence and host operation

- `Continuation.Recovery.Policy.default/1` supplies version 1 of the built-in
  recovery policy. It closes model-only uncertainty by default, permits one
  authorized linked retry for a read, and settles a write through its bound
  read-only lookup when the service confirms an outcome. Opted-in
  `Jobs.Durable` workers use the same policy on Oban redelivery and snooze
  after a confirmed decision to resume or report the terminal.
  [Migration](guides/migration.md#enable-automatic-recovery-for-oban-jobs)

- One `Continuation.Recovery` worker can rotate trusted namespaces.
  `:on_ready` redelivers the exact ready revision after `:resume`
  authorization, including after restarts. Generated chat supports the
  `:system` actor and deduplicates resume jobs by reference.
  [Migration](guides/migration.md#adopt-supervised-continuation-recovery)

- An initial spend refusal with an unknown delay keeps a certified
  effect-free Job ready. The existing Oban delivery checks the budget
  again after five seconds, bounded by the Job's deadline and receipts.
  [Migration](guides/migration.md#enable-automatic-recovery-for-oban-jobs)

- The recovery sweeper opens journals for expired claims, uncertain
  runs and ready candidates when opted in to wakes. ETS and PostgreSQL
  seek candidates by scope and effective lease
  horizon. Backfill legacy leases with `Store.Postgres.rebuild_run_headers/1`
  before applying Store migration 6 to index the projections. Doctor checks
  projection coverage and the index with `--check-recovery`.
  [Migration](guides/migration.md#index-postgresql-recovery-candidates)

- Workflow checkpoints project branches from one validated ledger. ETS and
  PostgreSQL reuse the journal validation performed under the write lock.
  Each effect retains a separate intent and outcome commit. Existing
  readers accept the same C7 documents.
  [Measurements](guides/observability.md#continuation-transition-load)

- Hosts can supervise `Continuation.Recovery` for a Store namespace.
  It scans by Store time and applies authorized C7 recovery with a versioned
  policy. `Conversations.drain/2` closes local admission, finishes the current
  turn and confirms queued cancellations before exit.
  [Migration](guides/migration.md#adopt-supervised-continuation-recovery)

- C7 staggers the first heartbeat by claim. PostgreSQL uses four
  statements for a warm renewal, with a fresh projection and clock
  sample after the root lock. [Measurements](guides/observability.md#continuation-lease-renewals)

- **Custom Store checks and Jobs admission.** ContractCase rejects a broken
  atomic declaration and verifies divergent Session writes. Header adapters
  can filter physical keys with `Store.agent_key_in_namespace?/2`. Durable
  Jobs submission reports the same schema mismatch as Doctor before enqueueing.
  [Store migration](guides/migration.md#use-the-public-store-apis) ·
  [Jobs migration](guides/migration.md#operate-tenant-jobs-and-http-turns)

- C7 validates a captured model request with the trusted leaf agent and
  codec after authorization and before committing a new `retry_effect/4`.
  Pass `:agent` and `:continuation` for new model retries. A failed check
  leaves the original intent available for reconciliation.
  Agent, Server, Flow and Composition use the full v1 resume reference
  and distinguish a stale reference from a matching revision whose state
  blocks resume. Fallback leaf codecs require `dump/1` and `load/2` before
  writing. Continuation details expose the Store's UTC `:lease_until` in
  milliseconds.
  [Migration](guides/migration.md#migrate-continuation-recovery-calls)

- C7 claims and renewals use the Store's clock to grant `:lease_ms`
  and enforce UTC deadlines. The writer projects the acknowledged duration
  from send time on its monotonic clock. Historical absolute claims and
  existing records still restore.
  [Migration](guides/migration.md#use-independent-continuation-deadlines)

- Use `ExAgent.Store.ContractCase` in ExUnit to check a custom Store's snapshot
  round-trips, namespace isolation and deletion. The suite exercises advertised
  CAS, optional Session callbacks and supported header cursors.
  [Store guide](guides/durability-and-approvals.md#test-a-custom-store)

- The C7 writer retries lease renewals that are confirmed to have rolled
  back while the stored lease is still valid. PostgreSQL rejects expired
  or stale renewals without timing out the connection. A Server interrupted
  by lease loss can close the turn with `abort/2` after the stored horizon.
  [Migration](guides/migration.md#use-independent-continuation-deadlines)

- Jobs and their query tools expose qualified usage and estimated cost.
  Doctor can check the durable Jobs schema with `--check-jobs`.
  A missing Jobs table or incompatible admission SQL gives an actionable
  reason. [Recovery](guides/recipes/continuation-jobs.md#recover-a-job-after-node-loss)

- The owner of an agent, Flow, Composition or durable Job claim renews its
  lease while running. `:lease_ms` is the recovery window. Run deadlines
  and expiry still apply. Lease loss reports `:continuation_lease_expired`
  or `:continuation_lease_unconfirmed` with a recovery hint. PostgreSQL updates
  a compact lease row under the journal lock. Existing records restore.
  [Migration](guides/migration.md#use-independent-continuation-deadlines)

- C7 writers reclaim temporary outcome-sizing and intent-validation memory
  before waiting on external effects. Cleanup reserves count worst-case
  identifier escapes arithmetically at the same byte boundary.

- Keyed PostgreSQL turns use Store migration 5. PostgreSQL and ETS index
  receipts by key and commit a queued cancellation and the expiry watermark
  together. Earlier v1/v2 receipts remain readable through their TTL.
  Targeted C7 cancellation reuses the validated history when retiring the
  provisional turn. `mix exagent.install` generates migration 5 and Doctor
  checks it with `--check-store`.
  [Migration](guides/migration.md#postgresql-turn-admission-receipts)

- `Continuation.get/2` and `Server.continuation/2` expose
  `:continuation` for ready or approved runs. Use that revision's
  reference with the saved configuration when resuming.
  [Migration](guides/migration.md#resume-jobs-queued-by-23)

- Durable Jobs defer a local or shared quota refusal certified before the first
  model intent. The claim and retry time change in one C7 commit. Oban snoozes
  the delivery within the job's deadline. `Job.error` exposes a bounded quota
  or expiry diagnostic. When preparation may have effects, the claim stays
  held and `Job.error` includes the quota cause and the need for host recovery.
  Existing SQL migrations and job arguments apply.
  [Migration](guides/migration.md#defer-durable-jobs-on-provider-quota)

- Durable Job snapshots expose `Job.diagnostic` and a UTC
  `Job.retry_at` for certified quota waits. Missing quota SQL 1 records a
  recovery diagnostic and keeps the claim. The worker completes a held
  refusal without a quota snooze. C7 reads earlier refusal records.
  [Migration](guides/migration.md#defer-durable-jobs-on-provider-quota)

- Partitioned `bin/check` accepts Hex packages with reordered TAR entries
  and file inventories. It still checks member contents and headers,
  package metadata and archive checksums. Offline ReqLLM, OpenTelemetry
  and Eval fixtures wait for the signals that govern request and worker
  progress.

- **Breaking** — C7 writes and operator run pages use Store SQL migration 4.
  Apply it after version 2 and rebuild the derived headers on existing
  inline or segmented tables. `mix exagent.install` generates the migration.
  Missing SQL 4 objects return `{:store_migration_required, 4}` from C7 writes
  and run pages. Doctor's `--check-run-headers` checks the schema and verifies
  each header against its journal. When a projection is missing,
  run pages return `:run_header_missing`. The administrative verifiers and
  Doctor include the journal's namespace and logical ID. Server and
  LiveDashboard surface the migration action.
  ETS and PostgreSQL commit each run header with its source revision.
  `Continuation.list_runs/2` and LiveDashboard fetch only the projection.
  ETS serves run pages directly from the table while the writer is busy.
  Decisions, pruning and restoration still read the journal, including
  2.x and earlier candidate records.
  [Migration](guides/migration.md#postgresql-continuation-run-headers)

- The Store and Session.Snapshot references hide the primitives that accept
  internal continuation commands or runtime state. Custom Stores use the
  public snapshot callbacks and JSON codecs. Use `Continuation.get/3` with
  `diagnostics: true` for the stored journal. The ExDoc demand group and
  package usage rules include `Server.ack_events/4`.
  [Migration](guides/migration.md#use-the-public-store-apis)

- `Continuation.get/2` and `Server.continuation/1` return typed operator
  metadata. Pass `diagnostics: true` to include `:record`. Both C7 page APIs
  return `%{items: items, cursor: cursor}`. Pruning reports a logical ID and
  outcome for each attempt. Opaque cursors bind the Store, namespace and
  query. Start a fresh page after upgrading. PostgreSQL filters keys by
  namespace before applying the page limit.
  [Migration](guides/migration.md#approvals-and-continuation-administration)

- PostgreSQL Store descriptors are checked before Server or Session startup
  and when configuring durable Jobs. Job status and wait preserve
  `{:store_option_required, :segments, true}`. The Job tools report the
  required option. Doctor checks the schema of the supplied descriptor.
  [Migration](guides/migration.md#optional-postgresql-segments)

- Inline PostgreSQL descriptors return
  `{:error, {:store_option_required, :segments, true}}` for a segmented
  body. Enable segments on all replicas and verify a segmented round trip.
  When adding Oban to an existing build, recompile ExAgent with
  `mix deps.compile exagent --force`.
  [Migration](guides/migration.md#optional-postgresql-segments)

- PostgreSQL can reuse immutable fragments of large C7 records and snapshots.
  Apply optional Store migration 3, then enable `segments: true` on the
  Store and on durable Job workers sharing the table. The Store reads
  2.x and candidate inline rows. It commits references and receipts
  together and prunes unreferenced fragments under the root lock. Doctor
  checks the schema for the configured layout.
  [Migration](guides/migration.md#optional-postgresql-segments)

- PostgreSQL reuses the JSON encoded during C7 transition validation.
  Encoded histories start at a stable fragment boundary, so a guarded
  `finish` can reuse the first message after adding accepted chat rows.
  [Load measurements](guides/observability.md#optional-segmented-store)

- Doctor checks the exact types of the three v3 segment columns and their
  validated cascading foreign key. Migration 3 rejects wrong preexisting
  segment types. Correct such a schema before enabling segments.
  [Migration](guides/migration.md#optional-postgresql-segments)
- PostgreSQL uses one locked snapshot revision check for inline and
  fragmented rows. Snapshots with escaped NUL now accept their immediate
  successor in either layout. Existing rows need no rewrite.

- Doctor loads compiled consumer modules without starting the host. On a
  running host, `--check-store` checks the snapshot columns and the SQL 4
  column and index without reading stored bodies. A missing SQL 4 schema
  reports `store_migration_required` with version 4. Apply the migration
  before requiring the check to pass. `--check-run-headers` also verifies
  header contents. [Migration](guides/migration.md#postgresql-continuation-run-headers)
- Durable job reads and delivery report `:missing_exagent_snapshots_table`
  when the Oban Repo cannot find the C7 table. Migrate `exagent_snapshots`
  even if the host uses another table for conversations. Wake the same job
  ID after repair. [Oban recipe](guides/recipes/continuation-jobs.md#durable-background-agents-and-tools-with-oban)
- Snapshot headers cover standalone agent snapshots. Use the host
  conversation inventory for chats with continuations and restore an
  evicted destination before waking its pending job notice.

- PostgreSQL snapshot deletion compares the exact body validated under lock
  and suppresses Ecto query logging and telemetry. Snapshots with escaped NUL
  data can be deleted. Unscoped header pages seek on both sides of the reserved
  key range using the existing v2 index.

- PostgreSQL header pages skip the reserved namespace key range for unscoped
  reads. ResultStore quota eviction looks up victim IDs by primary key, and
  decoded Memory notes own their string bytes. These changes use the existing
  schema. [PostgreSQL load measurements](guides/observability.md#postgresql-load-measurements)

- Browse scoped conversation metadata with `Store.list_agent_headers/2`.
  Supervised ETS and PostgreSQL return bounded pages of IDs, revisions and
  update times without loading histories. Pass `limit: 10` and match
  `{:ok, %{items: items, cursor: cursor}}`. Invalid options raise
  `ArgumentError`. On PostgreSQL schema v1 a valid query fails with
  `:undefined_column` for `snapshot_revision`. Apply schema migration 2 before
  enabling reads. It indexes existing rows and preserves the full integrity
  inventory. Existing custom stores may implement the optional callback.
  [Migration](guides/migration.md#postgresql-snapshot-headers)

- **Breaking** — `Store.list_agent_snapshots/1` and its adapter callback now
  return `{:ok, snapshots} | {:error, reason}`. Unwrap the list before
  enumerating, and propagate query or decoding failures in custom adapters.
  ETS and PostgreSQL exclude valid continuation records and report corrupt
  rows in the requested inventory.
- **Breaking** — Replace `Store.ETS.start_link(table: name)` and
  `{Store.ETS, table: name}` in supervision trees with the `:name` option.
  The child ID is now `{Store.ETS, name}`. Both Store and Memory ETS owners
  validate startup options and register locally under their table name.
  [Migration guide](guides/migration.md#runtime-reads)

- Added optional Oban-backed `ExAgent.Jobs.Durable` for versioned agents and
  standalone tools. PostgreSQL commits admission and the wake together. Each
  delivery reads the same Frame3 run. A confirmed finish retains bounded output,
  and ambiguous effects or Server notices require explicit reconciliation.
  To opt in, configure a worker, apply the admission/Oban/C7 migrations and
  retain job IDs until expiry. Existing volatile Jobs need no migration.

- Drain durable job workers outside host Repo transactions. Submissions and
  wakes still participate in the caller's transaction. Internal deliveries
  override worker uniqueness, bind the configured Repo and prefix, and observe
  the earlier C7 deadline. A repeated submission can recover its committed
  receipt during an Oban restart. Correct a refused Server notice or invalid
  resolver and wake the same ID. Reconcile an ambiguous Server ACK separately.
  Jobs and C7 suppress payload-bearing Ecto query telemetry and logs. Upgrade
  all workers before pruning. Existing tables support the compact retirement
  marker without DDL. IDs already deleted by an earlier preview have no marker.
  Wake retained IDs whose first delivery or approval wake an earlier preview's
  Oban uniqueness policy suppressed.

- A duplicate PostgreSQL result reference can be handled inside a host
  transaction without losing earlier writes. Doctor marks unlisted model IDs
  unverified and avoids their stock fallback warning.

- `ExAgent.Tool.ResultStore.Postgres` keeps offloaded tool text readable after
  an application restart. To opt in, add the version 1 result table migration
  (also available through `mix exagent.install --result-store`), configure the
  same Repo and scope on every resumer, and schedule expired-row cleanup.
  Existing continuation records and references require no conversion. ETS-only
  results stay in their original instance until eviction or expiry.

- Added `mix exagent.doctor` for read-only consumer installation diagnostics,
  with a versioned JSON report and CI exit status. Host runtime targets can
  be supplied under the consumer's `:exagent_doctor` configuration. The
  packaged `examples/durable_approval.livemd` exercises an edited approval
  and duplicate delivery with a scripted model and ephemeral ETS Store.
  Existing installations require no migration.

- ExAgent no longer starts `ExAgent.Finch` or reads `:exagent, :finch_pools`.
  If your application used that name, supervise its Finch pool and pass the
  name to your HTTP callers, including the MCP client's `:finch` option.
  Configure the provider pool under `:req_llm, :finch`.
- The typed pending inbox supports per-call approval, denial with a message,
  argument editing and deferred results. Use held requests and the host
  authorizer. A decision and its wake-up can share a Repo transaction.
  Reconcile uncertain effects explicitly. Receipt limits apply per run.
- **Breaking** — `Continuation.decide/4` removes `:payload` from the
  authorizer's target. Match its operation argument (`:approve`, `:edit`,
  `:deny` and run-level operations) and read `target.tool_name`,
  `target.args` and `target.original_args` for call policies. Keep the
  request from `pending/2` for approval identity and retries.
  [Migration](guides/migration.md#update-the-persisted-approval-authorizer)
- Published 2.0–2.3 records retain restore support subject to matching
  bindings. Drain incompatible pending targets under the original release.
  New model bindings, review decisions and deferrals can require 3.0 readers.
- MCP stdio limits inherited environment variables. Configure required
  variables and pass an absolute path as `:command`, resolving names with
  `System.find_executable/1`. For `{:error, {:stdio_spawn_failed, :enoent}}`,
  check the executable and any configured `:cd`.
  Host post-decode retention is bounded; upstream decoding has separate limits.
  [Migration](guides/migration.md#configure-mcp-subprocesses)
- MCP stdio requests protocol `2025-06-18`, like HTTP, and accepts a server's
  answer in `2025-06-18`, `2025-03-26` or `2024-11-05`. Both transports validate
  `initialize`: `capabilities` must be an object and `serverInfo` needs string
  `name` and `version` (`:invalid_initialize`); another revision gives
  `:unsupported_protocol_version`. A bound stdio client pins one revision,
  `2025-06-18` by default or `protocol_version:` in `:continuation_binding`.
  To restore a 2.x record with bound MCP stdio tools, pass
  `protocol_version: "2024-11-05"` inside the original endpoint and principal
  binding and rediscover tools before resuming. Accepted against two official
  third-party servers and the official Python SDK.
- Cancel and expire are final. Reconciling or supplying the effect they left
  uncertain ends the run `:cancelled` or `:expired`, and `retry_effect/4`
  returns `:invalid_transition`. A resolved run with an open deferred call is
  `:pending`. `supply_result/4` past the deadline returns `:expired`, and its
  retry replays after other inbox decisions. A `:cancel` through a request from
  an earlier run returns `:stale_request`; authorizer targets come from the
  record. `list_runs/2` and `prune_page/4` take keyword options and raise
  `ArgumentError` on invalid options.
- `examples/approval_demo` edits a call's arguments, denies another with a
  message the scripted model reflects, and supplies a deferred `:external`
  result after a launcher restart. `EXAGENT_DEMO_SELFTEST=1 bash
  examples/approval_demo/run.sh` checks the walkthrough without a browser. Use a
  fresh `EXAGENT_DEMO_DIR`: directories from the earlier demo are refused.

### Generated chat and evaluation

- A new Phoenix chat ships a short suite for sending and streaming, approving
  after the conversation owner restarts, and checking Doctor. The original
  framework regressions run in ExAgent's generated Phoenix consumer. The
  generated-code guarantee in 3.x now covers the candidate calls emitted by
  the smaller suite and the application scaffold. Keep any host-specific
  tests from your earlier scaffold and follow each API's published stability
  tier. [Migration](guides/migration.md#update-a-generated-phoenix-chat)
- The Hex package lists the examples it ships. Framework evals and audit
  scripts run from `test/support/` in the checkout. For the retired
  `durable_oban.exs` sketch, use the
  [persisted continuation jobs recipe](guides/recipes/continuation-jobs.md).
  The [provider routing migration](guides/migration.md#3-configure-the-reqllm-backend-explicitly)
  covers the earlier ZAI alias used by `zai_anthropic.exs`. The retained
  retrieval and stream-fallback examples now exercise 3.0's fixed failure
  notice and partial token accounting.

- A fresh Phoenix install compiles before chat generation and rolls its empty
  ExAgent schema back to version 0. The generator starts with one catalog
  definition, and the guides create its lock before the tests. The generated
  system authorizer lets Recovery settle a timer after its owner stops.
  LiveView displays the timer deadline and disables prompts during a pause.
  Tests tied to the demo tool carry the `:exagent_demo_tool` tag.
  The installer configures Doctor, which can temporarily start the selected
  PostgreSQL Repo for `--check-store` and `--check-recovery`.
  [Setup](guides/getting-started.md#generate-a-phoenix-chat) ·
  [Existing chat upgrades](guides/migration.md#update-a-generated-phoenix-chat)

- **Machine Eval reports.** JSON and JUnit can be redirected from stdout
  while host startup and evaluation diagnostics stay on stderr.
  Choose an `--output` path distinct from the baseline file.
  [CI reports](guides/testing.md#replay-an-evaluation-suite-in-ci)

- Build an offline regression case from a settled run result, agent
  continuation or Online evaluation sample with `Eval.Case.from_run/2`.
  Supply a redactor and record a cassette with a test model and tool
  substitutes. `ExAgent.Case` provides ExUnit assertions for tool calls,
  accepted output, qualified usage and cost, and events.
  [Testing guide](guides/testing.md#turn-a-production-failure-into-a-ci-case)
  · [Migration](guides/migration.md#turn-a-production-incident-into-a-regression)

- `ExAgent.Chat` reduces scoped Server pages and events into a chat view.
  Generated LiveViews share its replay, approval and turn projection.
  Unguarded answer and narration have independent bounded drafts. Server
  deltas declare their display policy at publication. The optional
  `ExAgent.Chat.SSE` Plug serves bounded replay, keyed admission and per-run
  cancellation. `ExAgent.Chat.AISDK` encodes Vercel AI SDK 7 UI streams.
  [Migration](guides/migration.md#adopt-the-shared-chat-view)

- `Server.resume(server, reference, opts)` requires a version 1 reference to
  the ready record, run and revision. Generated chats enqueue that reference
  in the approval transaction. Stale and conversation-only jobs are cancelled.
  Replace existing chat producers and workers together and reconcile old
  jobs before redelivery.
  [Migration](guides/migration.md#bind-queued-chat-resumes-to-their-approval)

- Generated chats show blocked conversations in every connected view,
  disable new submissions and label queued turns as waiting for recovery.
  [Migration](guides/migration.md#phoenix-chat-and-job-integrations)

- `mix exagent.eval --output PATH` writes the selected format.
  JSON and JUnit route evaluation diagnostics and console logs to stderr.
  `--save` continues to write a JSON baseline.

- `Server.turns/2` reads content-free metadata for the live turn and queue.
  Generated chats cancel individual turns by run ID and recover keyed queued
  cancellations when reconnecting.
  [Migration](guides/migration.md#phoenix-chat-and-job-integrations)

- `RunContext.fixture/1` lets tools label child runs using the inherited
  cassette. [Migration](guides/migration.md#use-stable-cassette-paths)

- The cassette appends child labels to the path inherited by `run_child/4`.
  Label sibling calls with `Fixture.with_label/2` on the inherited fixture.
  Re-record cases that introduce child labels. Ambiguous matches
  produce `fixture_ambiguous` and exit 2 in Eval.
  [Migration](guides/migration.md#use-stable-cassette-paths)

- `Fixture.open/2` requires a UTF-8 `:case` string in each mode. An invalid
  name raises `ArgumentError` before file or process IO.
  [Migration](guides/migration.md#validate-constructor-options)

- Eval coverage counts attempts with at least one emitted grade. The paired
  comparison drops attempts with any grading error and keeps target failures.
  The baseline gate exits 2 without evidence on both sides of a pair.
  The absolute gate also exits 2 when the suite has only grading errors or
  abstentions. [Migration](guides/migration.md#evaluation-baselines)

- Replay misses identify the case and attempt in text, JSON, JUnit and
  stderr. The typed `fixture_miss` is in the attempt error for target
  requests and in the score diagnostic for grader requests.
  [Migration](guides/migration.md#replay-misses-in-evaluation-reports)

- `Fixture.open/2` and Eval accept `:stream_events` for exact stream replay.
  Captured requests replay bounded text, thinking, argument fragments and
  usage snapshots in order before the validated terminal. Re-record streamed
  cases for exact chunks and supply an event redactor when using
  `:redact_response`.
  [Migration](guides/migration.md#replay-exact-stream-sequences)

- A failed or timed-out durable Eval export claim emits one `:discard` with
  reason `:delivery_unconfirmed`. The queue remembers that sample in its
  bounded duplicate window. [Migration](guides/migration.md#durable-evaluation-exports)

- Phoenix generators place new chat files alongside the host modules and
  preserve existing generated paths. Igniter applies `--yes` without a TTY.
  Use `--dry-run` to preview. [Migration](guides/migration.md#phoenix-chat-and-job-integrations)

- Eval Online indexes free ETS slots and reserves the slot, identity and
  sample atomically. Result telemetry, OTLP export and delivery telemetry
  share a bounded publishing task. A task exit before delivery uses a
  bounded unconfirmed-delivery fallback. [Load measurements](guides/observability.md#online-evaluation-under-load)

- Eval counts an attempt as passing only with a numeric grade and no
  failed criterion or target error. Read `summary.grading_coverage` for
  scored and total attempts without target errors. JUnit skips attempts with
  only abstentions or no evaluators. Paired comparisons exclude them, and
  the CLI exits 2 when the active gate lacks evidence. JSON v1–v3 derive passes from scores
  and reject duplicate `{case, attempt}` rows. Regenerate reports with
  duplicate rows. [Migration](guides/migration.md#evaluation-baselines)

- Eval Online uses `:grading_backend` to select Jobs or in-memory grading.
  Set the same effective evaluator version in the queue and its resolver.
  Reapply `Jobs.Durable.migration_sql/0` to index existing reservations.
  They retain their original deadline and export claim. Use the tenant for
  the grading scope and the authorized source Store for C7 references.
  [Migration](guides/migration.md#durable-evaluation-exports)

- The Phoenix installer and chat generator find the host's `Agents` module
  by name, including when Phoenix's application and module directories
  differ. Both Mix tasks report interrupted generation with a nonzero
  exit. The generated chat selects a script-index codec for TestModel.
  [Migration](guides/migration.md#phoenix-chat-and-job-integrations)

- Eval baseline comparisons require a verified case digest on both sides.
  Use `:version` for custom evaluators and opaque case or built-in evaluator
  configuration. `Eval.Online` can reuse the evaluator's version. JSON v1
  carries this evidence. `Report.compare/2` lists changed and unverified cases.
  `mix exagent.eval --baseline` exits 2 when no comparable pairs exist.
  Run the baseline target with the versioned suite to save a baseline.
  [Migration](guides/migration.md#evaluation-baselines)

- The generated chat saves the admission key and expiry in tab storage
  before dispatch. On remount it recovers the original admission before
  enabling Send. Hosts can port the colocated hook and the LiveView handlers.
  [Migration](guides/migration.md#phoenix-chat-and-job-integrations)
- `Eval.Report.format/1` omits evaluator reasons and uses portable error
  diagnostics. Pass `include_content: true` for detailed text.
  [Migration](guides/migration.md#evaluation-reviewers)

- An Eval OTLP callback explicitly acknowledges dispatch with `:ok`.
  A raw transport reply such as `{:ok, %Req.Response{status: 503}}` emits
  a `:delivery` event with status `:delivery_unconfirmed` and the grade's
  ID. Acknowledged dispatch reports `:dispatched`. Telemetry and the
  LogRecord identify projection version 1 independently of evaluator
  version. A durable export keeps its reservation.
  [Migration](guides/migration.md#durable-evaluation-exports)
- A demand reader passes `notice:` to `Server.events_since/3` and calls
  `Server.ack_events/4` after applying the batch or recovery page. Reads
  leave the notice pending and the most recent ACK is idempotent. The
  generated chat retries timed-out reads and ACKs without waiting for new
  events. A chat cursor gap recovers the transcript and current owner state.
  A host can record observed root terminals by request ID for later lookup.
  [Demand reads](guides/runtime-and-events.md#read-conversation-events-on-demand)

- `ExAgent.Eval.Online` samples acknowledged run, Server, Session and C7
  terminals with existing evaluators. The scoped queue bounds admission and
  deduplicates by run and evaluator version. Judge usage has its own budget
  and qualified counters. Opt in to authorized text explicitly. Results
  emit content-free telemetry and can export correlated
  `gen_ai.evaluation.result` OTLP logs. `Jobs.Durable` can run grading from
  the captured sample. [Online evaluation recipe](guides/testing.md#sample-confirmed-terminals)

- Offer the native `Session.chat/4` reply as `{:session, reply}`. Server
  queued cancellations carry `payload.status: :cancelled_before_start`.
  Eval samples that terminal when it has a reserved run ID and confirmed
  persistence. Server terminal Events use the evaluation scope. C7
  references use the source Store namespace. [Migration](guides/migration.md#evaluation-reviewers)

- Durable `Eval.Online` reserves telemetry and OTLP dispatch once per job,
  including after restart. Reapply `Jobs.Durable.migration_sql/0` in a host
  migration to add the dispatch marker. An interrupted dispatch leaves its
  reservation in place. `:discard` reports admitted samples without a
  published grade.
  [Migration](guides/migration.md#durable-evaluation-exports)

- A cassette's `:redact_response` callback receives citations with inherited
  excerpts and ranges cleared. Return citations with any safe excerpts and
  valid ranges you want to record. Re-record existing cassettes that may
  contain inherited private excerpts. [Testing guide](guides/testing.md)

- `mix exagent.eval --save` and `--format json` omit output previews and
  write `null` for evaluator reasons. The default text report uses portable
  diagnostics and omits reasons. Add `--include-content` for detailed reports.
  Existing baselines still load. Regenerate old artifacts to omit their content.
  [CI reports](guides/testing.md#replay-an-evaluation-suite-in-ci)

- All structured output uses the guarded transcript. A successful snapshot
  retry publishes the already validated final and expires earlier page cursors.
  Server snapshots record optional `output_guarded` so protected history stays
  private across changes of definition. Older snapshots restore without a
  data migration and hide assistant rows whose presentation policy is unknown.
  Update custom chats to handle root `:server_request_cancelled` by clearing
  draft and progress and refreshing history. [Migration](guides/migration.md)

- `Server.history_page/2` now sets `output_guarded?` for output validators
  and for any branch with an output function. The visible projection shows
  their successful final value. Retried, rejected and restored candidates
  without acceptance evidence stay hidden. In existing chats, use this
  page flag for both live drafts and reconnect replay, and render the terminal
  through `projection: :visible_text`. Hosts that need a permanent transcript
  can store `result.output` after success. Existing C7 records need no rewrite.

- Supply each ExAgent switch once in Eval, the installer and the chat
  generator. Repeated switches to `mix exagent.eval` exit with code 2 before
  suite discovery. The generator's help shows `mix exagent.gen.live Chat`.

- Use `Eval.Report.to_map/2` and `from_map/1` for versioned report maps.
  Encode or decode JSON at the file boundary. Replace the candidate
  `to_json` and `from_json` aliases with the map functions. Report maps
  omit previews and reasons by default. Pass `include_content: true` to
  match `--include-content`.
  [Migration](guides/migration.md#validate-public-values-and-export-events)

- The generated chat accepts draft updates only from the root run, including
  on reconnect. Apply the lineage filter in `ChatLive.Show` to existing
  generated views. Guarded history pages encode accepted Ecto values as JSON.
  Local history pages and replay buffers detach binary slices. A timed-out
  read through a remote conversation owner returns `{:error, :unavailable}`.

- Use `Fixture.open(path, tool_stubs: stubs)` or
  `ExAgent.Testing.with_tool_stubs(fixture, stubs)` to require per-run substitutes
  during recording and replay. Missing admitted tools fail before dispatch.
  Use an isolated
  test Store and versioned test bindings for C7. Reapply the fixture on resume.
  The derived root policy ID `exagent.strict_tools` is reserved.

- `ExAgent.Eval.Scenario.new/2` accepts bounded conversations with scripted
  prompts and C7 approve, edit, deny and resume actions. Each repeat scores
  one complete conversation. Tool checks and judges use the trajectory and
  report usage counts each logical turn once. Decisions bind to the observed
  pause and retain the batch identities until resume. An interruption retains
  finished turns' subtotals with partial coverage. Conversation rows carry
  `turn_count` and `incomplete_turn`. Single-input cases omit these fields.

- Optional Igniter tasks install conversation infrastructure and generate a
  host-owned Phoenix chat with Oban resume delivery. The generated LiveView
  filters transcript fields and holds uncertain admission IDs. Port both fixes
  and their tests into previously generated modules. The generated chat
  replaces the LiveView and Oban example macros; standalone job dispatch remains.
- Fixture recording/replay, CI evaluation and baseline gates use a portable
  report. Target and grading entries share the 1,024-entry attempt limit.
  Judge fixture failure exits Mix eval with code 2 regardless of pass threshold.
- `mix exagent.install` starts `ExAgent.Conversations` after the Repo and
  before Oban, reads the PubSub server from the Endpoint and refuses an
  existing `Agents` module without `server_options/1`. The generated
  `ResumeWorker` retries transient registry, start and restore errors with
  backoff (20 attempts). An empty denial reason records the default message,
  and `ChatLive.Show` subscribes to the canonical row ID. Adding Igniter after a
  first run without it works. Generated apps: move the Conversations child
  before Oban and port `resume_worker.ex`, `show.ex` and `agents.ex`.
- The fixture fingerprint includes the model's `continuation_binding/1` and
  excludes `:timeout`; deterministic tool call IDs have the live shape.
  Deterministic failures are recorded and judged by the gate. A run that bypasses its fixture fails
  with `:fixture_bypassed`. Approval callbacks, compaction summarizers and
  workflows (`root_options: [fixture: f]`) use the run's fixture, and a
  fixture failure in a review fails closed. `mix exagent.eval` exits 2 on any
  guard denial (`ExAgent.Fixture.denials/0`), unreadable or unwritten cassette
  or nested replay miss. `--baseline` works in a fresh VM,
  `Report.to_map/2` accepts `reasons: false`, and the reasoning judge
  tolerates Markdown emphasis, case and a final period.
- `Eval.Report.compare/2` judges a change with paired Beta statistics
  (`method: "beta_paired_v1"`): `pass_rate_delta_interval`, `verdict`
  (`:improved`, `:regressed`, `:inconclusive`, `:no_comparable_cases` or
  `:no_common_cases`),
  `significant_regressions` (exact `P(p_candidate < p_base) >= 0.95`) and
  `changed_cases`. `regressed` and `improved` keep listing point changes.
  `summary.reliability` adds `pass_at_k` and `pass_hat_k` (pass^k) for each
  `k` up to the attempts per case. The `mix exagent.eval --baseline` gate now
  fails on a `:regressed` verdict or a significant regression, not on any
  point drop: a single attempt that turns from pass to fail no longer exits 1
  by itself, so record `--repeat 3` or more for a gate that can trip on one case.
- Grading usage is in the report (additive in memory): an evaluator may return
  `{score, reason, usage}` or `{:error, reason, usage}` with an
  `%ExAgent.Result{}`, `%ExAgent.RunError{}`, `%ExAgent.Message.Usage{}` or a
  list of them, and `Eval.judge/1` reports every review. `Result.grading` and
  `summary.grading` keep it apart from the target's totals, with coverage, and
  unknown is never zero. `Eval.evaluator/3` takes `:model`, so a model grader
  that reports nothing, raises or times out leaves its grading unknown. The
  Eval reviewer runs as the agent `"exagent.eval.judge"` in telemetry and
  traces. `summary.warnings` names each grader that uses the target agent's
  model as `{:judge_same_model, evaluator}`. `Eval.calibration/3` compares an
  evaluator with human labels by case or attempt: confusion matrix, `tpr`,
  `tnr`, balanced accuracy, 95% Beta intervals (`method: "beta_uniform_v1"`)
  and the disagreements. The `exagent.eval_report` v1 format requires
  `grading` in every result row and `warnings` at the top level.

### Adoption guides

- The checkout includes candidate path packages for Livebook and Ash.
  `kino_exagent` renders results, model responses and events and mounts a
  chat over `ExAgent.Chat`. `exagent_ash` derives tool schemas from selected
  actions and authorizes them with the host actor and tenant. The Broadway
  recipe sizes producer demand against provider quotas and uses durable Job
  admission for broker acknowledgements.
  [Integrations guide](guides/recipes/framework-integrations.md#livebook-and-ash)

- The MCP guide shows cache hints on a `tools/list` result page. The memory
  guide explains that resume rereads notes and shows how to version a fixed
  operator note with the agent definition.

- The observability guide sizes the span buffer by physical Fallback attempts.
  The MCP guide describes client affinity for stable credentials and shows
  its effects on catalogue traffic and retained bytes.

- `Flow.new/1` documents selector and merge versions, concurrency and the
  failure policy. The validator guide includes `{:retry, message}` for a
  pure output validator.
  [Coordination guide](guides/coordination.md#add-durable-orchestration)

- The handoff guide specifies that the attachment budget sums each selected
  part's encoded size. It explains which filenames the view can include.
  [Handoff views](guides/coordination.md#share-audio-with-a-destination)

- The Phoenix recipe rehearses a remount on connected replicas and shows
  a versioned root output guard and tenant-scoped reviewers. The C7 list
  guide explains its current execution per logical ID. The audio guide
  covers retention and later requests. The Eval guide shows JSON export
  and how to use the exit code when publishing JUnit.
- The 2.x cutover checklist covers model finishes, Events, Jobs, MCP, Eval
  and restored chat views. Configure the host Store and use `--model test`
  for the offline Doctor probe. Keep the Oban worker name and argument shape.
  Construct the resume reference from `Continuation.get/2`.
  [Migration](guides/migration.md#rehearse-before-cutover)
- Track tool invocations by `call_ref` and recover turn identity from the
  admission receipt. Correlate confirmed Server evaluations with the run span.
  The guides exercise explicit model finishes, Job wait arguments, Docker
  mounts and startup, structured MCP replies, and restoring Eval aggregates.

## [2.3.0]

Feature release, 2026-11-17. Additive: no published signature, default or
persisted format changes meaning, and existing agents behave as before unless
they opt in. See Migration for the few observable differences.

### Added

- **Reasoning with tools on OpenRouter.** `Models.ReqLLM.new(reasoning_mode:
  :enabled)` with `tool_profile: :openrouter_chat_tools_v1` runs tool loops on
  models whose reasoning cannot be disabled, such as Claude 5.x, or should stay
  on. Thinking parts and stock `reasoning_details` (signatures, encrypted data)
  are stored in the response continuation and replayed unchanged. Optional
  `reasoning_effort` (`:minimal`…`:xhigh`) is checked against declared values
  before IO. These endpoints reject forced tool use, so this mode sends `auto`
  for typed output and the final step; the loop's existing output retries and
  final-step guard still apply. Previously every tool-capable profile required
  reasoning disabled or `none`.
- **`ExAgent.Compaction.Memo`** and the `:memo` option of
  `Compaction.Summary`. A bounded in-memory store lets compaction reuse the
  previous summary while it fits the threshold and merge only newly
  replaceable messages when it no longer does, instead of summarizing every
  step past the threshold, including across user turns. Stored summaries are
  used only while the messages they replaced are unchanged; an unavailable memo
  falls back to an ordinary summary.
- **Per-tool `timeout` and `concurrency`** on `ExAgent.Tool`. `:exclusive`
  calls run alone between the parallel calls around them; `timeout` replaces
  the agent's `:tool_timeout` for that tool, capped by the run deadline, and
  parallel calls with different timeouts still run together. A call pausing for
  approval does not hold back later calls. `Tool.new/1` and `ExAgent.new/1`
  reject invalid values.
- **`ExAgent.Tool.OutputLimit`** capability: shortens large successful tool
  results to head/tail with an omission notice and an optional `on_truncate`
  callback to keep the full output elsewhere.
- **`ExAgent.Tool.RepeatGuard`** capability: adds a runtime note to the request
  when the model repeats an identical call `warn_at` times since the latest user
  message. The note is projection-only and placed stably for prompt caches; it
  never blocks a call.
- **`ExAgent.Jobs`**: background jobs for long tools and sub-agents.
  `Jobs.background/2` and `Jobs.agent_tool/1` return a job id at once;
  `Jobs.tools/2` gives the model `job_status`, `wait_job` and `cancel_job`; an
  optional `notify` callback, such as `Jobs.notify_server/2`, posts the result to
  an `ExAgent.Server` conversation as a new turn. Running jobs, retained jobs and
  result text are bounded; jobs are volatile and run outside the starting run's
  deadline, usage limits and cancellation.
- **`ExAgent.Tool.Search`** capability: hides a large tool catalogue (such as
  MCP tools) behind a `search_tools` tool. Tools a search returns are offered
  from the next request on, in a stable order derived from the history, so a
  restored or later run offers the same tools.
- **`:output_validators`** agent option: host checks on the final output,
  after schema validation and before the run accepts it. A check returns `:ok`,
  `{:ok, replaced}`, `{:retry, message}` (feedback to the model, sharing
  `:output_retries`) or `{:error, reason}` (`{:output_validation_failed,
  reason}`). Works for text, native JSON and output-tool results; durable
  compositions support it only with typed (output-tool) results.
- **`ExAgent.Judge`**: a reviewer model as an output validator (PASS/FAIL with
  feedback the agent acts on) and as an `:approve` callback for `:ask` tools
  (ALLOW/DENY/ASK with optional human escalation). As an output validator the
  reviewer shares the run's usage, limits and deadline; the approver runs
  separately within the tool's timeout, bounded by its own `:timeout`, and its
  usage is not added to the run.
- **`ExAgent.Tool.Advisor`**: a tool that lets a fast model consult a stronger
  model mid-task with a bounded, provider-neutral transcript, limited to
  `max_uses` per user message; its usage counts toward the run. If the advisor
  fails or exceeds its `:timeout` (default 120 s, which also sets the tool's
  timeout), the agent gets a note and continues instead of the run failing.
- **`ExAgent.Memory`**: long-term memory the agent curates across runs and
  sessions. A tool with the commands of Anthropic's memory tool (`view`,
  `create`, `str_replace`, `insert`, `delete`, `rename`) over small text files
  per host-chosen scope, for any provider; `preload/3` renders memory into the
  instructions; `files/2`, `update/3` and `clear/2` let the host inspect and
  reset it. Backends `ExAgent.Memory.ETS` (a default table is started) and
  `ExAgent.Memory.Postgres` (host repo, `migrate/2`), with compare-and-swap
  writes, size limits, path validation and `read_only` mode. Telemetry
  `[:exagent, :memory, :command]`.
- **`ExAgent.Eval`**: measure an agent on a set of cases. Runs with bounded
  concurrency, per-run timeouts and repeats; evaluators (`equals`, `contains`,
  `matches`, `tool_called`, a `judge` reviewer model that sees the run's tool
  results, or any named function) score each run; `Eval.Report` summarizes pass
  rate, latency percentiles, tokens and cost, formats a CI-friendly summary and
  compares two reports to list regressions.

### Changed

- **MCP tool results with non-text content.** Image, audio, embedded resource
  and resource-link blocks become explicit text notices (type, MIME type,
  approximate size or URI); embedded text resources contribute their text, and
  `structuredContent` is used when there are no content blocks. Previously stdio
  inserted the raw block, including base64 payloads, into the tool result and
  Streamable HTTP rejected the call with `:unsupported_tool_content`. HTTP still
  rejects malformed blocks with that error.
- MCP `initialize` reports the running ExAgent version as `clientInfo.version`
  instead of a stale constant.
- **MCP tool discovery follows pagination.** `MCP.Client.tools/1` requests
  every page of a paginated `tools/list` (up to 32), checks duplicate names
  (and, over Streamable HTTP, `:max_tools`) across the whole catalogue and
  rejects repeated cursors.
  Previously Streamable HTTP returned `{:error, :pagination_unsupported}` and
  stdio silently returned only the first page.

### Dependencies

- Transitive `telemetry` 1.4.2 → 1.4.3 and `nimble_pool` 1.1.0 → 1.2.0 in the
  lock; public requirements are unchanged. `hex.audit` is clean.

### Migration

- OpenRouter continuation version 4 now also records `reasoning_mode:
  "enabled"`. Earlier ExAgent readers reject such history (they accept only
  `disabled` and `none`); do not roll back a conversation that used the new mode.
- New `ExAgent.Tool` fields default to the previous behavior and are not part
  of persisted continuation fingerprints. Code that pattern matches the full
  struct keeps working; code that builds it with `struct!/2` gains validation
  only through `Tool.new/1` and `ExAgent.new/1`.
- `%ExAgent{}` gains the `output_validators` field (default `[]`). Code that
  enumerates the struct's keys sees one more key.

## [2.2.4]

Security and dependency maintenance release, 2026-11-16. ExAgent runtime
sources, public function signatures and persisted formats are unchanged.

### Dependencies

- Require official `req_llm ~> 1.30.0` and `jsv ~> 0.27.0`. ReqLLM now
  requires LLMDB's November catalogue, Zoi 0.19 and patched JSV. Its request
  runtime refactor retains ExAgent's public backend APIs; tools, streaming,
  native output, deadlines, retries and continuation guards remain in force.
- JSV includes the fix for
  [GHSA-cvmg-hgv6-jqcp](https://github.com/lud/jsv/security/advisories/GHSA-cvmg-hgv6-jqcp).
  Exhausting a schema regex's backtracking budget now rejects arguments with
  `indeterminate_pattern`, even under `not` or a permissive `anyOf`, before
  invoking a tool. Rewrite pathological regexes to avoid rejecting valid data.
  ExAgent's existing Unicode codepoint lengths, numeric uniqueness, annotation-only
  formats and no-cast behavior are preserved.
- Require `ecto ~> 3.14 and >= 3.14.3`, excluding
  [GHSA-cxjx-vmm2-qr8r](https://github.com/elixir-ecto/ecto/security/advisories/GHSA-cxjx-vmm2-qr8r).
  The advisory concerns query caching for interpolated JSON paths and splice
  lists; ExAgent's store uses parameterized SQL and does not build those queries.
  Declaring the floor also protects consumers that do not use this checkout's lock.
- Update locked LLMDB 2026.10.7 → 2026.11.2, Zoi 0.18.11 → 0.19.0,
  NimbleOptions 1.1.1 → 1.2.0 and test-only `ssl_verify_fun` 1.1.7 → 1.1.9.
  The catalogue adds 434 model IDs, removes 258 and changes metadata for 1,802
  retained IDs. Review model IDs, pricing, limits and continuation compatibility
  as described in [models](guides/models-and-limits.md).
- All 45 locked packages were checked against Hex. Gproc 1.2.0 and IDNA 7.1.0
  remain constrained by stock grpcbox and JSV; no dependency overrides are added.
  Elixir remains `~> 1.18`.

## [2.2.3]

Dependency maintenance release, 2026-10-28. ExAgent's public APIs, runtime
sources, persisted formats and dependency requirements remain unchanged.

### Dependencies

- Update the checkout lock from LLMDB 2026.10.6 to 2026.10.7. The stock snapshot
  adds 609 model IDs, removes 501 and refreshes metadata for 4,674 retained IDs.
  Review application model IDs, prices, limits and capabilities; explicit model
  specs remain available for verified application-owned metadata. Catalogue
  additions do not qualify new provider transports or enable tool profiles.
- Update Splode 0.3.2 to 0.3.3, which restores existing atom keys when decoding
  error variables from JSON and preserves unknown keys as strings.
- All 45 locked packages were checked. Zoi 0.18.11 and gproc 1.2.0 remain at
  their newest upstream-compatible versions; no overrides or vendored patches.
  ReqLLM remains at 1.29.0 and Elixir at `~> 1.18`.
- Consuming applications retain their own lockfiles. Use
  `mix deps.update exagent llm_db splode` to adopt these transitive updates;
  see [models and migration guidance](guides/models-and-limits.md).

## [2.2.2]

Maintenance and security dependency update, 2026-10-23. Public function
signatures and persisted snapshot formats are unchanged.

### Dependencies

- Require official `req_llm ~> 1.29.0`, fixing upstream
  [GHSA-6vww-5m28-f26v](https://github.com/agentjido/req_llm/security/advisories/GHSA-6vww-5m28-f26v).
  The advisory concerns ReqLLM WebSocket TLS verification; ExAgent's HTTP/Finch
  path is outside the affected transport. The published minimum also excludes
  vulnerable releases in consuming applications. ExAgent retains explicit
  credentials, disabled backend retries and its existing admission guards.
  New implicit `provider_options` defaults in ReqLLM application configuration
  or model `extra` metadata reject before IO and continuation binding with
  `{:unsupported_options, :provider_defaults}`. Move supported settings to the
  adapter instance. Streamed native JSON retains stock text when available;
  schema validation and reasoning/refusal guards remain in force.
- Update the lock to LLMDB 2026.10.6; ReqLLM 1.29 requires at least 2026.10.4.
  The new catalogue removes some existing entries and changes metadata. Review
  application model IDs; use an explicit model spec with verified metadata when
  catalogue independence is required. Unknown IDs can resolve without prices,
  limits or tool capabilities. See [models](guides/models-and-limits.md).
- Update test-only transitive `tls_certificate_check` to 1.36.0 (CA bundle refresh).
  Keep Zoi 0.18.11 and gproc 1.2.0 within their upstream requirements; no overrides.

### Fixed

- Register each ETS store owner locally under its table name. Connected nodes
  can start ExAgent independently and joining nodes retain their own snapshots.
  ETS remains ephemeral and node-local; atomic writes still require the actual
  registered table owner. Store configuration and snapshot formats are unchanged.
- Fallback skips a candidate whose optional preflight reports
  `:continuation_target_mismatch`, allowing serialized backup history to continue
  with a compatible model in synchronous and streaming requests. Skips perform
  no IO or retry and emit no retry telemetry. Malformed history and other
  configuration errors remain terminal; model bindings are unchanged.
- Reflect integer-backed `Ecto.Enum` values as JSON integers rather than
  uncastable numeric strings. Custom string mappings retain their values, and
  inclusion/exclusion constraints use the same mapped vocabulary. The resulting
  Ecto structs and direct changeset casting are unchanged. Applications caching
  these schemas must regenerate them. Existing continuations bound to an affected
  output schema retain their mismatch rejection: finish them with the previous
  definition or start a new execution after reconciling prior effects; do not
  rewrite stored approvals or bypass the fingerprint check.

## [2.2.1]

Released 2026-10-18 from tag `v2.2.1`. Maintenance release; no public API,
runtime, event, history or snapshot changes from 2.2.0.

### Dependencies

- `jsv ~> 0.26.1` (was `~> 0.26.0`), also locked at 0.26.1. The minimum is
  declared in the published manifest because consumer applications do not use
  the library's lock. Its stricter RFC 3339 formats do
  not change ExAgent's annotation-only date/time handling; a regression covers
  both supported schema dialects. Applications locked to JSV 0.26.0 must update
  that lock entry; no application code migration is required.
- Keep `llm_db 2026.10.3` in the checkout lock: 2026.10.5 removes catalog entries
  and demonstrably loses pricing and limit metadata for existing model specs.
  Existing consumer dependency ranges remain unchanged; see the
  [dependency review](development/dependencies.md) before updating consumer locks.

## [2.2.0]

Released 2026-10-12 from tag `v2.2.0`. Additive: agents and models that do not
use the new options behave as in 2.1.0.

### Added

- `ExAgent.run/3` accepts a non-empty list of content parts as the prompt:
  `text`, `image_url`, `image` and the new `file` part for PDFs. The list is
  validated and stored with string keys before any request; an invalid part
  fails with `{:invalid_prompt_part, index}` and an empty list with
  `:invalid_prompt`. `Models.ReqLLM` sends PDFs when the model declares `:pdf`
  input and the provider encodes documents (OpenRouter, Anthropic, Google),
  and rejects them before IO otherwise. String prompts are unchanged.
- `ExAgent.new(on_max_steps: :final)`. The last allowed step keeps function
  tools declared but asks for the final answer: `ModelRequestParameters` gains
  `final_step`, which `Models.ReqLLM` sends as `tool_choice: none` or the
  output tool, plus a request-only user instruction that is not added to
  history. A function call in that step is not executed (it gets a
  `not_executed` return, also after crash recovery) and the run fails with
  `:max_steps_exceeded`, as before. The default `:error` keeps the 2.1 loop.
- `Models.ReqLLM` option `prompt_cache`. On OpenRouter, `true` or
  `[ttl: "5m" | "1h"]` adds `cache_control` breakpoints to the last system
  message and the newest message. On OpenAI, `[key: key]` sends
  `prompt_cache_key`. Other providers reject it before IO.
- `ExAgent.Models.Fallback`, an `ExAgent.Model` that retries transient failures
  (HTTP 408/429/5xx/529 without output; connection failures and total
  timeouts only with `retry_transport: true`) with exponential backoff, then
  falls back to the next model. Each attempt keeps `ModelSettings.timeout`;
  the run deadline bounds all attempts together. Streams retry only before
  their first event. A request counts once towards `request_limit`; every
  retry emits `[:exagent, :model, :retry]` telemetry. A persisted history
  resumes when any of its models accepts it.
- `ModelRequestParameters.deadline`: the run deadline (monotonic
  milliseconds) or `nil`, set for each request so a model that makes several
  attempts can bound them. Not persisted.
- `RequestError.transport`: set by `Models.ReqLLM` (for example
  `:econnrefused` or `:closed`) when the connection failed without an HTTP
  response; `nil` otherwise. `reason` is unchanged.
- `Models.ReqLLM` option `foreign_history: :portable` (default `:reject`). It
  sends history this model cannot replay natively (responses from another
  model, route or reasoning mode) as plain text and tool calls, without
  reasoning, signatures or provider metadata, so a fallback model can continue
  the conversation. Responses from the configured model and route are sent
  exactly as before.

### Dependencies

- `req_llm ~> 1.28.0` (was `~> 1.27.0`), with its required `llm_db 2026.10.2`
  floor (locked at 2026.10.3). 1.28 adds StepFun providers, OpenAI image
  `detail` on Responses input, Codex reasoning across tool turns, priced
  streamed OpenAI service tiers and streamed cache-write TTL groups, and a
  stricter `billing_usage_complete` in its normalized usage. ExAgent reads only
  the public counters and semantic flags. One observable difference: a sparse
  OpenAI-style usage map (for example only `prompt_tokens`) now keeps the
  reported counter instead of normalizing every counter to 0; the accounting
  quality stays `normalized`. No ExAgent API, profile, codec or snapshot changes.
- Lock refresh: `decimal 3.2.0`. `gproc` stays at 1.2.0 because upstream
  `grpcbox` (test-only, via `opentelemetry_exporter`) pins it.

## [2.1.0]

Released 2026-10-08 from tag `v2.1.0`. Additive: agents built without `:skills`
are unchanged. Applications should update their lock for the new ReqLLM patch
line (see Dependencies).

### Added

- Skills loaded on demand, in the Agent Skills `SKILL.md` format shared with
  other agent harnesses. `ExAgent.Skills.from_dir/2` reads skill directories
  and `ExAgent.Skill.new/1` defines one in code. `ExAgent.new(skills: skills)`
  adds:
  - a `load_skill` tool whose description is the catalog of names and
    descriptions. Its result holds the instructions, the skill's file list and
    the tools it unlocks, and stays in the history across steps, Server turns,
    snapshots and continuations;
  - `read_skill_file`, for non-hidden UTF-8 files inside a skill directory. It
    rejects absolute paths and paths that escape through `..` or symlinks;
  - each skill's gated `:tools` and, when there are any, `ExAgent.Skills.Gate`
    before the agent's capabilities. It offers those tools only after their
    skill is loaded; later capabilities can still remove them;
  - `ExAgent.Skills.Restore` after the agent's capabilities. It puts a loaded
    skill back as user-level context when compaction removes it from the
    request projection.

  Further behaviour:
  - Loaded instructions and read files are bounded (256 KiB by default).
  - A failed load is a retry for the model, not a run failure.
  - Loads are paired with the call in the preceding response, so backends that
    reuse tool-call ids across turns are handled.
  - `load_skill` and `read_skill_file` are reserved tool names when `:skills` is
    used, and clashing tool names raise `ArgumentError` in `ExAgent.new/1`.
  - `SKILL.md` is read again on each load. `ExAgent.Skills.loaded/1` lists the
    skills a conversation loaded.

  Frontmatter is read without a new dependency:
  - unsupported YAML in `name`/`description` is an error;
  - other fields are best effort, and an unsupported value is kept as raw text;
  - skill files never grant permissions or run scripts.

  New guide: [Skills](guides/skills.md).

### Dependencies

- `req_llm ~> 1.27.0` (was `~> 1.26.0`), with its required `llm_db 2026.10.0`.
  1.27 returns a Finch pool queue timeout as an error tuple instead of raising,
  and adds upstream fixes (bounded schema validator cache, reasoning payload
  redaction, OpenAI streaming model identity). No ExAgent API or profile changes.
- `jsv ~> 0.26.0` (was `~> 0.25.0`): adds context data to normalized errors.
- Lock refresh: `req 0.7.5`, `makeup 1.2.3` (docs only). `gproc` stays at 1.2.0
  because upstream `grpcbox` pins it.

### Changed

- `ExAgent.Compaction.Projection` (internal) shares the summary insertion
  point with skill restoration. The compaction output is unchanged.

## [2.0.1]

Released 2026-10-04 from tag `v2.0.1`. Versioned as a patch at the owner's
request; the opt-in field below is additive and changes nothing for existing
consumers.

### Added

- Opt-in tool-call argument previews while streaming. `ModelRequestParameters`
  gains `tool_call_deltas: false`; when a run's deps carry
  `on_tool_call_delta` (arity 1), the request opts in and the callback receives
  `%{index: index, name: name_or_nil, fragment: binary}` as arguments are
  generated (the first event for an index carries the tool name). The ReqLLM
  stream bridge maps stock `on_tool_call`/`on_meta` `tool_call_args` chunks to
  `{:tool_call_delta, delta}`; `Model.request_stream/4` admits that event and
  drops it unless requested, so existing consumers see no new events. Previews
  never enter partial responses, history or retention; the terminal response
  stays authoritative. Whether fragments arrive incrementally depends on the
  upstream provider (some deliver arguments in one block). Two new cases cover
  stock HTTP/SSE fragments with and without opt-in and the run callback.

### Documentation

- Replace the public development-history navigation with a task-oriented manual
  for people and coding agents. Align README installation, current model profiles,
  accounting, persistence, tracing, metrics and application integration recipes.
  Keep dated plans and evidence in the source repository, outside public ExDoc.
- Add an explicit docs-only publication workflow for an existing stable release.
  Require unchanged executable AST, project/dependency contracts and runtime
  inventories; verify generated links and public content bytes (allowing only
  HexDocs' exact analytics insertion and ExDoc footer nofollow) and preserve the
  published package checksum. No runtime or dependency changes.

## [2.0.0]

Published 2026-10-04 on Hex from tag `v2.0.0` / commit `57c43a7`.
[Publication receipt](archive/orchestration/2026-10-01-v2-codex/RELEASE-PUBLICATION.md).
Preparation and "no publication" entries below retain their dated scope.

### Preserve incomplete-response failure causes — 2026-10-04

- Preserve the Model request failure category when only the duplicate incomplete
  Response makes its error-control copy exceed4KiB. Replace that copy's parts
  and usage with an explicit error omission marker; retain the bounded original
  in `RunError.partial.pending_response`, outside executable history. Small
  copies are unchanged. Arbitrary control that still exceeds4KiB keeps the
  original retention error and byte measurement. Five new regressions cover
  exact/+1 boundaries, loop/stream/Server and stock HTTP/SSE;102 affected cases
  and a separate58 runtime/persistence cases pass offline. Dragonex23 focales
  verify one paid inventory effect across token retry. No larger limits,
  internal retry, provider qualification, new complete framework suite or
  publication/version bump. Consumers read omitted partial data from RunError.

### Backend envelope guidance — 2026-10-04

- Explain the mandatory `arguments` envelope once in the backend context when
  qualified function tools are present. A Dragonex/DeepSeek4.1/Decart probe
  returned flat `speaker`/`statement` objects in buffered and streaming stock
  ReqLLM responses, which the existing envelope gate correctly rejected.
  Caller messages, canonical history, schemas, codec and validation remain
  unchanged; no unwrapping or JSON repair is added. 131 affected adapter cases
  pass offline; Dragonex 21→28 records one attributed NPC statement with no
  argument retries. This is a bounded consumer check, not universal model
  acceptance or a new complete framework suite. No publication/version bump.

### Release preparation — 2026-10-03

- Prepare version2.0.0 and align the installation guides and documentation footer.
  Publication is deferred to the next session; a version bump is not proof of a
  published package. The migration guide covers the breaking runtime, model,
  error, event, snapshot and continuation contracts consolidated below.
- Add a GitHub release workflow: stable published releases build and publish
  package/docs with a package-scoped Hex API key. Manual runs preview only.
  Validate version/changelog/documentation, exact tag and main ancestry; preserve
  artifacts and verify published TAR bytes. Keep long test suites local.
- Record the user's acceptance of external stock dependency diagnostics without
  upstream changes, warning suppression or broader runtime guarantees. Direct
  native in-process HTTP remains limited; the owned disposable-VM recipe is
  qualified. Existing runtime acceptance retains its source identity and scope.

### Integrated Dragonex and operational observability — 2026-10-03

- Bind OpenRouter routing in both disabled and none modes before the first
  request and in response continuation4. Reject rerouting and legacy routed
  history before IO; keep OpenAI continuation1–3 contracts. Validate Session
  policy and continuation identities before its trusted shared-state decoder.
- Add opt-in histogram support through the published experimental OTel0.6
  APIs and ReqLLM's public Adapter. Keep one bridge, four fixed instruments,
  host model allowlist, normalized token quality and no implicit metric SDK.
- Resolve the default tracer through the live public provider so SDK replacement
  cannot leave ExAgent using a cached tracer from the previous instance. Explicit
  tracers remain application-owned. Add a causal SDK-restart regression.
- Extend the application-owned VM recipe to stock HTTP protobuf. Reclaim its
  VM/profile/socket on all outcomes; report transport acceptance separately
  from unknown span acceptance. Direct stock HTTP and upstream strict warnings
  retain their limitations. See design8.54 and the operational guides.

### Dragonex consumer boundaries — 2026-10-03

- Add explicit `:openrouter_chat_tools_v1` over stock ReqLLM, with bounded
  provider `order`/`only`/`ignore` and fallback/parameter flags, plus attribution.
  The mandatory argument envelope remains enforced; generic OpenRouter tools,
  native JSON output and unrelated provider settings remain closed.
- OpenRouter none mode keeps canonical max_tokens; OpenAI's qualified profile
  keeps its existing max_completion_tokens translation. Routing participates
  in the static nonsecret continuation binding.
- Add host-selected `Session.shared_state_codec` for JSON checkpoint encoding
  and decoding after structural snapshot/identity/roster validation. Stored
  bytes cannot choose a module. Invalid callbacks fail explicitly; failed save
  preserves the existing unconfirmed-checkpoint mutation block.
- Scoped offline HTTP/SSE/session tests and Dragonex live Decart smoke verify
  these boundaries. MiMo's `reasoning.enabled:false` is unavailable in stock
  ReqLLM1.26; no capability guess, dependency patch or publication is included.

### Long-lived observability polish — 2026-10-03

- Add opt-in supervised ReqLLM tracking maintenance with explicit TTL/cadence,
  numeric counters, handler isolation and no implicit bridge/SDK installation.
  The host must choose TTL longer than all live request durations.
- Add a per-instance exporter worker restart budget to BoundedProcessor, retaining
  the existing infinity default. Exhaustion disables admission and discards queued
  spans; additive counters expose replacements/exhaustion. Completed error callbacks
  do not spend the budget. Native OTLP verifies bounded profile recreation while
  retaining the unresolved socket/profile cleanup limitation.
- Identify ReqLLM's metrics arity mismatch with published experimental0.6 APIs;
  no dependency patch, meter shim or metrics-export acceptance is introduced.

### Known-limit investigation — 2026-10-03

- Qualify the consumer's native receipt scenario with an explicit required
  merchant/currency changeset. Preserve the partial-upload schema and original
  nullable failures. Both models pass the final case; nullable reversal reproduces
  DeepSeek's failure. Add three offline consumer regressions; no library behavior,
  provider guard, prompt, oracle or retry-policy change.
- Identify stock warning categories and their dependency paths. Track the merged
  TOML charlist fix awaiting publication and gproc1.3 blocked by grpcbox's range.
  Preserve the red strict diagnostic without patches, overrides or suppression;
  document exact upstream adoption checks and add the guide to ExDoc.

### Documentation and test-contract alignment — 2026-10-03

- Correct TestModel's exhausted-script documentation and the two-argument
  callback type: it receives a message list, and a nonempty exhausted script
  fails the request. Add an executed guide example that proves one confirmed
  tool effect survives in the failed partial result; no runtime behavior changes.
- Align current testing counts and runtime identities, C7/SQL/backend acceptance
  labels, MCP HTTP availability and integrated tracing guidance. Resolve README
  API references against the generated candidate instead of published 1.x pages.
  Explain which checks establish offline, package or real-profile acceptance;
  preserve failed diagnostics, historical receipts and unqualified profiles.

### Combined ReqLLM instrumentation — 2026-10-03

- Add the host opt-in `ExAgent.Observability.ReqLLM` bridge using stock ReqLLM's
  public adapter behaviour. Reuse the ExAgent Model span for allowlisted request
  attributes and streaming timing; keep accounting/status/content and lifecycle
  with ExAgent. Preserve stock standalone tracing, child callbacks and optional
  metrics without a second generation observation or overwriting the priced ledger.
- Propagate runtime-only Model ownership across existing context/worker boundaries.
  Force metadata-only telemetry on the ExAgent ReqLLM adapter, including when the
  host enables raw capture. Reject incompatible/duplicate stock bridge configuration
  before provider IO; document startup migration, host-owned attach/detach and
  upstream in-flight TTL maintenance. No fork, exporter installation, snapshot
  change, dependency update, version bump or publication.

### Combined application workflows — 2026-10-03

- Add four opt-in SQL consumer scenarios: six-stage typed approval pipeline;
  parallel branches with two delegation levels and a collected failure; fresh-VM
  recovery after an external synthetic effect loses its ACK; and a full workflow
  combining persisted conversation/Session state, busy/abort, parallel delegation,
  two approvals, abrupt VM exit, PostgreSQL restart, archive and PubSub stream.
- Accept all four with TestModel and both real model profiles, 46 requests and
  15 synthetic effects per model. Preserve fixture failures and DeepSeek's initial
  Session marker failure; explicit ASCII-copy instructions pass the same oracle
  in both profiles. Keep independent complex ledgers, finite SQL/host budgets and
  owned process/database cleanup. Consumer precommit: 17 passes / 27 exclusions.
- Reuse the unaffected smoke receipts: combined coverage is Luna 27/27 and
  DeepSeek 26/27; native receipt case 08 remains unqualified. Library runtime,
  root lock and published contracts are unchanged; SQL dependencies are test-only
  additions to the authorized consumer. No version bump or publication.

### Observability ownership assessment — 2026-10-03

- Compare the stock ReqLLM 1.26 bridge with ExAgent's instrumentation and recommend
  one span owner for ExAgent runs. Document request-level overlap, native telemetry
  versus exported spans, orchestration/lifecycle/accounting/privacy differences,
  and the tradeoffs of delegating generation instrumentation in a future change.
  Preserve equal Langfuse/Opik acceptance of the existing A10 profile.
- Add a native SDK / local HTTP-SSE integration matrix: four cases prove one
  request with one generation observation by default, and two observations when
  the application explicitly attaches both bridges. Summing output tokens then
  doubles the traced value without changing execution accounting. No runtime,
  SDK/exporter defaults, dependency, release version or publication change.

### Application model comparison — 2026-10-03

- Select GPT-6-Luna and DeepSeek V4.1 Flash explicitly in the authorized sibling
  consumer's real suite, through stock ReqLLM 1.26/OpenRouter Chat with reasoning
  disabled. Use a separate persistent request ledger per model, reject unknown
  profiles without fallback, and allow selecting stable case IDs for finite
  causal controls. Keep the user's environment and library runtime unchanged.
- Expand the application matrix from 18 to 23 scenarios with permission denial,
  terminal tool error, busy/abort cleanup, request-budget enforcement and
  Composition with persisted approval and no extraction replay. Require exact
  marker text to reject incidental matches in unrequested code. Consumer
  precommit passes 17 offline tests with 23 real-provider exclusions.
- Execute all 23 scenarios per model. Luna accepts 23; DeepSeek accepts 22 and
  retains a reproduced native JSON receipt-content failure. Preserve diagnostic
  failures and the earlier weak-oracle false positive. Do not claim a single
  green DeepSeek wave, native extraction acceptance or reasoning-on support.

### Dependency baseline — 2026-10-03

- Audit all 43 resolved Hex dependencies against current stable releases and
  update eleven: Finch 0.24.0, Mint 1.11.0, HPAX 1.1.0, JSV 0.25.0, Ecto 3.14.2,
  test-only OpenTelemetry exporter 1.11.0, ExDoc 0.40.4 and four transitives.
  Raise the declared HTTP/decoder floors together and qualify the new JSV series
  without removing schema/callback/continuation guards. Keep gproc 1.2.0 because
  grpcbox 0.18.0 excludes 1.3.0; retain strict upstream warning diagnostics.
  Document all versions, compatible constraints and validation separately from
  earlier candidate receipts. No release version, tag or publication change.
- Require native boolean protobuf values in the OTLP span/resource and composed
  scenario probes after the upstream exporter fix. Preserve the HTTP partial-success
  and lifecycle limitations. Correct the live length-test stimulus after the model
  returns a short refusal to the old enumeration prompt; the new harmless long
  paragraph still requires an actual length terminal and zero effects.

### Candidate qualification — 2026-10-02

- Update the unreleased candidate to official ReqLLM 1.26.0 and its required
  llm_db 2026.9.8 catalogue, retaining other compatible root lock entries. Keep
  current tool/output/accounting/continuation guards. Characterize preserved
  Anthropic redacted provider blocks and reject their unqualified continuation;
  verify cache read/write aliases without double-counting input or reasoning.
  Record fresh qualification separately from the historical 1.24 receipts.
  Complete local, real-model, application, SQL and clean-consumer checks. Correct
  the tool-owner test's startup wait using the existing readiness barrier;
  preserve its cancellation assertion and the original 1.18 integrated failure.

- Add an ExDoc documentation home and ten task guides for first runs, tools/output,
  models/limits, runtime/events, durability/approvals, coordination, testing, MCP,
  troubleshooting and coding-agent integration. Keep native search, keyboard
  navigation and themes with local styling/assets. Separate current support from
  dated evidence and correct stale backend/CI acceptance claims. Require dev-only
  ExDoc0.40.3 for native Markdown/llms generation; use its public custom formatter
  to rebase flattened Markdown links while preserving snippets. Add link/resource
  readback to the local routine. No runtime API, version or publication change.

- Move routine validation to the local checkout with `bin/check`: canonical
  formatting, strict compilation, finite probes, complete offline tests, ExDoc
  and package build/isolation. Clean TAR consumers remain explicitly selectable.
  Keep the GitHub compatibility matrix manually dispatched instead of running it
  on every push/PR update. Document the22 real-provider and6 PostgreSQL exclusions;
  they are filtered cases, not timeouts or passing external-service tests.

- Reduce continuation validation overhead without changing canonical JSON bytes,
  digests, error pointers or persisted formats. Materialize diagnostic paths only
  on normalization errors and encode an already normalized, sorted JSON tree
  once with Jason's strict encoder. Keep raw ordered-object duplicate detection,
  argument gates and all retention/authority/time limits. The same profiled
  81-ACK scenario drops from27.205s to18.968s; differential and regression evidence
  remain separate from full remote acceptance.

- Make offline fresh-VM tests use per-test temporary directories and the actual
  Mix build path. Fix the seeded fanout fixture's five-leaf launch barrier on
  runners with four tool workers, preserving admission pressure and counters.
  Check the large JSON-record cap directly against the exact dirty runtime
  command so its oracle is independent of ETS call latency under CPU load.
  Preserve the original CI failures and strict stock dependency diagnostics.

- Run the authorized draft PR CI against the committed v2 checkout. Use one
  canonical formatter (Elixir1.20.0), while both supported runtimes compile and
  execute the offline suite. Construct regex permission-floor fixtures at setup
  time so Elixir1.18 can compile their full restore matrix without escaping an
  OTP reference. Bind stream-layout test parameters at runtime to avoid six
  constant-comparison warnings on1.18. Keep all assertions and strict dependency
  diagnostics intact; both compatibility fixes pass their focal strict checks
  on1.18 and1.20 without changing the distributed core.

- Qualify18 real application scenarios in the authorized sibling Phoenix consumer
  through stock ReqLLM/GPT-4o-mini at OpenRouter: chat/stream/tools, text/native/
  image extraction, Server/PubSub/Session, router/parallel/typed Composition,
  delegation and host-approved C7 approve/deny. Preserve the initial13/18 failure
  receipt and retry only the affected cases;40 total admissions/USD1.00 synthetic
  reservation, all seven owned groups closed, no observed invoice. Keep the
  invalid original multi-call batch unqualified; final case06 is sequential.
  Migrate the consumer's old private HTTP/image parser and outdated APIs to the
  public stock adapter. Its15offline tests pass; live execution stays opt-in.

- Fix instructed agents failing with `invalid_record` before Model IO inside
  Composition, router and parallel Flow. The initial canonical request may carry
  a System prefix followed by its single exactly bound User input. Preserve
  instructions, request hashes, authority and terminal-read guards; reject extra
  User parts or a System block after User. Three API regressions pass without
  warnings, with45 adjacent cases passing; no persisted format migration.

- Fix a blocked parallel Flow when one branch opens another approval round while
  a sibling still consumes a previously granted approval. Frame11 may prepare
  that exactly authorized call during a nonfatal approval drain; current deny,
  binding, owner/fence and uncertain-effect guards stay intact. Eight causal
  cases pass; a genuine pre-fix record completes in a fresh VM without replaying
  confirmed Models or effects. No persisted format or migration changes.

- Fix loss of an already priced cumulative subtotal when a custom Model stream
  ends with non-nil sparse usage. Preserve known cost as partial evidence, stop
  an estimated over-budget effect before admission, and retain complete explicit
  zero replacement. The same correction preserves failed delegate cost in its
  ancestors. Five causal and25 adjacent offline cases pass on the exact integrated
  patch; this trigger was not demonstrated on the stock ReqLLM stream adapter.
- Harden the optional observability acceptance recipe: close owned descendants
  before reaping their group leader, roll back private YAML and descriptors when
  Collector construction fails, and reject unexpected content metadata or error
  text in the Opik privacy oracle. Three counterexamples have offline regression
  evidence. No new cloud wave, SDK change or claim that previous accepted traces
  contained those violations.

- Extend the observability acceptance scope at the user's explicit request:
  Langfuse and Opik must each qualify the same A10 scenario through native
  transport, complete API readback and authenticated UI diagnosis. Preserve
  Langfuse acceptance; Opik now passes the same finite acceptance criteria.
  The optional isolated recipe accepts an application-owned projection of the
  stock converter's public map. Its Opik profile preserves native/resource
  scalar attributes as metadata with content off. Core instrumentation and
  native identities remain unchanged. Opik native export and complete API
  readback now match33spans,667attributes and12model/usage mappings in the new
  authorized synthetic workspace. Authenticated UI checks match the same twelve
  cases and248native attributes, with seven genuine browser views inspected.
  Preserve intermittent navigation/capture failures as a UI limitation; this
  acceptance does not certify backend availability or browser stability.
  Preserve the500ms/1s failed cloud receipts;
  the finite qualified Opik profile uses3s HTTP acknowledgements without retry.
  Fix the optional VM worker's binary IPC setup: a packet4 length ending in a
  UTF-8 lead byte could stall before payload decoding. Configure only that
  worker's IO as binary/Latin1, preserving safe ETF, limits and the stock client.
- The common nominal1.3.0 candidate runs2157 offline tests without functional
  failures (28excluded); its strict exit1 is retained for fixture warnings. The
  causal test-only correction uses Req's public module adapter with per-owner
  Registry bindings and excludes the separate framework application from root
  discovery. Its136affected tests pass without warnings; the full suite is not
  repeated for this correction.
- Qualify the minimal chat_tools_v1 profile through14real GPT-4o-mini/OpenRouter
  cases and17admissions; operational reserveUSD0.425 is not observed billing.
  PostgreSQL17.4 passes14recovery phases including COMMIT/ACK loss, competing
  resumers and Flow/C7 across VMs. Public recipes, MCP SDK5/5 and real
  LiveViewTest/Oban6/6 retain their exact-source limits.
- Eight independent package graphs pass56runtime contracts across
  Elixir1.18.4/OTP28.0 and1.20.0/OTP29.0.5. Strict dependency diagnostics stay red
  for stock TOML/WebSockex/gproc; no warnings are hidden or upstream code patched.
  Finite load/soak/saturation and owned-resource cleanup are recorded separately.
- Native A10 export and Langfuse API validate33observations,667attributes and
 12model/usage mappings on two fresh traces. User-authorized inspection of the
  authenticated UI matches12observations/248attributes and five screenshots:
  paused/succeeded attempts, stable run/record IDs, retries, usage provenance and
  estimated cents. Content remains off; synthetic tokens are not billing. Exact
  remote CI remains pending; neither Collector ACK nor UI proves durable retention.
- Fix actual ExDoc references, register the execution guide and preserve README
  anchors. The documentation derivative generates104HTML pages with no broken
  owned links. Later changes include documentation, test support and the two
  causally qualified fixes in the optional isolated transport recipe;
  candidate identity and evidence distinguish those from the qualified runtime.
  No version bump, release publication or consumer application migration.

### Official Mint security patch and consumer floor

- Require official Mint1.10.2+ within1.x and pin the root to1.10.2. This addresses
  the maintainer's HTTP/1 framing and HTTP/2 header/frame buffering advisories
  CVE-2026-94194, CVE-2026-91043 and CVE-2026-92103. Consumer applications with
  older constraints or locks must update them; the library lock alone cannot
  protect consumer resolution. See design8.45 and the migration guide.
- HPAX1.0.4, ReqLLM1.24 and every other root lock entry are retained. The official
  TAR checksum is verified; fourteen selected real local HTTP transport cases
  pass in a private graph. Final-candidate, HTTP/2-peer and live-provider evidence
  remain separate. No source patch, fork, version bump or publication.

### Bounded durable host routing and parallel collection

- `Coordination.Flow.new/run/resume` adds a trusted versioned router and flat
  parallel fan-out/fan-in. Leaves use the original agent loop and shared scope;
  structural roots create no Model request. Outcomes and merge follow definition
  order, with explicit `fail_fast` (default) or `collect` failure policy.
- Frame11 has its own selection/merge phases and causal branch failures, while
  readers9/10 and their journals remain unchanged. C7 drains admitted workers to
  DOWN before pause; partial approvals and competing resumes keep the same CAS
  authority. Confirmed historical branches and terminal resumes are data only.
- An admitted Model response arriving during a sibling approval drain can
  persist its real tool batch and share the quiescent pause. Unattached selected
  workers retain `not_started`; explicit recovery of a known interrupted drain
  completes attached work without replaying confirmed IO or starting queued
  branches. Unknown effects/control preserve uncertainty and abandoned budget.
- Resume checks current deadlines only for selected executable branches, binds
  the root deadline to claim, and checks effective deadlines before loaders and
  codecs after a late ACK. Historical or unselected branches remain data only;
  a confirmed claim is retained on rejection without invented refunds.
- Pure host selection/merge require versions and admitted ACKs. Missing outcome
  after a crash remains uncertain without replay or refund. Known fail-fast drain
  can close only from the root owner after every effect is confirmed; collect
  retains failures alongside paused or completed siblings.
- There are at most32 branches and32 live branch workers (default concurrency4).
  Portable branch and merged JSON limits are independently64KiB, reducible and
  persisted. Exact/+1 produces data or an explicit marker/error; omitted typed
  output keeps its original checkpoint evidence. Limits do not promise admission
  of any batch/depth into8MiB, and do not increase payload/global bounds.
- Durable delegation now preserves native tool→delegation→child span ancestry
  during execution/resume, without instrumenting a completed child again. The
  public offline Flow plugin proves7requests/3attempts/2external effects under a
  common application context. Matrix, migration and limits are in design8.44/R6;
  SQL, candidate FULL/package and live acceptance remain separately recorded.

### Public continuation and retrieval recipes

- The external job recipe inspects the same continuation before dispatch:
  pending approvals wait, ready/approved resumes the saved cursor, terminal
  duplicate deliveries return data, and uncertainty requires host recovery.
  The host supplies authentication, versioned definitions and fresh deps.
- External retrieval accepts only a query; its trusted host supplies the space
  and source. Results are bounded and remain ToolReturn evidence. Returned errors,
  exceptions, throws and capturable exits are sanitized at the source callback
  boundary without another call or exposing private messages in partial history.
- A single integration review found that exception gap; the owner corrected it
  with four error-form regressions. MCP binding/SDK and these recipes have bounded
  offline receipts in R7; real frameworks and the final package remain separate.

### MCP endpoint/principal binding for persisted continuation

- MCP Client accepts explicit host `continuation_binding` endpoint/principal
  references and binds transport, protocol and a digest of its public HTTP URL.
  Changed targets or principals cannot spend an existing persisted approval;
  same-principal credential rotation preserves identity. Session IDs, headers,
  credentials, PIDs and executable captures are never persisted as authority.
- Binding lives in private `Tool.execution_binding`, preserving model-facing
  schemas/descriptions and existing local/legacy fingerprints. Unbound MCP tools
  remain ordinarily usable but fail before persisted Model/tool IO. HTTP bound
  URLs reject userinfo/query/fragment; bound stdio confirms the declared revision.
- Historical unbound MCP pauses require a new bound execution and explicit
  approval rather than silent migration. Host references declare identity, not
  peer authentication or proof of credential ownership. See design8.43 and the
  durable MCP binding guide. Combined causal/fresh-VM focal11 and the single R7
  integration review are recorded in the roadmap; no production/SQL/cloud
  qualification, version bump or publication.

### Executable durable delegation and causal failure closure (integration)

- The Frame10 composition producer and restore execute nested delegation through
  the original fenced journal and bounded catalog. Mixed sibling effects and several
  asks drain to a quiescent C7 pause; worker DOWN precedes pause/failure ACK.
- Explicit recovery distinguishes confirmed child raw before wrapper admission
  from uncertain admitted wrapper control. JSON-only fresh-VM continuation preserves
  completed callbacks, authority, usage and exact host counters. Lost ACK retries
  confirm the same command and never dispatch tool/model/wrapper callbacks.
- Confirmed tool/wrapper, retention, rejected-accounting and host preparation
  errors close failed after admitted effects drain. A rejected usage observation
  preserves its marker and confirmed subtotal without a fabricated ledger debit.
  Unknown Model/tool IO keeps its uncertainty guards, requiring explicit recovery.
- Oversized confirmed text/typed child output gets a canonical fatal raw before
  the parent wrapper. The certificate derives the marker from the exact confirmed
  Model/history/output preimage and persisted parent slot; generic node/root failures
  remain closed. Current denial can reject an approved ask with no effect.
- No migration of7/8/9, version bump, publication, router/fan-out/fan-in or external
  backend qualification. Accumulated offline evidence and limits are recorded in R6.
- Preserve ordinary retry controls; only rejected accounting forces a fatal retry
  decision. Restored confirmed raw is checked against the current narrower tool
  slot before its wrapper runs; settlement keeps a marker and fatal control while
  retaining historical raw, effects, completed child and usage. Both paths have
  public C7/recover regressions. Authentic legacy9 CAS/codec fixtures retain the
  old contracts; current10 admission/ACK tests use its actual command shape.

### Durable Frame10 tool slots and typed omission (implementation)

- Frame10 intersects each portable tool-result slot with64KiB. The ordinary1MiB
  payload default previously required24MiB of independent JSON projections per
  call in an8MiB record, rejecting tools/accounting/C7 before tool IO. Record bounds,
  admission and cleanup reservations remain unchanged; a64KiB slot does not promise
  admission of arbitrary batches or nested trees.
- Oversized durable returns retain an omission marker and fail without silent
  truncation or automatic replay. Return a bounded external-resource reference
  when the result needs more space. Ordinary runs and persisted lifetimes7/8/9
  retain their limits. Restore preserves the persisted slot without widening it.
  The canonical Outcome envelope also fits the slot:65536 bytes retain the result;
  65537 retain the marker/error and forbid the wrapper. Usage remains separate.
- A sequence's typed output omission may ACK its completed cursor while returning
  a checkpoint error and blocking successors. Delegated omission remains unable
  to produce successful raw parent data. No snapshot migration, version bump or
  publication. Verification is recorded in R6 after integration.

### Internal Frame10 compositional exhaustion capacity (accepted internal subset)

- Reserve every possible subset of terminal output copies alongside still-pending
  sibling branches, crediting only the exhausted node's retired slot in each
  closure alternative. No second raw-result credit, schema/limit/guard changes.
- Source−1/exact/+1 and per-phase conservation verified across eight permanent
  variants, plus corruption/oversized-raw negatives. Existing typed/plain closure,
  callfatal, control/receipt and qualified accounting tests remain green.
- Original boundary remains historically red at its sink-funded "roomy" setup;
  separately authorized two-line copy passes without changing source assertions
  or production limits. Independent review and previous parent probes passed;
  receipt/provenance in `docs/development/r6-implementation.md`. No producer/VM/R6
  acceptance and no new runtime tests for this documentation update.

### Internal Frame10 certified output exhaustion (accepted internal subset)

- Preserve OutputResolution1 keys and retry decision as terminal invalid-output
  evidence at exact exhaustion, not another retry permission. Atomically append its
  final parts once without incrementing used, certify NODE failure/frontier and
  canonical delegated raw. Validate original Model/descriptor/history/counts; never
  decode callbacks, fabricate requests or admit generic failed-output records.
- Select confirmed CALL/NODE errors by structural order; drain only admitted work,
  retain ambiguity guards, completed children, raw/partial results and qualified
  usage. Reuse failed closure and current-claim refund exactly once.
- Reserve mandatory terminal copies before validation; spend only their matching
  history/control/receipt credits. Source-prefix capacity tests, not later sinks.
  Legacy7/8/9 and producer/restore guards unchanged; no schema/version migration,
  public runtime/VM/R6 acceptance, new retry API or release bump.

### Internal Frame10 final-control capacity correction (review pending)

- Spend each call's existing metadata allowance as its final control materializes;
  keep the bounded control slot independent of success/cancellation alternatives,
  raw sources, frontier and future history. No payload/limit or legacy changes.
- Spend the child/host settlement receipt exactly once (effect-backed calls already
  release theirs), and the batch-resolution receipt on materialization. Consumed
  batches do not receive a second credit. Preserve successful consumption capacity.
- Real-CAS source-prefix ±1, maximum escaped receipts/control and plain/Unicode/
  escaped return regressions; no producer10, VM/R6 acceptance, migration or bump.

### Internal Frame10 confirmed call-fatal terminal closure (review pending)

- Add fenced internal finish after admitted work drains: preserve selected exact
  fatal, all evidence and confirmed partial results; block unfinished calls and
  cancel only eligible nonterminal nodes without synthetic returns or consumption.
  Completed children and settled calls remain immutable. Ambiguous callbacks and
  running/unknown effects prevent closure/refund; no new admission after fatal.
- Atomically release ownership and refund the current claim once using existing
  budget math. Reserve alternative success/cancellation projections before admission,
  independently of receipts/frontier; retain materialized data without double credit.
- Data-only Continuation.get reports failed10; terminal deletion remains retention
  guarded and structural reset remains closed. No legacy failed state, public
  Composition.resume10, producer/VM/PID-drain guarantee or new recovery API. Other
  fatal origins, output exhaustion and general cancel/expire remain closed/pending.
  No format migration, bump or publication; cumulative independent review required.

### Internal Frame10 final-control fatal drain (partial, review pending)

- Atomically retain confirmed wrapper result/control and close new admissions;
  select call-origin errors by structural path and original response order, not
  arrival. Already admitted outcomes/wrappers can persist without new IO or replay.
- Globally reject historical/unbound fatal continuation; preserve raw sources,
  immutable completed children, qualified usage and ambiguous callback markers.
  Reserve the additional bounded frontier projection independently of tool/output
  slots before batch admission, crediting only materialized frontier bytes.
- This is not failed-terminal support: raw/host/root/node fatal, exhaustion,
  blocked/cancellation and terminal refund/facade remain closed and pending.
  No producer10, legacy migration, budget math changes, VM/R6 acceptance or bump.

### Internal Frame10 successful structural closure (review pending)

- Add fenced `step_output` CAS from confirmed plain/typed output: immutable step
  prefix/input, ordered advancement and atomic root completion. Certify every node,
  consumed batch and terminal state; preserve scope, qualified usage and authority.
- Return only the current claim's unspent active budget using existing refund math,
  once; no delegated refund or replay debit. Reserve plain result copies/receipts
  at response ACK alongside the existing typed-output reservation.
- Data-only Record/get inspection accepts certified completed10. Public composition
  resume10 remains closed; its definition-bound terminal projection is a pending
  consumer seam, not a partially enabled runtime. Trusted attestations do not prove
  callback semantics or authenticate arbitrary snapshots. No schema/ledger change,
  legacy migration, producer10 activation, failed/recovery expansion or release bump.
  Real-CAS tests are not live callback/VM/SQL or R6 acceptance.

### Internal Frame10 output capacity correction (review pending)

- Reserve pending attested output history/result copies and canonical delegated
  raw/observation growth before ACK, with one consumable receipt slot. Credit only
  the matching tool result projections, never the same bytes twice; consumed and
  historical output entries retain evidence without a repeated pending charge.
- A checkpoint too small for mandatory consumption now rejects output_resolution
  atomically instead of accepting an unconsumable attestation. No payload truncation,
  larger limit, producer10 enablement, legacy7/8/9 migration or accounting changes.
  Real-CAS boundary/escaping/replay/sibling regressions are not product/VM acceptance.

### Internal Frame10 typed output/retry CAS (review pending)

- Admit trusted output attestations through fenced CAS and globally certify their
  Model source, descriptor/hash, history position and exact retry counters/limits.
  New internal `output_consume` consumes retry once without admitting a request;
  approval drain/pause/decisions/reclaim retain that evidence.
- Typed delegated `node_complete` consumes success and creates canonical child raw
  atomically. Raw X may subsequently settle as wrapper Y; no second usage contribution
  or historical repricing. Validation/hook callbacks never run on data decode.
- Existing persisted formats and legacy7/8/9 producers are unchanged. No automatic
  migration, public mode or release bump. Uncertified exhaustion/fatal/rootterminal/
  recovery and producer10 remain outside this internal subset. Real ETS/CAS tests
  use synthetic trusted command inputs, not live hooks/VM10/SQL or R6 acceptance.

### Internal Frame10 qualified accounting (review pending)

- Correlate non-null Model/tool usage with existing CAS outcomes, observations and
  Scope2 operations. Preserve availability/quality/costs, ancestral sums and exact
  host counters; no historical repricing, wrapper/delegate redebit or receipt replay.
- Tool outcome accepts optional trusted usage separately from ToolReturn history,
  whose codec remains unchanged. Partial10 completeness uses availability; legacy
  certificates retain their existing rule. ScopeLedger aggregation now uses its
  existing nil-capable decoder, never treating absence as zero.
- Apply existing retrospective token/cost and request/tool limits at new admissions.
  Invalid/retained/oversized accounting rejects atomically with confirmed progress
  intact. No new ledger/Usage format, migration, producer10 or unsupported terminal/
  fatal/recovery expansion.26 new synthetic-input real-CAS tests; selected regression
  235 passes and2 original probes pass separately after the authorized old Model
  oracle update. Injected wrapper usage still rejects; forced compile112WA, global
  format/diff pass. Historical red runs remain recorded; independent review pending.

### Internal Frame10 causal fixes (independent review pending)

- Reject new model intents over non-executable history and unknown child finals;
  preserve confirmed evidence and unresolved wrapping, without implicit recovery.
- Credit actual materialized raw/final/leaf-result JSON against the existing closure
  reservation; retain worst-case future slots, metadata and cleanup/receipts. No
  larger limits or smaller coefficients.
- Certify observed post-before-hook malformed/schema failures through the fenced
  preparing transition, preserving original identity/hash and exact status/retry.
  Do not revalidate original arguments or fabricate effective bindings.
- Internal unpublished10 only: invalid previously tolerated rows now reject;
  legacy7/8/9 and producer9 unchanged, no automatic migration or release bump.
  Real-CAS regression evidence is not producer10/VM/SQL or product acceptance.

### Internal Frame10 CAS checkpoint (pending independent review)

- Build records from real Store create/claim and narrow, fenced operations through
  nested mixed B→D pause, two public decisions and reclaim/frontier. Roundtrip each
  ACK; atomic child/source/scope/authority, raw observation and final leaf outcomes.
  Child raw X can settle as Y only after wrap ACK; no generic receipt authorization.
- RequestData2 retains exact portable tool fingerprint preimages for Frame10-only
  delegated input/ref/schema checks. RequestData1 bytes and producer9 remain intact;
  no automatic migration, public mode option or publication.
- Unknown/malformed/schema host failures need no invented binding/effect; prepared
  permission denial keeps its projection. CAS/capacity failure does not manufacture
  not-executed results. Conservative closure reserves reject before tool phases.
- Verified113 focal cases (14 new),207 selected legacy cases. Trusted command inputs
  are not live workers, VM, SQL or producer10 acceptance. Non-null external usage,
  output resolutions/retry, root terminal/recovery and fatal/output_failed remain
  rejected: this checkpoint is not completion of the full transition mandate.

### Internal Frame10 source preparation (not runtime admission)

- Add pure child-terminal raw projection and SOURCE certificates. Failed10 is
  explicitly lossy: portable error.message determines content; complete error stays
  in control. Future producer and restore must share this helper. Legacy7/8/9 and
  ordinary delegation are unchanged; no persisted migration or release bump.
- Certify the exact observed host permission-denied variant without fake effects.
  Other host failures, current authority and final-wrapper evidence remain closed.
  Synthetic tests are not producer/VM/atomicity acceptance. Global evidence10,
  Record execution10 and transitions remain rejected.

### Active sequence evidence — bounded offline acceptance (2026-09-29)

- Accepted active Frame9 final/resolved/accounting-accepted batches, own continuable
  prefixes and current attested output retry/success, including historically consumed
  approvals. Same `Composition.resume/3`, explicit recover and exact reference; no
  API/format migration. Legacy7/8/single9 and C7 first-all-pending remain accepted.
- Owner FULL1845 passes/28 excluded/1410.3s exit0, compile109WA/global format/diff0;
  favorable review40 existing+4 own cases,9+306 identities. Parent checked9 hashes
  and roundtrip copy, reran the same4 corrected probes:4 passes/16.7s/exit0. Owner55
  cases are25+30. Reports/hashes: [R6 implementation](archive/2026-v2-development/r6-implementation.md).
  Owner54/55 red→focused4→FULL green and harness failures remain historical. Review
  original3/4 wrong allow-over-ask oracle stays red; separate corrected copy4/4,
  no source fix. Current allow cannot widen original ask.
- Consumed approval is resolved history, never authorization for a new request even
  with identical call ID/args. Global Record/retry-plan guards precede private views;
  reducers retain original records. No historical repricing/redebit; exact host
  counters remain distinct from qualified normalized/estimated usage. Current fatal
  is operational failure without C/final refund; historical fatal rejects, typed host
  preparation retains precedence. Structural retry stays unsupported; a tool exception
  leaves unresolved intent, not a confirmed unknown outcome.
- Inflated token parsing is separate from valid CAS/JSON+cleanup/receipt capacities.
  ETS and cross-VM files do not certify SQL durability; started callbacks have no
  atomic preemption promise. No mixed/raw/uncertain/delegation/router/parallel/general
  R6 or SQL/live/production acceptance. Next: read-only structural research into
  delegation+C7 quiescence/mixed control; no further implementation activated.

Historical functional checkpoint and owner matrix, before acceptance:

- Extend the same unit with30 active-history matrix cases (55 total): consumed
  approval authority/binding/effective args, qualified contributed tool accounting,
  observability deadlines, ownership/fencing and exact capacity boundaries. Runtime
  is unchanged from the functional checkpoint; token parsing is tested separately
  from valid CAS capacity. Final verification and independent review status are in
  [R6 implementation](archive/2026-v2-development/r6-implementation.md).
  Final integrated FULL:1845 passed/28 excluded,1410.3s,exit0; forced compile109 WA,
  global format/diff pass,306 source identities unchanged. Independent accumulated
  review and parent acceptance remain pending.
- Restore resolved active Frame9 tool batches/prefixes, terminal text after tools,
  and current attested output retry/success using existing consumers. Retain consumed
  approvals as immutable history, bound by run/request/call and complete safe batch
  resolution. Global validation and administrative retry-plan guards remain intact.
- Two real fresh VMs continue A→B public approvals→resolved batch→output retry→B→C
  with no historical replay/repricing:6 requests,3 tools,cost58.25 new cases cover
  control order/retry counts, current deny, CAS, late ACK, Store-only tokens, corruption,
  fatal/preparation precedence and abandoned finite budget. Exact verification and
  remaining matrix are in [R6 implementation](archive/2026-v2-development/r6-implementation.md).
- No API/persisted-format migration or version bump. Explicit recover and exact
  references remain required. Independent review and acceptance remain pending;
  this does not accept mixed/raw/delegation or general R6.

### Experimental sequence approvals — bounded offline acceptance (2026-09-29)

- Accepted first all-pending own batch on Frame9 sequences: confirmed paused root
  and leaf projection, halt before C, host decisions and new-claim VM resume without
  prefix effect replay or repricing, exact counters/reservations/root refund.
  Owner FULL1790 passes/28 excluded/1121.2s exit0 is separate from favorable review
  271 existing+7 own probes, compile108WA/global format/diff0 and15+303 identities.
  Parent checked15 hashes/helper/runner and a roundtrip-verified copy, then reran the
  same7 probes:7 passes/13.2s/exit0, not additional cases. Owner57 cases are43+14.
  Reports/hashes and accepted old-test provenance are in
  [R6 implementation](archive/2026-v2-development/r6-implementation.md); historical failures remain.
- All-pending certification follows async results; mixed siblings can already have
  effects and fail closed without pause/refund. No atomic batch preadmission promise.
  Current permission deny may yield denied outcomes and continue C without B tools;
  administrative deny is terminal. Declared refs/policy reject preclaim; current
  schema/actual Model binding checks are postclaim. Inflated token parse−1/exact
  candidates return invalid_command, +1 invalid_checkpoint_token, not oversized
  valid commits; JSON capacity is separate. Already-started callbacks are not preempted.
- No general R6/mixed/raw/delegation/router/parallel, SQL/live/production or MCP
  endpoint/principal binding acceptance. Next work is read-only investigation.
  Host run/get/decide/resume usage and directional Record2/Frame9 compatibility are
  documented in design8.41; this receipt is documentation after the reviewed bytes.

Historical owner implementation/verification, before independent acceptance:

- Pause a Frame9 sequence at an active leaf's first all-pending functional tool
  batch. Return confirmed paused root/step projection, no output, real continuation
  reference and no successor execution. Persist root snapshot/runtime unchanged;
  the child stays running. Lost ACK exposes only confirmed partials and real tokens.
- Use public continuation decisions: partial pending, final approve ready, deny
  terminal; decisions perform no execution or claim. Resume approved batches with
  current authority, existing batch reservations and immutable historical approvals.
  Human wait excludes active budget but retains TTL/logical deadlines; old persisted
  deadlines remain restrictive. Mixed batches may already have sibling effects and
  reject without a quiescent pause or refund.
- Explicit experimental Record2 extension with existing Frame9/Approval1: older
  readers reject new C7 rows; no migration, duplicate mode or version bump. Consumers
  must handle paused and explicitly inspect/decide/resume. Global journal validity
  does not imply partial approved effects are safely resumable.
- New43 VM/ACK/CAS/time/corruption/capacity cases; owner FULL1776 passes/28 excluded,
  1098.2s, exit0. Forced compile108 WA, global format and diff pass;303 source paths
  unchanged across FULL. Exact evidence and independent review status are tracked
  in [R6 implementation](archive/2026-v2-development/r6-implementation.md).
  No independent C7/R6 or production acceptance is claimed.
- Additional owner matrix:14 cases isolate token parsing ±1 from CAS record capacity,
  exercise post-approval refs/policy/schema/current Model binding changes and hold
  approved-tool/next-Model observability across real budget/lease expiry, with timely
  controls. Runtime unchanged;129 focused cases and integrated FULL1790 passes/28
  excluded (1121.2s, exit0); forced compile108 WA, format/diff pass. Evidence and
  old-test provenance are recorded in R6 implementation; independent review remains open.

### Experimental Composition.resume — bounded offline acceptance (2026-09-29)

- Accepted ready Frame9 empty/between/input without own operations, safe text terminal
  without own tool history and admitted typed-success; completed remains data-only.
  Explicit administrative recover, exact closed-tree import and inert prefix accounting
  preserve the same lifetime without replay/repricing. Finite abandoned budgets still
  deny; unlimited recovery stays subject to current limits. Old persisted deadlines
  are not expanded. Host counters remain distinct from qualified normalized/estimated usage.
- Final owner FULL1733/28 excluded/967.8s exit0; fresh favorable review29(2+10+17)
  +113 focused+3 observability; parent checked6/6 identities and reran the same15
  (2+10+3) probes in12.6s exit0, not15 additional cases. Receipt and report hashes:
  [R6 implementation](archive/2026-v2-development/r6-implementation.md). This supersedes the historical
  pending-review statements below, preserving P1/P2 reds, harness failures and old10ms
  sampling results. No active multileaf batch/output retry, raw/uncertain, C7 compositions,
  delegation, router/parallel, general R6 or SQL/live/production acceptance. MCP SDK
  qualification stays separate; no R7/A9/G4 expansion or publication.

Historical implementation and fix evidence, before the final receipt:

- Recheck effective Scope authority after durable Model intent ACK and observability
  callbacks, immediately before buffered/stream dispatch. Shrink the timeout using
  the same original deadline. Expired attempts return the existing RunError without
  Model IO, preserving committed unresolved intent and confirmed partial state; no
  outcome, refund or replay is invented. Shared run/resume/stream fix, no persisted
  migration or API change. Seventeen permanent dispatch tests cover expired and
  timely Model/tool ACKs. Final worker FULL1733 passes/28 excluded,967.8s,exit0;
  compile107 WA, global format and diff pass. Independent review and acceptance
  remain pending; final identity and preserved red evidence are in R6 implementation.
- Correct review P1/P2: active restore and normal descriptors share one monotonic
  deadline fixed at fresh claim ACK, including owner/codec/preflight elapsed time.
  Known expiration rejects the next preparation phase or IO without renewing the
  reservation. Root option values use the existing structural Scope validator before CAS,
  returning bounded RunError without consuming a claim. No compensating refund,
  persisted migration or new validation policy. Consumers should handle these
  existing error reasons, including rejection of model-unaware root estimators;
  ordinary nonstructural estimators remain valid. Already-started callbacks are not rolled back.
  Original independent probes reproduced three failures, then all ten passed;
  ten permanent regressions added. Final worker verification (2026-09-29):
  FULL1716 passes/28 excluded,948.9s,exit0; forced compile107 WA, format and diff
  pass. Final identities are recorded in R6 implementation. Fresh review is still required.
- Resume exact public references with strict run options and explicit administrative
  recovery. Reuse the journal, Scope and Writer; completed prefixes are inert and
  preserve historical accounting/prices. Admit empty/between/input and safe text or
  typed-success terminal multileaf boundaries; singleton7/8/9 subsets remain intact.
- Preserve claim/output/input ACK-before-IO and real pending tokens. Completed reads
  need no claim or callbacks; expired historical leaf deadlines do not block suffixes.
  Finite abandoned budgets remain exhausted. New runs distinguish logical root
  authority from per-attempt lease/budget; existing stored deadlines are not relaxed.
- Bind current root deadlines into claim CAS and recheck time after receiving ACK,
  before owner/model callbacks. A late confirmed claim stays visible in the partial
  without granting further execution; an unacknowledged claim keeps its real token.
- Additive experimental API, no persisted migration, version bump or publication.
  Host must explicitly recover expired claims and use the returned exact revision.
  Active multileaf tool history, retries awaiting output, raw/uncertain, C7 and
  delegation remain unsupported. Owner verification:33 new cases and integrated
  FULL1706 passes/28 excluded,933.0s,exit0; forced compile107 WA and format pass.
  Evidence in R6 implementation; independent review remains pending.

### Experimental Composition.run — bounded offline acceptance (2026-09-28)

- Correct admission failures mislabeled as mapping: preserve bounded quota/deadline/
  capacity reasons and report preparation, while genuine mapping failures remain
  mapping. A trapping caller losing Writer now receives operational RunError,
  only previously received confirmed state, partial usage and no invented token.
  Includes open and both record/metadata read boundaries; normal linked death stays.
  Experimental bugfix, no persisted migration; consumers should handle the original
  admission reason instead of invalid_composition_input. Independent fix review is
  favorable; the sealed probe remains4/5, with its old-reason assertion corrected
  only in an authorized copy, independently checked and rerun by the parent.
- Add durable fail-fast execution with required continuation configuration, strict
  root/step options, one Scope/Writer/claim and existing OTel tracing. Completed
  inspection shares the portable confirmed projection, including ordered steps,
  qualified ancestral totals, omission markers and claim attempt identity.
- Operational RunError partials expose the confirmed prefix, failing step/phase and
  existing checkpoint token before cleanup. No model objects or live outputs are
  used as completion evidence; rejected/unconfirmed accounting stays partial.
- Additive experimental API for the pending major; no persisted migration, new
  resume API or active multileaf restore. Internal completed inspection now returns
  the expanded result. Verification and the exact boundary matrix are in R6
  implementation. Acceptance covers durable sequential execution and completed
  data-only inspection, not C7 compositions, raw/uncertain recovery, delegation,
  routing/parallel execution, general R6 or production.
- Add real sequence capacity probes for Writer admission, full JSON plus cleanup,
  checkpoint tokens and receipts at minus/exact/plus one. Real CAS checkpoints
  grow the receipt journal; cancellation preserves uncertain intents and does not
  refund abandoned reservations. Runtime and persisted contracts are unchanged.
  Final owner FULL1673 passes (28 excluded),885.2s,exit0; independent review62
  focused+5 corrected prior probes+2 new terminal-loss probes passes. Parent checks
  26 source hashes and the single assertion correction, then reruns the same7
  probes,7 passes/3.3s/exit0, not7 additional cases. Historical FULL1651/1652 stays
  failed. Evidence identities are in [R6 implementation](archive/2026-v2-development/r6-implementation.md).

### Frame9 durable sequence vertical — bounded offline acceptance

- New structural roots use9. The internal step seam now runs A→B→C through one
  Writer/Scope/CAS journal, with persisted-output mapping and PID/revision/index
  tickets consumed before attach CAS. Intermediate output preserves the root
  claim/lease/budget; final output refunds once from that claim.
- Explicit9 accounting, partial evidence and reservation paths preserve completed
  prefixes. Active multi-leaf restore remains blocked before claim; validated
  completed sequences are data-only. Legacy7/8 lifetimes keep their versions.
- At that phase1 milestone there was no public execution API or migration; phase2
  integration and acceptance are recorded above. Evidence and boundary matrix
  are recorded in R6 implementation; broader recovery remains open.

### Historical Frame9 validation groundwork — preparatory milestone

- Add explicit structural validation of ordered sequence prefixes, `between_steps`,
  exact binding/authority links and omitted-predecessor rejection. Partition tool
  and output evidence by leaf while retaining global orphan checks and globally
  unique host request IDs; provider call IDs may repeat across requests/leaves.
- This is preparatory internal work: new roots still use8; Record/Writer do not
  yet admit9. No persisted migration or public execution API is enabled. Existing
  lifetimes and authentic historical fixtures remain unchanged.
- Owner31 new tests and focused523 pass offline. Combined evidence tests use
  independently executed leaves, not a durable A→B→C execution. Producer/transitions,
  tickets, terminal refund, restore and the remaining phase1 matrix are pending;
  no sequencer acceptance is claimed. Details in R6 implementation.

### Internal Frame8 final/control restore — bounded offline acceptance

- Bounded consumption of confirmed tool prefixes and resolved current
  batches, selecting the current request before historical output attestations.
  Ordered portable control and lifetime counters survive restore without effect
  replay or duplicate accounting. New IO retains current/original authority.
- No persisted migration or public API addition; legacy tool histories, unresolved,
  uncertain, raw/no-control, rejected/omitted evidence, approval/retry-plan profiles
  and delegation/A→B remain blocked. Acceptance covers single-leaf Frame8 only;
  general R6 and SQL/cloud/live qualification remain open.
- Fatal recovery returns bounded portable control data (or derived retry exhaustion),
  not reconstructed BEAM exceptions. Returns append once; current output configuration
  and model preflight still apply. Preparation/retention errors preserve confirmed
  history without contradictory tool stubs. Lower admission quotas do not retroactively
  invalidate historical close/fatal, while further IO uses intersected authority.
- Owner matrix99 and focused261 pass. Both obsolete restore exclusions were updated
  under explicit authorization. The separately authorized MCP deadline oracle now
  accepts either normal transport completion or guardian kill with exact PID/ref;
  two deterministic ordering tests preserve socket, timeout and late-success checks.
  MCP runtime unchanged; owner final FULL1568 passes/28 excluded,716.8s,exit0.
  Independent review50 distinct cases (43 focused+3 independent+4 adjacent) found
  no reproducible P1/P2. Parent verified12/12 source hashes and reran the3 intact
  probes,9.3s,exit0, accepting this bounded slice. Evidence identities are in
  [R6 implementation](archive/2026-v2-development/r6-implementation.md); historical failed gates
  and the diagnostic remain recorded with their original results.

### MCP Streamable HTTP — integrated, bounded offline acceptance

- Add opt-in `transport: :streamable_http` with an application-owned Finch pool
  explicitly configured HTTP1-only; public metrics cannot reliably detect HTTP2.
  MCP2025-06-18 supports bounded JSON and terminal-aware SSE, exact request IDs,
  session invalidation, deadlines and worker cleanup without redirect or effect replay.
- HTTP consumers configure/supervise the pool, handle uncertain remote effects and
  explicitly reconnect after session expiry. Close can return a DELETE error while
  still stopping the client. Existing stdio consumers need no migration.
- Discovery uses normal Tool schema/permission validation; pagination and nontext
  results reject explicitly. Limits bound host postdelivery retention, not upstream
  allocation. No persisted format migration or version bump.
- ROOT integration accepted by the parent after diff/docs review,377/377 manifest
  checks and9/9 paths byte-identical to the private delivery. Parent review77 cases
  (8 intact probes+69 adjacent),20.9s exit0, is separate from owner FULL1467/28/508.9s
  and private acceptance121+6+2/parent8. REPORT9b192949 and `parent-review.*` evidence
  are identified in the [roadmap](archive/2026-v2-development/roadmap-v2.md); this receipt is docs-only.
- Bounded SDK interoperability accepted2026-09-28: official Python mcp2.2.0,
  stdio2024-11-05 and HTTP2025-06-18 JSON/SSE × session/stateless, localhost text tools
  through real Client/Tool/permissions. Owner5/5 and independent review5/5 are the
  same cases, without skips; parent checked source identity, not another test run.
  Harness integration remains pending. HTTP limits65KiB/pending4/tools4 do not apply
  to stdio defaults8MiB/128; this was not a stress test. Reports/hashes in roadmap.
- Persisted C7 endpoint/principal binding, OAuth/TLS, SDK cancel/reconnect/chaos,
  protocol2026 and other SDKs remain unqualified; no multileaf/SQL qualification
  or closure of R7.4/A9, R7, G4 or general R6.

### Durable pause observability — bounded offline acceptance, pending major

- Paused runs close their span as `paused` without an OTel error. Resume has a new
  attempt/span under the same lifetime identity. Add bounded `exagent.attempt_id`
  and allowlisted public continuation identity, never actors, tokens or records.
- Continuation references must be plain maps without `__struct__`, with integer
  version exactly1 and validated bounded IDs. Invalid references are omitted as a
  whole while independent valid result IDs remain available.
- Migration: dashboards must distinguish a paused attempt from durable completion;
  correlate run/attempt/continuation record IDs. Request/tool counts and usage are
  cumulative lifetime snapshots, not successful effects or per-attempt deltas.
  Do not sum resumed snapshots or root/child/generation totals. No persisted migration.
- Private review145+9 and parent9 accept this bounded projection; ROOT integration
  is now accepted after independent review9+69 (REPORT c58bcc93). Earlier FULL1423/28
  remains integrator evidence, separate in the roadmap. Administrative tracing and G4/backend
  acceptance remain open; Langfuse is provisional, not a final platform selection.

### Internal Frame8 tool evidence — accepted offline

- Independent per-effect accounting observations and ordered
  postsettle control, with durable rejection of invalid/omitted/nonportable usage
  and explicit partial totals. Existing Message/Outcome1/RequestData1/Record2/Scope2
  shapes remain; Frame8 introduces `tool_batches` only for new structural roots.
- Migration plan: existing Frame7 lifetimes keep writing7, without inferred
  observations or relabeling. The producer alone did not enable tool restore;
  the accepted final/control exception is described above. Tool-free subsets remain.
- Raw observations and accepted accounting commit before ACK/after-hooks; invalid,
  omitted or nonportable usage is rejected durably before applying an external
  contribution. Partial totals remain visible after refresh and in persisted usage.
- Ordered postsettle control uses the same pure retry reducer, preserves the first
  fatal error, and commits before further work. Batch-wide evidence/cleanup is
  reserved before tasks. Historical schemas use request-local limits.
- CompositionRestore's discriminator accepts7/8 while retaining all executable
  guards; completed remains data-only. Verification and independent review status
  are tracked in the R6 implementation document; no publication is implied.
- Independent review95 cases and parent7 intact probes accept the producer/validator
  only. Owner FULL1409/28 is separate evidence; ambiguous legacy usage/retry is not
  migrated or relabeled. General tool restore and R6 remain pending.

### Runtime-owned Model-hook counters — accepted offline, pending major

- Model hooks can observe but cannot replace `tool_retries`, `output_retries_used`,
  `run_step`, `tool_calls`, `max_steps` or `agent.output_retries`. Writes are ignored
  after each capability, before the next callback and admission/persistence/IO.
- Migration: configure limits before starting the run and remove counter overrides.
  Valid model/settings/agent/tool selection, selected tools' `max_retries`, request
  projection and response transformations remain supported. Generic map pipelines
  retain their behavior; malformed callback results are not repaired.
- This behavioral change targets the pending major, without a version bump. It
  introduces no persisted evidence or migration of ambiguous legacy counters and
  does not close persisted retry/usage integrity or enable additional restore.

### Internal historical tool batch integrity — accepted offline

- Structural Frame validation binds consumed function-call batches to their exact
  request cardinality. Output-resolution siblings do not admit batches.
- Decode and CAS reject coordinated batch reductions even when ledger totals agree.
  Valid records require no migration; historical costs are not recalculated and nil
  usage requires no invented contribution. Legacy agent/raw contracts remain unchanged.
- Tool usage integrity remains blocked: serialized ToolReturns and outcome hashes
  omit usage. Existing history cannot prove per-call contributions; a persisted
  evidence contract must be decided before adding that validation.
- That batch-only change did not enable tool-prefix restore or protect retry counters.
   Independent review accepts batch cardinality only; functional restore remains pending.

### Internal attested output-chain restore — accepted offline

- Extend the internal confirmed-output boundary beyond the first response, selecting
  only the current request's attestation. Earlier retries and nonexecuted siblings
  remain immutable history; existing counters, authority and admission apply.
- No historical revalidation/repricing, new format or migration. Unattested textual
  chains, tool batches, uncertainty and multi-step compositions remain excluded.
- Confirmed later success/retry attestations can resume after repeated interruptions.
  Retry counters include historical call-less retries; repeated call IDs are scoped
  to their requests. Only the current descriptor is compared with host configuration.
  Success stays data-only; retry prepares host configuration after claim and admits
  a new request under current and original authority. ACK retries remain Store-only;
  a current outcome without attestation still cannot execute.
- The runtime delta is confined to CompositionRestore. Existing validation, consumers,
  formats and bounds remain in use, with no artificial response-count limit. The
  owner matrix passes134 cases, including fresh VMs, CAS, crashes, mixed history,
   corruption and exact retention boundaries. Independent review accepts this bounded
   slice; general R6 acceptance remains pending. Evidence is in the R6 implementation document.

### Internal confirmed output-retry consumption — accepted offline

- Bounded first-response retry recovery consumes attested parts without
  revalidating historical arguments. Unlike success-only consumption, future
  requests require host schema reflection after claim and current admission.
- Executable output configuration is prepared once per winning attempt and compared
  against the exact persisted descriptor/fingerprint. Host refs and typed/tool profile
  precede claim; Model bindings and validate_resume remain enforced. JSON cannot
  choose a module, and historical arguments are never revalidated.
- Exhaustion diagnostics use persisted Retry.content, not reconstructed Ecto
  errors. Consumption belongs to the existing next-request intent; ACK retries
  remain data-only. Later interrupted response boundaries were outside this first
  accepted slice; the attested-chain extension is recorded above.
- Failure protection preserves unconsumed evidence and is removed after appending
  attested parts, allowing normal failure handling of future responses. The live
  loop can continue normally; completed output and existing tokens remain data-only.
- No new format/token, migration, publication or general R6 acceptance is implied.
  Independent review accepts only the bounded first-response retry slice.

### Internal confirmed output-success consumption — accepted offline

- Frame7 first-response output-tool success can close from its single portable
  attestation using the existing CAS, Scope and Writer. Both preparation paths
  avoid Ecto/schema reflection; exact attested returns are appended once, including
  nonexecuted siblings, without a new output resolution or Model request.
- Restored output is JSON-normalized data, not an Ecto struct; live output is
  unchanged. Versioned host references and typed/tool profile are checked before
  claim. Unversioned host code changes are not detectable; persisted descriptors
  never select modules or authorize new validation. No public bypass or new format.
- Attested omission rejects before claim. Terminal-copy omission retains existing
  retention errors. A too-small history limit preserves confirmed history in the
  error instead of fabricating conflicting returns. No migration, retry/raw/general
   resume, A→B or SQL/live qualification is announced. Independent review accepts
   only this bounded offline slice, not R6 as a whole.

### Internal first confirmed text restore — accepted offline

- Narrow Frame7 text/tool response boundary using the existing claim, loop and
  Writer, without another Model request or historical repricing. Typed/native,
  retries, tools and output attestations remain unsupported. No new format or
  migration. Fresh-VM JSON recovery, CAS losers, persistence-only ACK retries,
  historical pricing/quality and exact retention boundaries are covered offline;
  independent review accepts this bounded slice. Admission limits do not retroactively
  debit historical effects; closing consumes no new request. Logical time, active
  reservation and retention still apply. Reconstruction codecs/binding and winner
  registration are allowed; this is not a promise of zero callbacks globally.

### Internal composition input0 restore — accepted offline

- Independent review accepts only the input-confirmed/request0 boundary with no
  prior operations, plus completed data-only reads. It does not accept general
  restore, response/raw/pending output boundaries, sequences, or SQL/live operation.

- Fresh review found that restoring a leaf replaced its current singular
  `permission_floor` with persisted Frame3 permissions. Restore now adds the
  persisted floor to the conjunction, preserving the current singular/plural
  floors and policy order. Integrated root/leaf deny/ask regressions cover both
  current restrictions and restrictive originals. No format or scope expansion.

- Frame7 persists original effective root/leaf authority, intersected with current
  host restrictions on restore. Legacy Frame4–6 remain readable but cannot execute
  without authority; no inferred migration. Record2, leaf Frame3 and Scope2 remain.
- Internal `resume_composition_step/3` supports only confirmed input/request step0
  without operations, using a fresh CAS claim before codecs and the existing loop.
  Completed results are portable data-only; omitted output remains an explicit error.
  Other boundaries reject before callbacks. This is not general composition resume,
  sequences, delegated approval, or independent acceptance of R6.

### Internal single-step composition persistence (partial)

- Frame6 introduces versioned structural output-resolution attestations, without
  changing leaf Frame3 or silently extending Frame5. Typed output and its siblings
  are distinguished from function dispatch using the request's bound output
  descriptor; call-bound Retry parts require provenance too. Existing valid
  Frame5 records without output remain readable, with no fabricated migration.
- Capacity projections validate a coherent current/command pair for concurrent
  tools: sibling outcomes accompany synthetic confirmations, while the target
  remains running until the projected command. Live effects are never confirmed
  by capacity simulation. Output-tool descriptors are bounded at65536 JSON bytes
  before Model admission; native/text output does not acquire this bound. Terminal
  omission of a duplicated result is tied to the retained portable attestation.
  The integrated single-step scope is independently accepted offline. Frame6
  children remain included in receipt/cleanup capacity reservations; exact limits
  and one-over rejection are covered. This does not accept executable restore,
  sequences, SQL/live compatibility, or R6 as a whole.

- Frame5 now verifies historical ToolReturns and intermediate outcomes against
  their node/request/call journal evidence in both directions, including hashes,
  status and tool binding. Forged/mutated returns reject at CAS and decode;
  legitimate pre-dispatch errors and retained omission markers remain readable.
- Failed pre-write step capture/capacity checks discard only the exact empty Scope
  adhesion. Pending or confirmed input and nodes with operations are never removed.
  No ledger rollback, format migration or public composition run/resume is added.

- An internal ExAgent seam executes one real leaf under the existing structural
  Writer/Scope: `step_input` confirms its portable input and explicit step link
  before Model IO; `step_output` confirms output and terminal cursor afterward.
  No synthetic parent tool/request, second Store, or alternate agent loop.
- Frame5 explicitly carries step links and the existing Frame3/ServerSnapshot leaf.
  Empty-only Frame4 and legacy agent formats remain readable and unchanged.
  Record2 and the identity-only root snapshot keep their formats. Root authority,
  admission, active budget, accounting, CAS and checkpoint retries remain shared.
- Data-only restored progress distinguishes input-confirmed/running/completed;
  ACK retries do not rerun mappings or leaves. This is **not executable resume**
  from bytes: persisting/restoring the root authority floor remains necessary.
  No public Composition.run/resume, A→B sequencer, delegated approval, or complete
  composition C7 is announced. The following sections retain earlier milestones.

### Host composition definitions — execution still pending

- Internal Writer opening now persists and claims an **empty structural root** via
  the existing Checkpoint/Transition/Store CAS and receipts. Record2/execution2
  explicitly mark composition; Frame4 accepts only sequence/cursor `empty`, trusted
  definition binding, bounded portable input and an empty single-root Scope2.
  Composition snapshot1 has identity/binding/revision0, no Model or root history.
  Legacy Record1/Frame1–3 retain their formats; Server/Session snapshot readers and
  agent restore reject composition rather than inventing a model. No migration
  or public Composition.run/resume is introduced.
- Root owner/lease/fence, administrative recover/cancel/expire/delete and data-only
  persistence retries use existing machinery. Model/tool effects, step links,
  outputs, approvals, checkpoints and successful completion are rejected in this
  empty format. This is not A→B, executable composition, or complete composition C7.

- Internal structural ExecutionScope roots now share existing leaf admission and
  accounting without a fictitious root Model or effect. Root-owned requests,
  tools/retries and usage contributions reject; JSON ledger restore preserves
  historical leaf prices and rejects root-owned operations in a structural host.
  Scope2 and legacy agent readers/writers remain unchanged. Model-less root pricing
  accepts nil or a model-aware binary estimator, not a model-specific unary one.
  This is a tested runtime primitive, not durable Composition.run/resume: step
  links and persisted input/output sequencing remain unimplemented.

- Experimental `Coordination.Composition.new/1`, `binding/1` and
  `validate_binding/2` now validate trusted sequence definitions without executing
  model/codec/mapping callbacks. Portable composition_definition_version1 binds
  ordered step IDs, versioned definition/policy/model/output references and mapping
  versions with canonical SHA256; it never serializes live agents/functions/deps.
- Bindings reject malformed/future data and changed host identities, including
  rehashed invalid structures. Limits:255 steps,512 UTF-8 bytes per reference
  component,65536 JSON bytes for the entire binding including fingerprint.
  Hosts must bump declared versions when code changes; this is not introspection
  of callbacks or a substitute for runtime admission/model/tool bindings.

- ADR8.38 proposes a host sequence root without a fictitious Model/tool/request,
  sharing the existing continuation Writer/CAS/journal and ancestral Scope. First
  vertical is A→B with a paused delegate inside B; runtime is not implemented yet.
- Proposed future frames explicitly distinguish composition step links from
  legacy delegated agents; Record1/Frame1–3 readers must remain intact. Confirmed
  outputs/mapped inputs must survive restart without replay or double accounting.
  Mapping code stays trusted/versioned host configuration, never persisted code.
- No public run/resume stubs; legacy agent writers retain their existing formats.
  API, migration and acceptance gates are in `docs/development/r6-implementation.md`.
  Router/parallel, SQL A8, live qualification and independent review remain pending;
  Constructor, structural Scope and empty-root persistence are available, not
  durable composition execution.

### Incomplete public terminal error priority

- A real public finish other than stop/tool_calls now determines the primary
  `incomplete_response` error even if tool argument translation also fails. The
  existing complete translation is attempted once under all guards: retain its
  valid partial/qualified usage, or return partial_response:nil on failure.
  Successful finishes still reject malformed/lost arguments normally. No finish
  is inferred from invalid arguments; no new codec, omission marker or fabricated
  accounting-only response. Consumers must handle incomplete errors with nil partial.
- Stock TCP proves this independent error-priority issue. It does not qualify the
  Luna live length-stream red, whose original terminal was not observed and whose
  separate stock diagnostic returned tool_calls. See design8.37.

### Explicit none mode and static persisted Model binding — accepted offline scope

- ReqLLM instances add `reasoning_mode: :none` for the existing qualified Chat
  profile when current truthful capabilities explicitly support effort none and
  disabling reasoning. Nil preserves the existing route. None requires absent
  temperature and maps bounded ModelSettings.max_tokens1..4096 (default4096) to
  public max_completion_tokens while keeping on_unsupported:error and retries0.
  No model-ID special case, arbitrary provider options or reasoning continuation.
- None history writes continuation3 with explicit mode; default history keeps v1/v2.
  Changed mode/target, missing legacy evidence and exposed reasoning fail closed.
- Optional generic `Model.continuation_binding/1` adds a deterministic, nonsecret
  static configuration binding, normalized to JSON and limited to4096 encoded bytes.
  Missing callbacks/nil-mode ReqLLM return nil. Callback errors and overflow use
  normalized reasons without echoing configuration. Template and restored model
  must match, including first-request uncertainty before any response history.
- New captures write Frame3 and Abort2 with explicit model_binding. Legacy root1/
  tree2/abort1 read only with nil current binding; data-only persistence retries
  retain original commands and do not migrate or rerun callbacks. Existing J/JSON/
  tree reservation bounds include the binding. Update readers before enabling none;
  Snapshot4/Scope2/envelope1 remain. This opt-in guarantee does not reclassify old
  application codecs as defective. Design8.36 records rationale and migration.
- Independent review/coordinator accepts none/bindingb609 offline; the subsequent
  terminal-priority delta is separately accepted ondda4. Live Luna remains13/14
  with streaming length unqualified; GLM/DeepSeek have buffered-text-only controls.
  No whole-catalog or release acceptance follows. The recurring checkout-only
  qualification runner uses explicit opt-in, fresh bounded ledgers and private env;
  it preserves the real-length oracle and never enables paid default tests.

### Final argument admission on stock ReqLLM1.24

- Valid assembled arguments are now admitted despite retained initial-fragment
  `invalid_arguments`/`unparseable_arguments` diagnostics. Strict final JSON, the
  required envelope and host JSV/Ecto validation remain authoritative; diagnostics
  are preserved in portable metadata, history and persisted approval/resume.
- Any non-nil public `:error` or `"error"` metadata rejects as
  `invalid_tool_arguments`, including args_lost, missing fragments, unknown errors,
  false and empty strings. Both aliases are checked independently. This explicitly
  rejects even a schema-valid fallback map rather than relying on tuple metadata
  failing portability. Additional nonportable metadata still rejects normally.
- Migration: treat these flags as diagnostics, not a final execution verdict;
  handle the explicit argument error for loss. No codec, dependency or nominal
  version change. The single stock materialization, noop callbacks, repair=false,
  retries=0, identity/permission/terminal and C7/budget/cleanup guards remain.
  Design8.35 records the demonstrated public TCP red→green and alternatives;
  fresh review and live G2 qualification remain required for this delta.
- Prior C7 framework source8b3b plus separately identified SQL4b89 is now accepted
  offline by the coordinator after final independent review. TARba17 still has
  old SQL bytes and is not an accepted corrected distribution. Earlier pending
  review statements below describe their dated implementation checkpoints.

### Postgres delete acknowledgement correction — real SQL profile accepted

- Atomic `transition(delete)` now requires the expected physical key from
  `DELETE ... RETURNING key`. Zero affected rows return `{:error, :conflict}` and
  roll back instead of falsely acknowledging deletion with `record: nil`; original
  SQL errors are preserved. Prior absence remains `:not_found`, and legitimate
  receipt replay is unchanged. Callers must retain failed-persistence handling;
  no schema migration or RLS/trigger-policy change is required.
- Public scripted-Repo regression reproduced the false ACK before the fix;
  focused SQL/Store/cleanup/retention gates pass41/41 offline. Coordinator receipt
  `msg_8249d33f7914` reports exact real RLS and trigger probes red exit2→green exit0
  on Postgres4b89, plus primitives8/C7runtime3 green. Blocked rows remain with an
  error, while positive controls delete; full G3 report and independent acceptance
  remained pending at that receipt. Subsequent coordinator receipt
  `msg_12a78ba009d5` accepts G3's PostgreSQL17.11 READ COMMITTED profile and this fix;
  the identified report records21 cases plus VM/DB restart, network ACK loss and
  backup/restore. Independent C7 review remains blocked, without a final verdict.
- G2 diagnosed stock ReqLLM1.24 option validation rejecting integer temperature0.
  OpenRouter/streaming/structured-output examples, the run-agent snippet and the two
  real-provider test defaults now use `0.0`; no runtime coercion or live-provider
  acceptance is implied. Those paid tests were not executed by this fix owner.

### R5 persisted approval — owner-verified offline, independent acceptance pending

- Owner gates now include a delegated tree across fresh VMs, Server/Session/queue/
  stream/native composition and exact token/JSON/receipt boundaries. The integrated
  suite passes921 tests with28 existing exclusions; fixed-graph package consumers
  pass minimum6/runtime106/extensible30/SQL opt-in12. These results do not certify
  real SQL/provider services, clean resolution or independent C7 acceptance.

- Model reconciliation now accepts host-confirmed effective response/portable state
  and validates the trusted target Model/output binding without replaying Model or
  hooks. Missing cost remains qualified unknown; confirmed accounting is not repriced.
- Explicit effect retry requires a revision-bound host authorization and acceptance
  of duplicate-effect risk. Original uncertainty remains visible; a new linked intent,
  claim and ACK are required. Keys reach context-taking tools and Model parameters;
  stock ReqLLM Chat delivers the HTTP header in buffered/stream tests, without any
  provider-deduplication guarantee. Current budgets/expiry and original constraints
  still apply, and new attempts are counted separately from historical reservations.
- Retry links bind to their authorization receipts. Results/query/terminal events
  expose historical risk; start/prune retain that evidence until a separate explicit
  host acknowledgement permits future deletion. Acknowledgement is not reconciliation.
- Tree review correction: reverse journal/approval-to-node validation rejects an
  otherwise coherent pruned subtree before replay. Owner reproduced the independent
  probe and now passes it; independent acceptance remains blocked, not inferred.

- Initial integrated delegation tree (review pending): frame2/scope2 checkpoints
  retain child cursors, host references, per-ancestor accounting and parent/child
  result bindings in one row. Durable descriptors bypass the parent callable;
  confirmed children/siblings and raw/final hooks are not replayed on resume.
  `node_checkpoint` and `delegation_outcome` preserve the root quiescence guards
  rather than pretending delegation is an external running effect. Tool recovery
  targets the actual node, including colliding call IDs in different branches.
- New writers use frame2 even for root-only runs. The root1 reader remains covered
  by real paused bytes from the accepted writer; old readers must reject trees.
  Explicit child UTC deadlines survive human wait, but expired attempt leases do
  not become permanent child deadlines. Snapshot/message/accounting codecs are
  unchanged. Full C7 recovery, boundary gates and independent acceptance remain open.

- Bound Session participants cannot leave while their current agent row/evidence
  remains: `continuation_binding_retained` preserves the consumed identity and a
  restorable checkpoint. Detachment removes roster and binding together only after
  confirmed absence without pending/local error; leave never deletes Store data.
  Ordinary unbound leave is unchanged; deduplication after evidence deletion is
  outside the retained-evidence guarantee.

- Review follow-up: Session keeps a new local failure blocked even when the agent
  row still points to an older consumed terminal. Explicit `reconcile_turn/3`
  acknowledges a versioned, bounded diagnostic witness without running callbacks,
  advancing the turn or consuming a run again. Pending/uncertain/dirty or changed
  identities remain blocked; applications authenticate this local acknowledgement.
- Server abort follow-up under verification: linked/registered writer cleanup plus
  same-row `create_cancelled`/`fence_admission` barriers prevent a previously sent
  create/start from committing past a confirmed abort. Terminal abort frames are
  explicitly non-executable and preserve trusted portable model state; no effect
  outcome is invented. Missing ACK retains a data-only token and blocks draining.

- Atomic Server reset uses terminal-only `reset_snapshot` CAS, preserving execution
  evidence and lifetime instead of sending a legacy snapshot write to an envelope.
  Dirty reset retries persist only the exact command and block subsequent mutations;
  paused or uncertain executions cannot be erased by resetting the conversation.
- A terminal deny/cancel/expiry with an open tool batch requires explicit reset:
  Server health reports `reset_required`, retaining queued work until reset ACK.
  Restart derives the same guard from persisted history; no tool outcomes are
  fabricated to make that history executable. Queues remain volatile.
- Partial Session continuation integration (under verification): opt-in trusted bindings,
  `continuation/2` and `complete_turn/4`, exact versioned reference, consumed identity
  by lifetime/run and pre/post-callback authority checks. Paused/error results do
  not advance turns or replace shared state; ordinary unbound maps remain generic.
  Session rows require reconciliation with agent rows, not a cross-row transaction.
  Opt-in Session snapshots write v3; unbound writers remain v2 with v1/v2 readers.
  Missing/downcast guard data and changed bindings fail closed. Control metadata is
  finite:64 bindings,4KiB references,8KiB entries and one consumed identity per binding.

- Approved tree direction (implementation pending): internal frame2/scope2 bind
  node ancestry, operation identity and already-priced per-ancestor Usage; old
  root-only readers must reject trees. The accepted root1 reader remains for
  existing validated root checkpoints, without changing message/snapshot codecs.
  Trusted delegation descriptors rebuild configuration instead of replaying the
  parent callable. Server/Session and explicit uncertainty recovery remain required
  integrated gates; this design does not enable durable children by itself.

- Root-review corrections: approval binding uses canonical digest equality (1 and
  1.0 differ); current budgets revalidate historical reservations without a second
  debit. Restored cursors/outcomes must agree with history and confirmed journal
  evidence. Native fingerprints contain portable schema/config, and native recovery
  rebuilds its validator before consuming the already-confirmed response.
- Data-only `resolve_call` records pre-dispatch rejections; `finalize_call` preserves
  the raw effect confirmation while atomically fixing the post-hook result/frame.
  Explicit raw/final phases, immutable raw hash/status/intent, fresh owner/fence and
  exact-receipt replay prevent forged or repeatedly transformed results. Runtime
  reservations include both confirmations and bounded hashes. Unaccepted earlier
  prototype frames lacking coherent evidence fail closed rather than replay.

- The root vertical now has opt-in run/resume/resume_stream, qualified ledger
  restore, bounded data-only dirty retry, and host tool-effect reconciliation.
  Model codecs are explicitly supplied by the application. The optional Model
  `validate_resume/4` callback is required only for C7 and must perform no IO;
  ReqLLM reuses its existing adapter preflight before invoking the backend.
  Root support is under verification; durable delegation/Server/Session and the
  complete C7 acceptance gates are still pending.

- Design8.34 and the approved R5 implementation proposal extend the existing loop
  and result contract, using the single atomic R4 row. The first unit adds pending/
  denied transitions and payload-bound, host-authorized administrative decisions;
  it does not yet implement runtime pause/resume.
- Repeated exact operations use receipts; opposite decisions, changed actor/payload
  and stale revisions conflict. Deny terminates the pending execution without
  rolling back confirmed siblings. UTC expiry keeps running during human wait.
- Planned runtime migration: discriminate result status before consuming output;
  paused is not final output. Trusted templates/model codecs and actor authorization
  are application responsibilities; no serialized modules, credentials or closures.
  Owner fencing cannot make an arbitrary external API exactly-once. Scope/active
  budgets and crash uncertainty must survive restore before C7 can be accepted.
- C7 adds its own finite checkpoint payload budget J (default/max8MiB, measured on
  the complete data-only retry token in uncompressed Erlang external term bytes).
  Tokens are included in public data measurements: durable bound2H+P+J+64KiB;
  ordinary bound2H+P+64KiB remains unchanged. JSON record/cleanup limits apply
  separately. Retry receives Store configuration separately and performs only the
  captured CAS command. Oversized confirmed outcomes require explicit checkpoint
  omission, not loss of effect status or automatic replay. Verification is ongoing.

### R4 atomic data primitives — integrated and owner-verified offline, review pending

- Design8.33 adds optional Store capabilities/load_record/transition/scan_records,
  a closed JSON reducer and persistence-only dirty CAS retry seam. Trusted
  Store.Scope/RuntimeIdentity and existing snapshot codecs are reused, preserving
  Snapshot4/omitted-v1/Usage marker/accounting1/continuation2/envelope1. No runtime
  pause/approve/resume or C7 acceptance is introduced.
- One physical row contains a legacy snapshot or an atomic record. ETS owner
  serialization is ephemeral; Postgres row transactions/unique inserts have offline
  protocol tests, with real G3 still open. Legacy load/save/delete reject envelopes;
  list omits them so an unintegrated Server cannot execute their embedded snapshot.
- Lifetime IDs, actor/payload-bound operation receipts, CAS, owner/attempt/fence,
  leases and effect intent/outcomes preserve uncertainty. Lost ACK retries only
  persistence; old receipts never authorize new effects. Start preserves counters.
- Encoded JSON is bounded to8MiB, effects256, receipts1024. Corrected cleanup
  reservation charges actual execution IDs and worst-case escaped actor/operation
  IDs plus minimal state/outcome and counter growth; claimed records retain recovery
  and close slots even with no pending effect. No eviction, truncation or replay.
- UTC milliseconds validate0..9223372036854775807 inclusive; counters remain exact.
  Near-cap experimental backups may fail stricter admission: validate and remediate
  explicitly with writers stopped, without coercion/fallback. Current guides replace
  the obsolete fixed4224 reservation; historical failure evidence is preserved.
- Bounded scan/prune rejects active/uncertain deletion and reports errors. Hosts own
  quotas, authorization and quiescence; deduplication is limited to retained evidence.
- SQL identifiers are validated/quoted bare names; configure trusted Repo search_path
  rather than schema-qualified/interpolated names. App-owned DDL ships at
  `docs/guides/continuation-schema.sql`; startup executes no DDL.
- Reviewed isolated R4 sourceb3498467 is integrated only by its exclusive delta onto
  accepted R3.4 source05a02459. New integrated evidence and remaining review gates:
  `docs/archive/2026-09-26-r4-integration.md`. No SQLlive/G3 or clean-resolution G5.
- Forced compile80, focal121 and new public seam3/3, full offline803/0/28 seed37556,
  format, snippets9/9 and ExDoc pass. No new runtime correction was needed at this
  seam; all eight R4 runtime files retain reviewed bytes, R3.4 runtime is preserved.

### R3.4 postdecode retention — accepted offline after independent revalidation

- Review fixes under the approved design8.32 contract: bound monitor crash reasons
  before RunStream/Server publication and estimator failures before ledger storage
  or duplicate replies. Keep confirmed internal pending_response across hook
  transforms, and encode omitted ToolReturn nil as JSON null through snapshot4.
  Small errors, valid response transforms, accounting and legacy codecs retain
  their semantics; no replay, repricing or additional migration/version is added.
  Six independent probes now pass (previously five failed);12 permanent regressions,
  forced compile74, focal146 and offline755/0/28 seed37556 pass locally.
  Independent task_d3420f865920 closes all four P2 findings on source05a02459 /
  TAR8775e665: forced compile74, unchanged probes6/6 and focal85/85 pass.
- Design8.32 was written before code and approved for implementation. Agent/run
  defaults now bound complete Response/ToolReturn payloads to1MiB and canonical
  history to8MiB, configurable1..64MiB in uncompressed Erlang external term bytes.
  Server applies its own history bound as well. These are not RAM/token/bill limits.
- Reserve deterministic aggregate result slots before tool admission; oversized
  post-effect returns retain confirmed status/IDs with an explicit version1
  `payload_omitted` marker and terminal `retention_limit_exceeded`. No automatic
  retry, next model request or silent truncation. After-hooks are checked again;
  confirmed siblings survive oversized results and timeout.
- Usage records are bounded to4KiB, including cumulative request updates. Omitted
  details/dimensions are marked; retained source/quality/availability and host
  counters remain honest, unavailable values are never invented observed zeros.
  Errors omit oversized original causes. Results/events expose serialized data
  measurements; measured public-data bound is2H+P+64KiB, not total RAM≤H.
- Server bridges now wait for correlated consumption ACKs, preserving bounded
  progress under slow/suspended consumers. Completion/abort tests use a receipt
  barrier before terminal publication; a suspended owner intentionally blocks its
  worker rather than allowing unconsumed snapshots to accumulate.
- Major migration: Server snapshot4 reads1/2/3; old readers reject4. Omitted
  message nodes use `tool_return_omitted_v1`/`response_omitted_v1`, so older JSON
  readers reject rather than discard the marker. Accounting1/continuation2 and
  native-output guards remain. Omitted history is diagnostic: model dispatch and
  ReqLLM projection reject it before IO; recover data explicitly or start a new
  conversation without replaying effects. Keep the diagnostic snapshot.
- Canonical history already confirmed cannot be discarded by hooks/compaction
  to evade H; use request_messages for projection. If a new input cannot fit,
  previously retained history is preserved. Externalize large payloads as refs
  or configure finite bounds; content:nil with marker differs from a real nil.
- Forced compile74, focal139, offline suite743/0/28 seed37556, formatting/ExDoc
  and snippets9/9 pass. Slow-consumer smoke has24 closures; the three-step case
  retains22805/24576 history bytes with3 requests/2 effects and3 stream closures.
- R3 accepted offline by gate_1a7cfef26f1f; artifact/consumer evidence and rojos in
  `docs/archive/2026-09-26-r3-retention.md`. C7/live gates remain open.

### R3 runtime namespaces — partial unit accepted offline

- Forced compile73, focal122 and offline suite718/0/28 seed37556 pass; formatting
  and nine executable documentation probes pass. Runtime smoke saturates16
  independent namespaces with48 correlated terminals and16 queue rejections.
  Fresh review task_529ac64dfe7e accepted this partial unit with no concrete P1/P2;
  gate_115377365ca5, TAR29e35296/source643ade77. New retention bytes need a new review.
- R3.4 current-run output retention remains explicitly open: a65536-byte tool
  result produces68792-byte canonical history despite a1024-byte next-admission
  limit, with one confirmed effect. The next unit must define an explicit
  postdecode omission/error contract preserving effects; no silent truncation,
  replay, core outcome change or full R3 acceptance is claimed here.

- Server payload admission (design8.31): finite `max_input_bytes` (1MiB),
  `max_pending_bytes` and `max_history_bytes` (8MiB each), configurable1..64MiB.
  These measure uncompressed Erlang external term size, including deps/callback
  representation, not JSON or live RAM. Oversized input/history fails explicitly;
  queued bytes saturate with queue_full and are released on dequeue. Already
  admitted work rechecks history before execution. Current-run output retention
  is a separate open R3.4 requirement; canonical history is not silently truncated.

- Design8.30 defines trusted application `namespace` for Server/Session, event
  correlation/topics and `Store.scoped/2` snapshot dispatch. Logical IDs remain
  local; persisted keys use a shared versioned injective codec, validated before
  restore. No implicit legacy fallback, CAS or durable continuation is introduced.
- Migration: nil retains legacy keys/topics, except IDs beginning with reserved
  `exagent.scope.v1:` must be explicitly renamed. Use two-argument Event topic
  helpers for scoped subscriptions and group by namespace plus logical ID.
  Moving legacy data to a namespace requires explicit validated export/import.

### R2.3 native output — accepted offline after independent revalidation

- Final review task_f955b8e8ea60/ctx_cd5ed6947704 closes P2 with no remaining
  concrete P1/P2 findings on TARf6b549f5/source7eb34210: compile71/focal32
  seed92624 and causal fixture contrast1/3→3/3. Coordinator17/17 and exact93/253
  identity pass; owner suite707/0/28 and fixed-graph consumer80/0/0 remain owner
  evidence. R2 accepted offline; no live G2, clean-resolution G5 or C7 acceptance.

- Fresh-review P2: prepare the effective native schema after before-model hooks
  and before request admission for every Model. Invalid schemas now fail with
  `{:invalid_output_schema, errors}`; malformed native output configuration or a
  nonempty output-tool inventory fails with `:invalid_output_configuration`.
  Neither consumes a new request nor retries model data; prior progress remains.
  Fix hook-selected schemas/inventories rather than relying on output retries.
  Ecto final authority and corrective retries for invalid model data remain.
- Separately authorized test-only fix: the local OTLP receiver acknowledges
  handler registration before allowing HTTP processing, preventing late links to
  already terminated handlers. Suspended-owner, cleanup and failure-propagation
  controls retain the causal red/green evidence; no observability runtime change.
- Design8.29 specifies explicit `output_mode: :native` with an Ecto output module,
  keeping tool mode as the default. Native schema is separate from output tools;
  local schema validation and the actual Ecto changeset remain authoritative.
- Stock ReqLLM1.24 native output is qualified only through an explicit
  `output_profile: :chat_json_schema_v1` alongside the existing Chat-tools profile,
  with exact reference-free schema and strict:false. No optional-to-required
  rewriting, defaults insertion, repair or automatic tool fallback.
- Native public stream object content becomes canonical JSON text history; this
  preserves semantic data, not original JSON bytes. Corrective retries use the
  existing host budget/accounting. Stock Chat1.24 can discard refusal beside valid
  JSON; such content can still produce locally valid output. Publicly exposed
  refusals reject; no total wire-refusal detection is promised. Integration tests
  cover function tools with one effect and counted retries; final review is accepted above.
- Twelve new tests cover stock projection and real TCP integration; compile71,
  suite699/0/28 seed37556, formatting, snippets8/8 and fixed-graph TAR consumer75/0/0
  pass. No new clean dependency resolution, live qualification, C7 or publication.

### R2 base — accepted offline after independent review

- Design8.28 classifies the small public extension surface and designs a common
  paused result for sync/stream/Server, with separate logical run/attempt/request/
  approval identities, confirmed persistence and no replay of completed effects.
  This is an ADR for R4/R5, not an executable paused feature or C7 acceptance.
  Existing versioned codecs and Store/PubSub/policy contracts are reused.
- Design8.27 records reproduced custom/Test identity substitution, execution of
  request-omitted tools, and undeclared capability promises before changing them.
  In v2, before-tool hooks may change validated arguments, not call ID/name/kind/
  metadata; select tools before the model request or use an explicit dispatcher
  tool instead of renaming an admitted call.
- ModelProfile defaults extra tools/JSON support to false (not negotiated).
  A custom Model that implements tools must explicitly declare supports_tools:true;
  basic text remains usable without profile/1, and native JSON is not implied by
  Ecto-tool support. Request-selected tools, rather than the wider definition
  inventory, are the executable set. No version bump or native-output acceptance.
- Before-tool hooks now receive the same call identity/retry fields as the
  callable. Their exceptions return a not_executed outcome and tool_hook_failed;
  uncertain callable IO still reports unknown, and after-hook failures preserve
  confirmed effects. No automatic retry of uncertain IO is introduced.
- Executable request-selected tools require a callable of arity2 with takes_ctx:true
  or arity1 with false before model IO; fix mismatched declarations rather than
  discovering BadArityError after an admitted request. Schema-only Tool.prepare
  and internal output tools remain usable without a callable.
- Seven new public regressions preserve red/green evidence; root compile71 and
  suite687/0/28 seed37556, snippets8/8 and a fresh fixed-graph TAR consumer63/0/0
  pass. The consumer implements its own Model/tool using public APIs and checks
  unsupported preIO admission plus effect preservation on a later model error.
  Fresh review task_28d681ef6334 accepts TAR482e26a3/source1eefe618 without concrete
  P1/P2 findings: compile71, focal54 and probes6 pass; coordinator focal38 passes.
  This review does not cover later bytes. R2.3 remains separate; no full
  R2/C7/live-provider acceptance or publication.

### R1.8 single backend — minimum profile accepted offline

- Design8.26 selects stock model resolution plus explicit per-instance options,
  preserving custom Model/Test and qualified guards; no automatic Chat/tool inference.
- Major migration retires four provider wrappers and five duplicated wire/stream
  modules after concrete callers and preserved guarantees move to ReqLLM. Strings
  resolve stock identity only: explicit auth and profile options are required.
  OpenCode Go/Zen needs explicit endpoints; stock `zai:` retains ZAI identity rather
  than the former Anthropic alias. Legacy Anthropic gateway users must specify it.
- Anthropic auth_token uses public stock Bearer options; real loopback gates prove
  precedence, no extra API key/subscription headers and sanitized errors/history.
  No new qualified tool/stream families, wire fallback, version bump or live acceptance.
- Remove88 legacy helper/wrapper tests, add13 public resolution/auth/framing/loss and
  custom reported-usage tests; preserve R1.4/5/7 and migrate Ecto/OTel/sentinels.
  Offline suite680/0/28 seed37556 passes; removal rationale in the retirement record,
  not numerical parity or certification of upstream internals. Fresh review accepted
  TAR6a2eb6aa with no remaining concrete P1/P2 findings in this offline scope.
  September26 documentation closure corrects remaining auth/profile examples and
  local skills; functional library AST and tests/config/dependencies are unchanged.
- R1.8 fresh review exposed an overclaim about malformed wire siblings: stock1.24
  can discard id-only/null/name-only entries without a public signal. Explicitly
  document semantic exposed-call validation, not wire-batch fidelity; preserve a
  TCP characterization with positive, visible-invalid batch and denied-call controls.
  A lost sibling does not authorize effects, but cannot force rejection of the
  surviving valid authorized call. Host counts are not counts of discarded wire entries.

### R1.3 / R1.6 / R1.7 minimum qualified composition — accepted offline

- Add destination-binding and effective internal tool-choice oracles, plus real
  stock ReqLLM TCP composition covering delegation, Ecto corrective retry, Server
  streaming, Session/ETS checkpoint failure/retry/restore and normalized OTel.
  Ancestor denial produces zero effects; restored history/checkpoint retry does
  not replay model/tools or pricing. Root suite755/0/28; final fresh review4/4 and
  TARd2bfe978 identity accepted, documentary follow-up closed.
- Reuse accepted profile/codec/settings/stream/accounting behavior without runtime
  or API changes. R1.8 inventory is preparatory; legacy/default backend remain for
  that separate unit. No C7 durable, native output or live-provider acceptance.

### R1.5 qualified accounting — accepted offline after final fresh review

- Decision8.25: Usage.accounting v1 separates source/quality/availability and
  estimated cents from additive details; stock public metrics are normalized,
  including zero, with unknown provider presence. Owner suite751/0/28 is offline
   evidence; final fresh review173/173 accepted the frozen TAR3c7867ad. External
   acceptance remains separate.
- Strict metric limits require sufficient host-reported data; stock normalized
  metrics cannot satisfy them. Explicit estimated mode requires an effective
  finite request_limit and checks available subtotals retrospectively.
- Major migration: Server snapshot3 with bounded legacy unknown readers,
  qualified results/events/OTel, and no re-pricing restored history; continuation2
  and envelope1 stay unchanged. R1.4 fresh review accepts only partial offline
  chat_tools_v1, not R1.5 or R1 complete.
- Fresh-review fixes preserve per-dimension availability for input-only strict
  limits, upstream cost-only reports and prior cost subtotals after terminal nil.
  Aggregates canonicalize existing cache/reasoning atom/string aliases once and
  sum only known token details; arbitrary numeric metadata (version/price) stays
  per-operation/history and is omitted from multi-contribution totals. This replaces
  the previous indiscriminate numeric merge; custom additive details need explicit
  consumer aggregation. Unknown/non-USD component pricing is unavailable.

### R1.4 qualified streaming — partial offline accepted after fresh review

- Enable lazy ReqLLM `Model.request_stream`, `stream_text: true` and `run_stream`
  only for explicit `chat_tools_v1`, using one public process_stream view and the
  buffered Envelope/history/response boundary. Tools execute only after complete
  validated response; provisional deltas, truncation, cancellation and invalid
  arguments never authorize effects. Usage remains unknown pending R1.5.
- Add host producer/guardian ownership, registration handshake, explicit public
  close and completion timestamps. Preserve native trace context, exact host
  request admission and zero upstream retries; test owner death before/during
  registration, halt/exception, deadline and queued completion through real TCP.
  Shutdown allows100ms grace then kill/reap, including a producer that traps exits.
- Define postdecode serialized chunk budgets: 64KiB/chunk, 1MiB summed and4096
  chunks. One unacknowledged delta; upstream materialization/queues still retain
  O(response) data. No hard RAM/predecode guarantee, and input/canonical history
  are separate. Default max_tokens4096, explicit1..4096; stream total_timeout nil
  means60000ms, explicit1..300000ms, unlike buffered's inherited default.
  Unsupported values and buffered-only HTTP adapter injection reject before IO.
- Bound the shared public RunStream progress bridge with correlated ACKs after a
  real203-snapshot backlog reproduction, and link its worker to its guardian so
  guardian death cannot strand the worker. Progress timing now applies backpressure;
  event data/order and terminal semantics remain compatible. Test/custom and ReqLLM
  lifecycle regressions cover the common change; see design8.24 and migration.
  Propagate reserved cancellation through progress and stop sending snapshots once
  cancelled, preserving custom stream finalizers instead of waiting for a closing
  guardian's ACK. Fresh review findings were reproduced and regression-tested.
- Record fresh R1.2 review `task_16e800274a86`: acceptable buffered partial offline,
  P2 deadline fixed/revalidated, no remaining concrete P1/P2 in that review. Its
  TAR51f36adc and715/0/28 evidence do not certify this new stream candidate.

### R1.2 mandatory envelope — buffered partial accepted offline

- Add explicit ReqLLM `tool_profile: :chat_tools_v1` qualification: OpenAI Chat
  wire metadata required, tools enabled, reasoning disabled, strict tools and
  extra provider options rejected. Preserve the general guard outside this profile.
- Validate required single-field `arguments` envelope and logical schema using
  existing Tool/JSV before execution; revalidate effective hook arguments and bind
  call ID/name/codec metadata. Upstream callbacks remain inert, repair and retries
  disabled, strict false preserves optional fields and inert defaults.
- Limit schema projection to a documented reference-free subset, rejecting roots,
  refs/$defs/identifiers/dialects or keywords not represented before IO. Ecto-tool
  output uses the same envelope; native output remains a separate unsupported mode.
- Version continuation2 / `exagent.arguments/1` logical calls; JSON and snapshots
  preserve markers and wire wraps once. Reject pre-envelope/invalid call history
  rather than guessing migration; custom/Test/legacy message formats stay intact.
  No ExAgent streaming, usage metric integration, C7 or live-provider acceptance.
- Own all buffered ReqLLM calls with a host guardian/linked worker and startup
  handshake. A real partial-HTTP owner-kill gate exposed stock total-timeout
  nolink work surviving its caller; apply the same instance/inherited application
  deadline in the host while disabling upstream's internal total timer. Preserve
  receive timeout, trace context and sanitized errors; no arbitrary external
  callback-descendant cleanup or effect rollback is promised.
- Fresh review exposed a queued-result deadline race: reject worker completion
  at/after the absolute deadline even if the guardian handles its timer late.
  Preserve on-time completion delivered later, with explicit monotonic timestamps
  and no real-time scheduling promise; regression checks zero/one tool effects.

### 2026-09-22 design replan — official stock ReqLLM, pending implementation

- Adopt design8.22: own runtime/minimal Model over an official ReqLLM release,
  without fork, vendoring, patch, monkeypatch, private wire parser or
  third-party agent runtime.
  Durable source/version evidence is in framework-direction§9; prior comparison
  and test counts remain dated evidence, not fresh acceptance.
- First R1.2 gate: mandatory generic `{arguments: object}` envelope, still an
  unproved hypothesis. Validate envelope and logical schema locally, then effective
  arguments after hooks before authority/effects; keep upstream callbacks inert.
  Promise validated semantic objects, not unavailable raw bytes. Never repair
  explicit invalidity/truncation into valid tool calls. Test schema root/refs/$defs,
  strict/defaults/history/codec/Ecto and zero-effect negatives before lifting guards.
- Major migration must version wire/history/codec and handle old data explicitly:
  never make invalid historical calls valid by wrapping them or fall back to old
  wire. Reject unrepresentable schemas before IO; no preventive general rewriter.
- Separate exact host requests/attempts/tools and atomic admission from normalized
  or reported provider metrics and estimated costs, carrying quality/provenance and
  availability. Normalized zero is not observed zero; no zero-to-unknown heuristic,
  invoices or double counting. Ordinary execution with host limits need not stop
  solely for missing accounting; strict limits depending on missing data explicitly
  reject rather than silently become best-effort. Migrate Usage/limits/snapshots/OTel
  with units and cache semantics preserved.
- Streaming target is one lazy host view with valid terminal before effects,
  deadlines/concurrency and bounded measured host postdecode retention/chunks/bytes,
  plus cleanup on halt/error/owner death. No upstream hard-RAM-predecode guarantee;
  process_stream callbacks/final Response is the preferred candidate, not an
  obligation if public events passes better gates. No duplicate transport/SSE.
- Qualify a minimal non-reasoning/non-provider-native Chat-compatible profile with
  tools/Ecto/stream on exact model/endpoint/config; other families are capabilities
  per tested combination, not required by catalogue membership. Lost metadata
  paths stay closed, without silent fallback; Anthropic3536ff94 is only a future
  official-release lead. Preserve G2 live and all external release gates.
- C7/R4/R5, exact-call approval, atomic claim, current authority, uncertain effects
  and no replay remain required. R1.8 removes duplicate transport/helpers in the
  major, not a permanent legacy backend. This entry changes design/docs only:
  guards, unknown/fail-closed runtime, version and dependencies remain as before;
  affected acceptance criteria are reopened, never green from replanning.

### R1.6 textual option precedence

- Add an optional positive `total_timeout` on ReqLLM model instances, using the
  demonstrated public upstream total-call budget. Nil preserves upstream defaults;
  receive and run deadlines remain distinct, errors expose `{:timeout, :total}`
  without credentials, and no arbitrary callback-effect rollback is promised.
- Require Req `~>0.7.4`: real loopback exposed that ReqLLM's Finch keyword options
  are incompatible with the earlier root lock's Req0.6.1. Update the verified
  transport dependency rather than adding a shim; retain other locks where possible.
- Honor the ReqLLM adapter's instance receive timeout when ModelSettings.timeout
  is nil; explicit request settings win, then the instance default, then60000ms.
  Keep receive inactivity distinct from total-call deadlines, without a new knob.
- Stop duplicating/reinserting definition instructions in the adapter. Canonical
  or hook-projected messages are authoritative; direct Model clients place System
  instructions in messages, as existing providers do. No fidelity guard is lifted.

### Review safeguards and R1.4 streaming gate

- Temporarily disable all tools/Ecto tool output on the ReqLLM adapter before IO:
  stock buffered decoding erases the distinction between non-object JSON arguments
  and valid empty objects. Reject unsolicited calls and call-bearing history too;
  custom Model/Test/legacy contracts remain available and unchanged.
- Reject affected Anthropic thinking/response-continuation before IO because stock
  discards redacted thinking blocks. Derive thinking capability from the resolved
  model and accepted provider path instead of returning true unconditionally.
- Characterize stock streaming via finite real loopback: cleanup and one-view
  terminals are observable, but public predecode byte budgets are absent. Keep
  streaming explicitly unsupported; these guards do not repair upstream or close R1.
- Stabilize the ownership-test readiness barrier only after a diagnostic retained
  the 100ms failure and measured the worker message at155ms with no queued work;
  cancellation/guardian DOWN assertions keep their original thresholds.

### R1.2 / R1.3 — buffered Model adapter and portable continuation

- Add `ExAgent.Models.ReqLLM`: catalogue/explicit specs, instance auth/gateways,
  text/tools/Ecto tool output through the ExAgent loop. One buffered operation,
  public `max_retries: 0`, reserved options rejected, incomplete responses never
  execute tools; streaming remains explicitly unsupported pending R1.4.
- Add portable per-part metadata and versioned Response continuation data, preserving
  reasoning signatures/IDs across JSON and snapshots. Bind continuation to resolved
  provider/model/endpoint; no persisted ReqLLM structs or credentials. Existing
  messages without these fields still load. See design8.17 and migration.
- Temporary stock limitations: usage remains unknown pending R1.5, and Google/Vertex
  tools (including tool output) reject before IO because buffered tool signatures
  are lost upstream. R1.3 remains partial; this is not a reduction of v2 scope.

### R1.1 follow-up — HTTP framing and offline startup

- Require Mint1.10.1+ within1.x and update only Mint in the root lock, closing
  CVE-2026-82672's malformed HTTP/1 chunk-size suffix boundary. Add actual
  loopback transport negative and positive controls; consumer graph checks the floor.
- Disable ReqLLM dotenv loading before startup in remaining direct-Elixir offline
  probe VMs; test config alone does not protect those entry points.

### R1.1 — ReqLLM dependency boundary

- Add `req_llm ~> 1.24.0` (resolved 1.24.0) and qualify its public one-interaction
  host boundary using synthetic transport; loop, tools, authority and persistence
  remain ExAgent responsibilities. The Model adapter is still pending R1.2–R1.8.
- Raise the Elixir requirement to `~> 1.18`: mandatory `llm_db >= 2026.9.3`
  requires it, independently of warnings or toolchain availability. Align current
  CI targets to 1.18/OTP28 and 1.20/OTP29; preserve historical 1.17 evidence.
  Hosts on 1.17 must upgrade before adopting this unreleased major.
- Document ReqLLM supervisor/Finch startup and default `.env` loading; tests and
  synthetic consumers explicitly disable dotenv loading. Hosts manage this setting
  before startup; no global host configuration is changed by ExAgent.
- Preserve existing decoder floors and optional SQL/SDK graphs. See design8.15
  and migration for rationale, alternatives, observable impact and gate scope.

### v2.0.0 roadmap — persisted approval included

- Prepare the executable R0–R9 plan, replacing H1–H6/H3.0 while archiving their
  dated scope and evidence. Start with full ReqLLM integration, then consolidate
  core/runtime, persistence, continuation, composition and optional integrations.
- By explicit user confirmation, include bounded persisted human approval (C7)
  in v2.0.0, superseding its earlier deferral. Atomic continuation claims, exact-call
  authorization and uncertain-effect recovery must be designed and verified before
  the feature is considered implemented; snapshots alone do not provide them.
- Define ten acceptance scenarios, six release gates and a prepared iterative-agent
  execution prompt. Qualify production support by tested profiles/combinations,
  with external acceptance distinct from offline tests and publication separately
  authorized. This is a documentation/planning change; nominal1.3.0, dependencies
  and runtime remain unchanged.

### Architecture direction — ReqLLM adoption planned

- Record the user's request to adopt ReqLLM and prioritize ExAgent as a reusable
  personal foundation for future Elixir applications, independent of current
  proof-of-concept consumers. Compare existing Elixir agent frameworks and recommend
  retaining a focused ExAgent runtime over ReqLLM's one-interaction boundary.
- Plan H3.0 for the common adapter, contract acceptance and removal of duplicated
  provider transport. Usage availability, streaming bounds, continuation metadata,
  retries and trace ownership require explicit integration decisions. This unit
  changes documentation only; ReqLLM is not yet a runtime dependency and no new
  provider or migration is accepted. See design 8.13 and the direction document.

### Release planning — six milestones

- Organize production readiness as H1–H6 with explicit dependencies, completion
  evidence and one tracking roadmap. Record the current integrated base7f25b33
  without treating historical test counts as a fresh candidate verification.
- Set the next major's scope around the general Hex library and representative
  consumers. By user decision, defer persisted human approval (C7) and adapt
  Dragonex/WhoamAI after the package contracts are settled; app migration no longer
  blocks this release plan. No runtime or version change is part of this unit.

### Testing audit — oracles, boundaries and CI

- Close the audit by user agreement and return to ExAgent development. Document
  testing ownership, proportionate verification and lower-priority tracking of
  dependency warnings; upstream internals are not a new ExAgent testing project.
  Keep the recorded strict failures intact and leave a dormant second-review note
  for the functionally complete package. This clarification changes documentation
  and prioritization, not CI flags or runtime behavior.
- Complete a source-level inventory of root tests, excluded integrations, support,
  package fixtures, examples and CI before test consolidation. Preserve meaningful
  distinctions between execution modes, runtime owners, codecs and optional SDK
  compilation. Track findings and verification in
  [the testing audit](archive/2026-v2-development/testing-audit.md).
- Preserve non-null Text/Thinking part IDs in the public message JSON codec, with
  legacy missing-ID reads unchanged and no new null keys. Previous roundtrip
  fixtures used nil IDs and missed this data loss. Snapshot version and the
  intentional omission of ToolReturn contributed usage remain unchanged; old
  serialized data cannot recover IDs that were not written. See design 8.10.
- Preserve missing provider usage dimensions as unknown instead of zero, including
  downstream completeness, cost and budget admission. Explicit zero usage remains
  valid. Correct OutputSchema's typed inclusion/exclusion and array/exact-length
  keywords, retain explicit false MCP schemas and forward valid atom-keyed prompts
  to delegated agents. These reproduced boundary defects and their migration are
  described in design 8.11; verification of the implementation is tracked in the
  testing audit rather than inferred from the earlier green baseline.
- Independent review caught boolean-named Ecto.Enum members and ordering/chaining
  of length constraints in the first reflection correction. The final mapping uses
  the Ecto field type and intersects bounds, including contradictory constraints;
  five regressions preserve the review's negative controls.
- Strengthen terminal acceptance, effective context/content, effect journals,
  runtime events/FIFO/stale guards, telemetry attribution and owner cleanup. Remove
  one fictitious OpenAI payload test only after independent mutation checks proved
  its existing Req substitutes; consolidate lifecycle support for twelve MCP mocks.
- Require manifests and meaningful data in C0/evals/load and six actual ExUnit
  contracts per TAR consumer. CI explicitly runs offline with warnings-as-errors
  and per-phase evidence; its finite driver is locally verified, not remotely run.
- Final local suites: **655 passed,28 excluded**, seed37556, on Elixir1.20/OTP29
  and1.17/OTP27. Four native TAR consumers pass **24/24 runtime contracts**, but
  all four retain a strict failure for Req0.6.1's Mix1.20 `xref.exclude` deprecation;
  exporter also retains nine gproc warnings. No dependency/floor/version changes,
  publication or external-provider/DB acceptance are implied.

### Documentation — organization and current state

- Group documentation under `docs/`, with a maintained index, current architecture,
  status, roadmap, verification guide and backend acceptance plan. Preserve dated
  research, execution logs and the completed night handoff in the archive.
- Update ExDoc navigation, package documentation paths and executable documentation
  checks. Root README and AGENTS remain the repository entry points. No runtime API,
  dependency version or release version changes are part of this reorganization.

Verification counts below belong to their dated consolidation milestones. For the
current accepted baseline and open gates, see [project status](status.md).

### Added — native OTLP local acceptance

- Test-only native exporter1.10.0, loopback receiver and official protobuf decoding
  verify actual transport paths, resource/scope, hierarchy, content-off and seven
  failure/partial-success cases. Agent model calls/effects continue while the real
  exporter request is held; neither a failed batch nor another flush replays them.
- Persisted isolated-VM lifecycle probes distinguish ExAgent's owned-process/ETS
  cleanup from retained native HTTP profiles, atoms and outstanding TCP requests.
  They preserve unrelated/default profiles and require receiver-observed closure.
- Documented upstream limits: booleans become strings, successful partial-rejection
  bodies are ignored, and native HTTP timeout/shutdown does not provide complete
  network cleanup. No production wrapper/vendor patch conceals these defects.
  `exported` remains a callback counter, not remote acceptance. See DESIGN8.8 and
  OBSERVABILITY7 before selecting the direct native HTTP recipe.
- Initial native integration: **583 passed,28 excluded**, seed280424; four new
  focal tests passed with seed576860. Platform selection, general native HTTP
  lifecycle and external acceptance remain open. No release/version change.

### Fixed — optional SDK compilation on Elixir 1.17

- Select the bounded processor's startup branch at compile time, with private
  validation/default helpers only where reachable. This removes constant-match
  warnings on Elixir1.17 and1.20 without changing SDK-present startup/results or
  permitting late SDK loading to bypass missing records. A first helper-only fix
  was insufficient under1.20's type inference and was corrected during N18.
- Add a reproducible TAR consumer runner with none/API/SDK/native-exporter graphs,
  package-byte provenance and explicit dependency-compilation warning checks.
  The old TAR reproduces the warning; an initial corrected TAR passes36 focal contracts
  on Elixir1.17.3/OTP27.3.4.17. Runtime/dependency scope is recorded in ACTION_PLAN10;
  this does not certify every Elixir/OTP combination or real consumer application.
- Harden the local acceptance runner after independent review: reject inherited
  project selectors before every child CLI, require a new real temporary work-dir,
  and record warnings across all compilation phases. Negative controls cover
  foreign MIX_EXS, symlinks and later-phase warnings without installing anything.
  These are test-tooling boundaries, not a sandbox for arbitrary package code.
  Phase diagnostics use separate `phase-*.term` files so they cannot overwrite
  the dependency graph artifact written by the consumer fixture.

### Added — composed transport and runtime acceptance

- Three new native-OTLP scenarios inspect68 spans across11 loopback POSTs: parallel
  tools/delegation, corrective retry, streaming, compaction, checkpoint/retry-save,
  two-caller queues, partial cancellation and post-model-hook failure. Tracing
  on/off preserves the same ledger and estimator invocation count. Content opt-in,
  failed/oversized redactors and context/Logger cleanup are checked on real protobuf.
- Independent bounded Server/Session sequence models add six fixed seeds, exact
  effect/request/terminal/revision checks, volatile-queue loss at an owner crash,
  v1/v2 process restore and adversarial codec/load byte preservation. They complement
  the existing cold-module and deterministic race tests. No runtime defect was
  demonstrated by these new sequences; their fixture fixes do not alter the core.
- Initial compiled integration after these units: **595 passed,28 excluded**,
  seed37556. Fresh reviews and final multi-runtime gates remain tracked separately.
- Twenty further bounded tests combine nested scope/authority/admission with
  schema-reference/cache mutation, effective hooks and mixed batch outcomes;
  OpenAI/Anthropic parity under UTF8 fragmentation, terminal-less EOF with zero
  tool effects, repeated stream suspension and late MCP replies. Coordinator
  compiled focal20/20 passes, seed897031. No production change was required by
  these scenarios; fresh review and integrated matrix are tracked in ACTION_PLAN10.

### Added — deterministic evaluations and bounded load evidence

- `examples/framework_evals.exs` and shared scenarios exercise typed reading plus
  scoped delegation, and an effect followed by failure/checkpoint-only recovery.
  Machine-readable criteria retain actual request/effect/usage observations and
  known/unknown cost, with live negative controls rather than an LLM judge.
- A finite load probe compares three reused definitions at concurrency1/8/32,
  OTel off/on, with raw latency samples, p50/p95/p99, sampled own-VM resources,
  short delayed-callback runs and a causal saturation barrier. The initial matrix
  completes4000 measured runs and exports12200 local spans without normal drops;
  intentional capacity32 saturation records610 drops while64 runs finish.
  These are synthetic measurements, not SLOs or remote-delivery guarantees.
- No further production optimization was justified by these measurements. Existing
  definition caching and all validation/ownership limits remain in place. Detailed
  conditions, limits, review and final gates are recorded in ACTION_PLAN10.

### Documentation — executable snippets

- A source-checkout probe selects16 actual documentation blocks:11 execute with
  explicitly declared offline fixtures and five remain syntax/recipes for setup
  or external systems. Seven checks pass with native context/redactor controls.
- Fix README's unused tool parameters while preserving the `days` JSON property,
  and avoid premature `%WeatherReport{}` expansion in a single copied code block.
  No library API/schema contract changes. Requirements now distinguish declared
  floors from the specific package/runtime combinations verified.

### Added — optional native OpenTelemetry (C6)

- `ExAgent.Observability.OpenTelemetry.new/1` and `observability:` opt into native
  spans for runs, model requests, tools, delegation, compaction and checkpoints.
  The application owns its SDK, tracer provider, resource, sampler and exporter;
  ExAgent does not install a tracing service or replace the global provider.
- Explicit ephemeral context propagation covers owned tasks, Server queues,
  delegated runs and runtime operations. Server shares one run span with its
  worker through checkpoint completion. Lazy streams capture at enumeration;
  operation monitors close recording spans after owner death. Context handles
  are not persisted and arbitrary baggage is not exported.
- Content is disabled by default. Opt-in requires an explicit fail-closed
  redactor, bounded plain-data input and valid bounded UTF-8 output before SDK
  attributes. Opaque values, structs/Ecto outputs, hidden reasoning, arbitrary
  metadata and live model/dependency/configuration objects are excluded.
- The `exagent.gen_ai.v1` subset pins GenAI revision `b5d8440`, with generation
  usage separate from inclusive native run totals. Known Anthropic cache input
  is normalized only in the generation projection; custom unknown input semantics
  remain provider-reported. Costs reuse reconciled fractional-cent estimates,
  without another estimator invocation or treating traces as a billing ledger.
- `ExAgent.Observability.BoundedProcessor` is an optional native SDK extension
  for the demonstrated soft-queue/counter gaps in SDK 1.7. Its finite slots include
  pending/in-flight spans, batching and exporter deadlines run outside agent I/O,
  and scalar counters distinguish saturation and export/init/shutdown failures.
  Flush requests coalesce without promising delivery acknowledgement; shutdown
  discards remaining spans, with bounded cleanup and no automatic batch replay.
- API and SDK dependencies are optional; the SDK compile edge is runtime-disabled
  so downstream opt-in builds have native record definitions available. The
  ordinary consumer remains OTel/SQL-free. Processor bootstrap options must be
  non-secret: SDK/OTP supervisor reports can contain original child arguments.
  Configure credentials through the exporter's environment/application config.
- [The observability guide](guides/observability.md) provides host configuration, privacy/profile semantics and
  operational limits. `examples/observability.exs` uses a local exporter and
  optional synthetic overhead measurements. Langfuse/Opik comparison, native OTLP
  endpoint acceptance and backend selection remain separate, unfinished gates.

The first focal gate passes **27/27 tests** (seed `442576`), and the example exports
509/509 spans with zero drops/failures. A 200-sample offline benchmark after 50
warmups observes p50/p95 of 55/76 microseconds disabled and 121/153 enabled, with
construction excluded; this is not real-provider latency. Independent review
found additional compile-order, ownership, flush, synthetic-cancellation,
context-entry and numeric-content-budget cases. These were reproduced and
resolved before final acceptance:

- **579 passed, 28 excluded** on Elixir 1.20/OTP29 and 1.18/OTP28 (seeds `482769`
  and `648445`), with forced compilation of 72 files and warnings as errors.
- All 14 C0 invariants pass in both runtimes; the independent deterministic flush
  probe passes. Three clean downstream graphs compile/run without warnings:
  no OTel, API-only/no SDK, and app-owned SDK with the correct compile order.
- The final example again exports **509/509** spans without losses. Final
  p50/p95 is **56/70µs disabled**, **123/178µs enabled**, under the same synthetic
  setup. This is not a real-backend SLO. Details and limits are in ACTION_PLAN9.

Server-synthesized abort/worker-loss partials now conservatively mark usage partial
and cost unknown while retaining numeric subtotals; Event agrees with the returned
partial, and the trace uses `exagent.cost.known_subtotal_cents` instead of claiming
a complete cost. Confirmed normal core results retain their information. Existing
schema API assertions remain exhaustive; their agent-field fixture now includes
the additive `observability: nil` field. A pre-C6 100ms readiness timeout in an
ownership test was replaced by a 1000ms readiness barrier, preserving cancellation
checks. C6's neutral offline unit is complete; native OTLP/backend acceptance and
platform selection still remain open. No version bump or release occurred.

### Fixed — safe automatic checkpoint diagnostics

- Added a stricter internal `ErrorProjection.diagnostic/1` for automatic OTel and
  checkpoint logging. A checkpoint's arbitrary binary cause is no longer
  interpolated into that automatic log metadata. Rich returned errors and the
  existing Event/`reason/1`/`message/1` projections preserve their contracts.

### Documentation

- Added `ACTION_PLAN.md`: ordered consolidation units, dependencies, acceptance
  criteria, verification and migration work. Recorded the author's preference for
  broader license-free functionality when quality is comparable, while allowing
  commercial advanced features for demonstrated observability benefits. Backend
  selection still requires acceptance testing. C0 evidence and the first scoped
  permission-admission correction are now recorded in the plan.
- Added `RESEARCH.md`: implementation audit, current framework/harness and
  Elixir ecosystem research, open-source observability comparison, and a staged
  consolidation proposal. Recommendations are pending agreement and backend
  acceptance tests, not new public contracts or implemented integrations.
- Linked the research from DESIGN and ROADMAP, separating historical claims,
  observed gaps, offline verification and future work. No runtime, dependency,
  version or consumer-application changes are part of this research unit.

### Fixed — permission admission (C2.1)

- `Permissions.new!/1` now rejects unknown options, malformed rules and actions
  outside `:allow | :ask | :deny` with `ArgumentError`. Previously a misspelled
  option could silently use the allow default and an invalid action could execute
  a tool. `decide/2` denies unknown selected actions in manually built structs;
  `resolve/3` denies invalid actions and non-callable approval callbacks. The
  core loop requires an explicit resolved `:allow` before invoking a tool.
- Valid defaults, glob precedence, approvals and result/event/snapshot shapes
  are preserved. Configuration migration: use `:rules`/`:default`, ordered
  `{binary_glob, action_atom}` pairs, and a one-argument approval function;
  `:approve` is only a callback return value, never a rule/default action.
  Invalid inputs previously accepted or raising incidental exceptions now reject
  consistently or deny. Rationale and alternatives are in DESIGN section 8.1.
- Added an offline consolidation probe with seven reproducible P0 scenarios and
  optional synthetic baseline measurements. It reports outstanding gaps, not a
  passing acceptance suite. Permission effects change from one to zero; streaming,
  argument validation, delegation and recovery gaps remain tracked in ACTION_PLAN.
- Verification: nine new permission tests, including effect counters in the core
  and Server. Full offline suite: **319 passed, 28 excluded** (seed `567723`);
  forced project compilation with warnings as errors passes. Two pre-existing
  unused-alias warnings remain in tests. Real backends were not exercised.

### Changed — consolidation major contracts

The following contracts are implemented in the worktree and passed the first
joint offline gate (**516 tests passed, 28 excluded**, seed `398741`, warnings
as errors). Final review/performance evidence is tracked in ACTION_PLAN and
ROADMAP. These changes require the coordinated major described in DESIGN 8.2-8.4;
no version is bumped or published. See [migration](guides/migration.md) for caller/adapter changes.

- Operational failures return `{:error, %ExAgent.RunError{reason, partial}}`,
  preserving the original cause and known history/usage/model/effects. Result
  maps retain existing fields and add run/tree/request identities, status, usage
  completeness, request/tool counts and known/unknown estimated cost. Do not
  replay effects merely because the terminal result is an error.
- `run_stream/3` now executes the same agentic loop as `run/3` and
  `stream_text: true`, including tools, Ecto output validation, hooks and limits.
  Construction is lazy; deltas are provisional. Success has one full result;
  failure has one RunError, not another pseudo-result. Custom Model streams
  must return `{:response, response, final_model}`; missing/legacy terminals
  reject explicitly. Stateful Test models advance correctly in all paths.
- Tool arguments are validated locally using JSV 0.22 with an explicit
  untrusted-schema boundary. No HTTP/file/module resolution or executable casts
  from tool schemas. Nested dialect changes reject; supported dialects are
  draft7 and 2020-12. Results must encode/decode as unambiguous JSON, including
  Fragment/encoder output. Original arguments and valid result objects survive;
  opaque validator caches are not provider/persistence data.
- A small public-vocabulary adapter corrects JSV's numeric `uniqueItems` and
  Unicode codepoint length semantics; retire it when upstream passes the same
  regressions. Conservative multi-resource preflight and referenced-default
  restrictions are documented in Tool/DESIGN. Derived unions now contain real
  schemas or literal enums; `map()` reflects an object.
- Tool batches preserve every completed outcome and usage before deciding a
  failure, including effects preceding after-hook failure. ToolReturn status
  distinguishes succeeded/validation_error/denied/failed/unknown/not_executed.
  Invalid arguments and explicit ModelRetry may request correction; arbitrary
  execution errors/timeouts no longer authorize automatic retries. IDs and
  call/return pairing survive terminal failures; truncated responses cannot
  execute their tool calls.
- `ExAgent.run_child/4` and delegation share an owned, ephemeral execution scope.
  Requests and batches are admitted atomically against ancestor constraints;
  permissions intersect rather than being overridden by child allow rules.
  Usage is reconciled by operation identity without counting descendants twice.
  Deadline and fail-fast request concurrency are separate controls; custom
  callbacks are not universally preempted and external unscoped IO is not tracked.
- CostGuard retains fractional cents per 1K tokens instead of truncating each
  small operation; missing rates for consumed tokens mean unknown. Existing
  arity-one estimators are homogeneous/per-request; arity-two estimators receive
  the model for heterogeneous scopes. Unknown cost is not zero or an exact bill.
- Compaction changes only request projection, preserving canonical history and
  new_messages. It protects instructions, the active user prompt and complete
  tool/retry groups, and accounts approximately for tool/thinking content. Summary
  context is a User message, not new System authority. Canonical memory still
  grows; arbitrary IO in a caller's summarizer is not automatically accounted.
- Configuring Store requires a confirmed checkpoint before positive terminal
  acknowledgement. CheckpointError retains outcome/revision; dirty state blocks
  new mutations/drain until `Server.checkpoint/1` or `Session.checkpoint/1` saves
  it, without reexecuting tools/model/change_fn. Async admission remains volatile.
  Runtime integrates partial progress once and emits one terminal per live-owner
  outcome, with safe projections and usage details.
- Snapshots write v2 and read valid v1 data through bounded migration. Corrupt,
  future, mismatched or unavailable snapshots fail restore instead of starting
  empty and overwriting good data. Policies come from trusted application
  configuration and explicit codecs; cold custom modules load safely. Session
  transitions save once, roster/cursors remain coherent across joins/leaves and
  pauses, and accepted Supervisor handoffs remain restorable.
- MCP requests own timers/caller monitors; timeout is a returned error, not only
  a caller exit. Port failure and late events close pending once; valid response
  prefixes survive a later oversized frame independent of chunk boundaries.
  Defaults are 128 pending calls and 8 MiB frames, configurable. Local cancellation
  does not imply remote rollback or exactly-once execution.
- Provider streaming uses a demand-driven Req callback bridge and bounded SSE
  parsing, with complete OpenAI/Anthropic tool/thinking/usage assembly. Default
  frame/buffer limits are 1 MiB, response 8 MiB, demand timeout 60 seconds via
  model `stream_options`. SSE now takes chunks and distinguishes EOF from DONE;
  errors/truncation are explicit. HTTP retries/redirects are disabled. Existing
  structured tool-choice defaults and overrides remain, as do public OpenAIChat
  helpers consumed by WhoamAI. OpenCode Zen/Go was carried forward from the
  pending remote commits without a merge/version change.

Verification does not include real LLM providers, Postgres acceptance or consumer
migration. The C0 probe's seven functional checks pass; its SSE input was migrated
to the new chunk API while preserving framing/message-retention invariants.

### Final consolidation verification and decoder floors

- Final review regressions reproduced stale post-hook responses, loss of known
  subtree usage after scope death, automatic model leakage in telemetry/run!
  messages, reused stream DOWN/continuations, and occurrence/diagnostic projection
  defects. Corrected code passed 43 focal tests; rich returned errors remain
  explicit while automatic channels use a shared safe ErrorProjection.
- Preparing reusable tool definitions removes repeated JSV builds without removing
  per-call validation or stale-schema checks. A controlled offline sample reduced
  structured-run p50 from 1092 to 143 microseconds at concurrency one; construction
  pays preparation cost, and this is not a real-LLM latency claim.
- Require Mint >=1.10 and HPAX >=1.0.4 in their 1.x ranges, not only the local lock,
  so downstream Hex consumers cannot select decoder versions that defeat response
  memory limits. A local TCP regression advertises a large unfinished HTTP chunk
  but sends only 128 bytes: the configured limit now acts before chunk completion.
  Test-only Postgrex/DBConnection locks move to 0.22.4/2.10.2. DESIGN 8.5 records
  the advisories, rationale and migration; no SQL dependency is added to runtime.
- A fresh independent verifier passed 541 tests/28 exclusions on Elixir 1.20/OTP 29
  and Elixir 1.18/OTP 28, including C0. After the decoder update and added regression,
  both final suites pass **542 tests, 28 excluded**, with warnings as errors
  (seeds `950880` and `580649`); forced project compilation passes for 70 files.
- Offline examples and documentation generation pass. Migration docs are included
  in package/doc manifests. The declared minimum Elixir 1.17 and real provider/DB/
  consumer acceptance remain unverified; this work neither bumps nor publishes.

### Changed — breaking observable schema contract

- `OutputSchema.json_schema/1` now follows the changeset's declared required
  fields, including an empty list. Previously an empty list made every field
  required in the generated schema, despite the changeset accepting omissions.
- Optional properties now permit `null` through `anyOf`, retaining reflected
  constraints on the non-null branch. Optional `embeds_many` remains array-only,
  matching Ecto; required fields remain non-null. These rules apply recursively
  to embeds, including optional fields inside required embedded objects/arrays.
  Schemas without a changeset keep the original all-required fallback.
- There is one generation contract, with no mode option or additional agent
  field. Keeping divergent schema/changeset semantics would add permanent API
  and testing complexity solely to preserve a discrepancy. A single contract
  favors long-term maintainability and a more accurate description to the model.
- The original source APIs (`json_schema/1`, `new/1`, `validate/2`) and result
  shapes remain, but **the JSON Schema emitted in `final_result` changes**.
  Consumers and providers can observe this change: it is not a compatible
  patch just because function signatures stay the same. The next release
  containing it **must be a new major version under SemVer (2.0.0 or later),
  not a 1.x release**. This work does not bump the version or publish anything.

### Migration

- Declare genuinely required scalar fields with `validate_required/2` in the
  changeset. For required embeds use `cast_embed/3` with `required: true`.
  Repeat this review in nested schemas rather than relying on the old
  empty-required-list fallback.
- Update schema snapshots and consumers that assumed optional fields were
  always present or never null. Optional scalars and `embeds_one` can be omitted
  or null; optional `embeds_many` can be omitted or an array, not null.
- Test the generated schema against the actual provider/backend before adopting
  the major release. It must support the emitted `anyOf`; strict structured-output
  modes may impose additional requirements on `required` and other keywords.
  Offline request tests prove the payload, not backend acceptance.
- Reflection reads a changeset built with empty attributes. It cannot perfectly
  represent arbitrary custom or conditional validations; `validate/2` remains
  the final authority and validation failures still use the existing retry path.

### Fixed

- `Server.chat/3`, `send_message/3` and `steer/3` forward `:estimate_cost`,
  `:permissions` and `:approve`, including queued requests. Explicit
  `:message_history` remains supported; internal event/run options stay protected.
- Active Server runs (including streams) are cancelled when their owner stops
  or is killed. A per-run guardian monitors owner and worker, cleans itself up
  on completion/abort/crash, and preserves isolation of run failures.
- `OutputSchema` loads schema modules before checking for `changeset/2`, so
  first-use reflection/validation does not accidentally choose the fallback.
- OpenAIChat forwards `ModelSettings.extra` in normal and streaming requests,
  enabling reasoning controls and explicit `tool_choice` (e.g. OpenRouter
  `"auto"`). Typed non-nil settings take precedence; `model/messages/tools/stream`
  cannot be overwritten, with atom/string keys normalized before merging.

Server option forwarding, owner cancellation and OpenAIChat `extra` forwarding
are fixes to existing run ownership/options contracts, not new configuration
defaults. With omitted options / empty `extra`, their prior request defaults
remain; supplied options now take effect and orphaned runs are cancelled.

Offline verification: `EXAGENT_OFFLINE=1 MIX_ENV=test mix test` skips the Postgres
bootstrap and real-provider tests; provider body tests use an in-process Req
adapter, including end-to-end `final_result` payloads with optional/nested schemas.

## [1.2.0] — turn handoff, prompt-cache accounting, refreshed docs

Two small additions to the public API and a documentation overhaul. No breaking
changes.

- `Session.handoff/2` — hand the turn directly to a participant, bypassing the
  turn policy. Useful when rehydrating a session to restore the exact participant
  whose turn it was (the policy's `next_participant` would otherwise jump to its
  computed "first"). Must be called while `:running`.
- OpenAI provider: `usage.details` now carries `cached_tokens` (extracted from
  `prompt_tokens_details.cached_tokens`), so `UsageLimits` and cost accounting can
  measure prompt-caching savings. Enable prompt caching with `cache: true` on the
  model settings.
- README rewritten (badges, Features, Requirements, Quick start with `Mix.install`,
  table of contents, hexdocs link references). `ExAgent`'s `@moduledoc` is now
  generated from the README between `<!-- MDOC -->` markers, so module docs and
  README stay in sync.

## [1.1.0] — session durability

`ExAgent.Session` now mirrors `ExAgent.Server`'s persistence: checkpoint the
session's coordination state (shared_state + turn position + status + roster
ids/kinds) to a store and rehydrate on restart. The store layer always had the
session-snapshot callbacks declared; this release wires them end-to-end.

- `ExAgent.Session.Snapshot` — a strictly JSON-serializable checkpoint
  (round-trips the policy struct too, so turn position survives). The live
  participant `ref`s come from the app on restart; only serializable parts
  restore.
- `Session.start_link(store: :ets | {mod, config})` — opt-in persistence; no-op
  by default. Checkpoint after every mutation (take_turn / update_state /
  join / leave / start / pause / resume / close / handoff); rehydrate in `init`.
- Store dispatchers for `save/load/delete_session_snapshot` added to
  `ExAgent.Store`; both `ETS` and `Postgres` impls use the new snapshot codec
  (previously stored raw maps).
- `shared_state` must be JSON-portable (plain maps/lists/scalars, or a struct
  with `@derive [Jason.Encoder]` whose fields are JSON-safe). `Jason.encode!`
  raises on non-serializable values — same rule `Server.Snapshot` enforces for
  history/metadata. After rehydrate, atom keys come back as strings (the standard
  JSON tradeoff).

This closes the asymmetry where a crashed Server resumed its conversation but a
crashed Session lost its shared_state — useful for any long-lived multi-agent
session (support triage, collaborative editing, research pipelines, D&D).

## [1.0.0] — first stable release

The complete, layered agent framework for Elixir. Inspired by pydanticAI's
ergonomics, built on BEAM-native supervision, message passing and durability.

### Layer 0 — one-shot agent loop (`ExAgent.run/3`)

- Model ⇄ tools recursive loop with parallel tool execution, per-tool retry
  budgets, structured-output retry, `max_steps`, and telemetry.
- **Structured output** via any Ecto `embedded_schema`: JSON Schema is derived
  from the schema AND its changeset validations (`validate_inclusion` → `enum`,
  `validate_number` → `minimum`/`maximum`, `validate_length` → `minLength`/
  `maxLength`), so the model can actually comply.
- **`deftool`** macro derives tool JSON Schemas from `::` type annotations.
- **Streaming** via `run_stream/3` (lazy deltas + final result).
- Provider-agnostic: OpenAI, OpenRouter, Anthropic, Z.AI (Anthropic-compatible),
  plus a deterministic `Test` model for offline development.
- Provider parsers are **crash-safe** against malformed real-world responses
  (empty/absent `choices`, `content: null`, `tool_calls: null`, partial `usage`).
- A tool task that raises is **contained** → `{:error, _}`, never a linked EXIT
  that kills the agent process.
- DB-free core: serialize/resume a conversation via `Message.to_json/from_json`.

### Layer 1 — stateful runtime (`ExAgent.Server`)

- A supervised, long-lived agent preserving history, accumulating usage,
  threading stateful models across runs, emitting events.
- Sync `chat/3`, async `send_message/3`, text `stream/3`, `steer/2` (front-of-
  queue), `abort/1`, `set_model/2`, `reset/1`, `history/1`, `usage/1`, `health/1`.
- Runs execute under `ExAgent.TaskSupervisor`, so the server stays responsive to
  `abort/1`/`health/1` and applies backpressure (`:busy` / `:queue_full`).
- Streaming handlers guard on `run_id`: a stale delta from an aborted run can't
  corrupt the next run's history. `abort/1` is race-safe vs natural completion.

### Layer 2 — persistence (`ExAgent.Store` + `Server.Snapshot`)

- Behaviour + `ETS` (in-process) + `Postgres` (durable, optional deps) impls.
- Strictly JSON-serializable snapshots (never pids, secrets or tool closures);
  the live model/tools come from an app-supplied template on restart.
- Checkpoint after every run, rehydrate on restart — survives supervised crashes.
- Cross-store portable: a snapshot round-trips ETS ↔ Postgres unchanged.
- Checkpoint/rehydrate failures are **logged** (never silently swallowed).

### Layer 3 — multi-agent sessions (`ExAgent.Session`)

- Coordinated multi-participant turns over app-defined `shared_state`, with the
  Session as the **single writer**.
- `TurnPolicy` behaviour + `RoundRobin`, `Initiative` (custom order),
  `SupervisorPolicy` (a coordinator alternates with workers).
- `SharedState` handle in `RunContext.deps` so tools read/propose state safely.
- Lifecycle: `start/join/leave/take_turn/update_state/end_turn/pause/resume/close`.
- **Leaving mid-turn never deadlocks**: the next participant is advanced (all
  three policies); an empty roster transitions to `:done`.

### Coordination (`ExAgent.Coordination`)

- `delegation_tool/2` — agent-as-tool with **shared usage** up the tree.
- `handoff/2` — direct control transfer bypassing the turn policy.

### Robustness & safety

- `Compaction` behaviour + `Summary` impl + `Capability` hook: shrink long
  histories (LLM-driven summary + recent window) before they exceed the context
  window, keeping `new_messages` accurate.
- `UsageLimits` + `CostGuard`: request/token/tool-calls/budget caps.
- Anthropic prompt caching (`cache: true`).
- `Permissions`: per-tool `allow`/`ask`/`deny` globs, fail-closed, wired into
  the loop via `:permissions` + `:approve`.

### External tools (MCP)

- `ExAgent.MCP.Client` (stdio JSON-RPC) consumes any
  [Model Context Protocol](https://modelcontextprotocol.io) server's tools and
  exposes them as `ExAgent.Tool`s. Handshake is resilient to frames split across
  data chunks; transport exits and errors surface cleanly.

### Events & PubSub

- Versioned `ExAgent.Event` envelopes (distinct from `:telemetry`).
- `ExAgent.PubSub` behaviour: `None` (default), `Local` (Registry), `Phoenix`
  (dynamic, no hard dependency). A backend returning `{:error, _}` degrades
  gracefully (logs, never crashes the stateful owner).

### Packaging

- `config/` is excluded from the published package; `ecto_sql` + `postgrex` are
  optional (test-only) deps — exAgent stays DB-free unless you opt into the
  Postgres store.
