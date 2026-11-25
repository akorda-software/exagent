# Known limits

These boundaries matter when deciding how to deploy ExAgent. Use
[Supported features](support.md) for the capability map and each guide for exact
configuration, results and failure handling.

| Boundary | What to account for |
|---|---|
| Provider capabilities | A catalogue model ID does not certify Chat tools, streaming or native JSON output. Declare the actual compatible profile and verify your endpoint. |
| Tool arguments | Function calls require the mandatory `arguments` envelope. A malformed or truncated envelope rejects the request before effects; there is no JSON repair. Arguments that fail the tool schema inside a valid envelope go back to the model as a correctable retry. |
| Retries and fallback | A retried request counts as one admitted request. Transport failures and timeouts are only retried on request, because the provider may have billed them. A portable history drops another model's reasoning and provider metadata. |
| Gemini | Gemini signs only the first of parallel function calls; stock sends a documented placeholder signature on the others and on portable foreign calls, and does not replay call ids. Stock removes `additionalProperties` from declared schemas, so extra argument keys are caught only by the local envelope check. Explicit context caching (`cachedContents`) is not exposed. A streamed response keeps no thought-part boundaries: consecutive thought fragments become one thought, closed by a signed fragment, and stock drops an empty streamed thought together with its signature. Gemini delivers `args` already parsed, so a duplicate envelope key cannot be detected; the protobuf `Struct` the server serializes cannot carry one. Whether Gemini 2.5 always signs the first call of a thinking turn is unverified (the live qualification used Gemini 3.5 Flash Lite). Implicit caching is best-effort: a live three-turn run over a 1.5k-word prefix reported no cache reads. |
| Native output | The provider receives a non-strict schema. Local schema/Ecto validation decides success. Stock responses may omit a refusal that accompanies valid JSON. |
| Usage and cost | Tokens retain normalized/reported quality and cost is estimated. Unknown is not zero. A retrospective threshold cannot bound an invoice for work already in flight. |
| Provider quotas | The optional limiter sees only participating calls on its node. Restart clears the rolling window and cooldowns. Token estimates and provider-specific billing/quota metrics can differ. A cooldown affects subsequent reservations. Delays longer than a VM timer require an explicit cooldown reset or a limiter restart. |
| Memory | Host retention limits act after stock decoding. Upstream queues/materialization and caller-retained history have their own allocations. |
| Plan and workspace | Composition and Flow reject the plan's request projection. Memory and ResultStore load their record before applying the file limit. The optional POSIX directory backend materializes one directory's names before checking its scan budget. It requires a host-controlled tree and cooperating writers. A path swap by an uncooperative process between `lstat` and access is a TOCTOU risk. An interrupted writer can leave a stale root lock or temporary file. Replacement quotas use the resolved file size. On case-insensitive filesystems (verified on a Linux casefold tmpfs) differently cased names alias one file. [Workspace limits](memory.md#mounted-text-files) |
| Result references | The full callable return must fit its existing reservation. ETS releases content on eviction, expiry or restart. A durable preview can outlive the bytes. Child terminal outputs and externally supplied deferrals retain their own persistence guarantees. |
| Context editing | Signed prefixes, pinned results and recent exchanges can exceed the estimated budget. Clearing affects the request only. Provider context overflow has no automatic retry. |
| Streaming | Deltas are provisional. Every enumeration starts work; a suspended continuation remains caller-owned until resumed or halted. |
| Structured previews | Up to 32 changes per request, using at most 64 KiB of JSON and 4,096 fragments. A smaller payload limit also caps previews. Adapters delivering only a terminal have no intermediate fields. |
| Terminal observers | Abandoning a stream before its terminal skips the observer. Process loss can interrupt host observation or persistence. Durable recovery never replays an observer for a historical completed attempt. |
| Guardrails | Output checks govern final delivery. Trusted stream previews and histories can contain rejected content. An output trip cannot undo confirmed effects. Frame3 supports root input only. Composition and Flow support tool stages, whose rejection or settlement can certify a failed step. |
| Cancellation | Framework-owned tasks can close; arbitrary callbacks and external effects cannot be rolled back. |
| Checkpoints | Confirmed data is durable only according to the Store. ETS is ephemeral, and failed saves block mutations until storage retry succeeds. |
| External effects | Timeouts, owner loss or lost acknowledgement can leave outcomes uncertain. Recovery requires host reconciliation; approval is not universal exactly-once execution. A cancelled external deferral stays uncertain until its result is supplied. |
| Guarded conversations | Failed live turns keep their evidence in the host's partial result. A snapshot from an earlier 3.0 development build may already contain a rejected turn. Restore known accepted history before continuing such a conversation. |
| Concurrent snapshot writers | ETS and PostgreSQL detect stale saves after execution. A custom Store without snapshot CAS can overwrite a newer conversation. Keep a single owner for those Stores. |
| Receipts | A record keeps 1024 receipts per run and, across runs, only the last receipt of the 64 most recent earlier runs: a lost reply from an earlier run returns `:conflict`, and IDs older than that window are not checked for reuse. |
| Coordination | Trusted definitions and versioned bindings constrain branches. Flow has bounded flat branch/concurrency and journal/result limits. Fail-fast cannot undo sibling effects. A durable step cannot use a capability that rewrites its requests (instructions, compaction, tool search). Only tool fatals, exhausted output retries, retention and `max_steps` confirm a failed step; another run failure (usage limits before IO, a validator `{:fail}`, a model error) leaves the step `:running` and the record claimed until its lease expires, and stops a `:collect` Flow. |
| MCP | The HTTP client requires an application-owned HTTP1-only Finch pool. Server POST streams and approvals belong to local ephemeral sessions. Reconnecting cannot resume a stream. The server publishes static text resources and argument-free prompts. The stock client leaves elicitation disabled. Cancellation and timeouts cannot establish rollback of an external effect. |
| Trace ingestion | HTTP success and exporter callbacks do not prove durable acceptance of every span. Sampling, saturation and partial rejection can lose data. |
| Direct OTLP HTTP | Native exporter timeout/shutdown can retain profiles, atoms or sockets. Use an application-owned isolated VM/Collector when bounded cleanup is required. |
| Metrics | The optional bridge needs an application-owned experimental 0.6 metric SDK/reader. Trace ingestion endpoints do not imply metric support. |
| Dependency warnings | Stock TOML/WebSockex/gproc can emit diagnostics. Review your graph; a functional integration does not imply warning-free dependencies. |

For the corresponding application handling, see
[Models](models-and-limits.md), [Runtime](runtime-and-events.md),
[Durability](durability-and-approvals.md), [Coordination](coordination.md),
[MCP](mcp.md) and [Observability](observability.md).
