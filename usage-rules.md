# Using ExAgent in an application

## Dependency resolution

From the consuming Mix project run
`mix run --no-start -e 'IO.puts(Path.expand(Map.fetch!(Mix.Project.deps_paths(), :exagent)))'`.

Resolve all package paths below from that directory. For a host configured with
UsageRules, run `mix usage_rules.sync` after changing the dependency version.
Start with `docs/guides/agents.md`. Check `priv/api-stability.exs` and the installed
module docs before using a member, option, field, variant or Mix switch.

## Skill router

| Task | Load `usage-rules/skills/<skill>/SKILL.md` |
|---|---|
| One-shot execution, output override, result handling, lazy stream | `exagent-run-agent` |
| Tool schema and callback, function tool constraints, permissions, typed output | `exagent-tools` |
| Cloud or local models, retries, quotas, spend and context | `exagent-models` |
| Stateful chat, admission, demand events, approval UI | `exagent-server` |
| Background work, optional FIFO queue, notices, Oban recovery | `exagent-jobs` |
| Store, migrations, persisted continuations, dirty saves | `exagent-store` |
| Delegated agent, subagent catalog, scoped child, handoff, durable workflow, tool step | `exagent-coordination` |
| Keyed actors, checkpoints, cron calendar, topologies, signals, Bus, Journal, webhooks | `exagent-actors` |
| Participant turns, shared state, state codec | `exagent-session` |
| TestModel, ExUnit, Eval fixtures, replay, bounded prompt optimization | `exagent-test` |
| MCP clients, tools, protocol, durable identity | `exagent-mcp` |
| Telemetry, OpenTelemetry, bounded export, online Eval | `exagent-observability` |

## Hard API contracts and return shapes

| Call | Contract |
|---|---|
| `ExAgent.new/1` | Keyword configuration → agent struct. Invalid definitions and impossible profile combinations raise `ArgumentError` before IO. |
| `ExAgent.run/3` | `{:ok, %ExAgent.Result{status: :succeeded, output: output}}`, `{:ok, %ExAgent.Result{status: :paused, continuation: ref}}`, or `{:error, %ExAgent.RunError{reason: reason, partial: partial}}` after valid configuration. |
| `ExAgent.preview_request/2` (candidate), `ExAgent.preview_request/3` (candidate) | Project the first request with optional `:deps`, `:message_history` and `:model_settings`. Returns `{:ok, preview}` or an instruction callback error. Invalid configuration raises `ArgumentError`. |
| `ExAgent.run!/3` | Returns accepted output. Raises the run error or `ExAgent.RunPaused`. |
| `ExAgent.run_stream/3` | Lazy enumerable. Consume once. Deltas and drafts are provisional. Full consumption ends with one `{:result, result}` or `{:error, error}`. Pass along unknown element types with a catch-all. |
| `ExAgent.Server.chat/3`, `ExAgent.Server.resume/3` | `{:ok, result}` or `{:error, reason}`. An error may be a boundary reason, a run error or `%ExAgent.CheckpointError{}`. `:result_unconfirmed` requires a read of the original operation. |
| `ExAgent.Server.send_message/3`, `ExAgent.Server.receipt/3` | `{:ok, receipt}` or `{:error, reason}`. Keep the admission key, run ID and request ID. `{:delivery_unconfirmed, request_id}` means lookup the same key and correlate the original request. Admission can precede dispatch. |
| `ExAgent.Server.attach/3`, `ExAgent.Server.events_since/3`, `ExAgent.Server.ack_events/4` | Attach with `delivery: :demand` before taking the history page. Read `{:ok, %{items: events, cursor: cursor}}` with the notice. Apply the batch before acknowledging that notice and cursor. |
| `ExAgent.Continuation.get/2`, `ExAgent.Continuation.pending/2` | `{:ok, details}` or `{:ok, items}` respectively, or `{:error, reason}`. `ExAgent.Continuation.get(store, id, diagnostics: true)` can include the stored body. |
| `ExAgent.Continuation.decide/4`, `ExAgent.Server.decide/4`, `ExAgent.Continuation.supply_result/4` | `{:ok, reply}` or `{:error, reason}`. The reply has `:revision`, `:status`, `:pending`, `:replayed` and `:continuation`. An actionable decision or supply returns a new exact reference. Nil means this reply grants no resume. |
| `ExAgent.resume/3` | `ExAgent.resume(agent_or_catalog, ref, continuation: config)` returns the same result shape as a run. Bind the trusted definition, policy and model to the authorized Store and revision. |
| `ExAgent.Store.scoped/2`, `ExAgent.Store.namespace/1` | Scope the backend with a host-owned nonempty UTF-8 namespace. Read the namespace from the opaque scoped value. A nil namespace uses legacy unscoped keys. |
| `ExAgent.Catalog.new/1`, `ExAgent.Catalog.cast/1`, `ExAgent.Catalog.resolve/2` | Build from versioned host entries. Cast returns `{:ok, catalog}` or `:error`. Resolve a saved identity to `{:ok, entry}` or `{:error, reason}`. |
| `ExAgent.Migration.up/1`, `ExAgent.Migration.down/1` | In a host Ecto migration, pin explicit versions (`version: 1` for core tables, `version: 2` to add `exagent_actor_checkpoints`; `version: 0` down for a fresh or 2.x install). Both return `:ok` when queued in the migration. |

### Candidate structured output

- For one run, pass output options to `run/3`, `run!/3`, `run_stream/3`, or
  `preview_request/3`. Supplying `output:` starts its associated policies from
  the library defaults before applying the given options. The base agent's
  `output_validators` and `output_retries` still apply. Omitting `output:`
  inherits the other policies. In a volatile Server, use the same options with
  `chat/3` and `send_message/3`, or under `run_options:` for `regenerate/2`.
  Persistent execution rejects overrides. A queued turn is revalidated against
  the model at dispatch. A Server needs guarded output presentation when the
  effective definition requires it. Reuse identical override options with an
  admission key. Anonymous `output_checks` closures have no portable identity
  across nodes or deployments.
- Use `output_strict: true` (candidate) with modes listed in
  the profile's `strict_output_modes` field (candidate). Inspect the provider
  projection in `preview.output.wire_schema`. JSV and any Ecto changeset still apply.
- Use `output_repair: :lenient` (candidate) on structured `:tool`, `:native`, or
  `:prompted` output. Output tools align decoded arguments after the mandatory tool-argument envelope check and
  retain the original call for replay. Text repair can skip one initial
  closed `<think>` block and validate an object from its suffix. Prompted
  previews wait for the closing tag. Use `output_schema_format: :compact`
  (candidate) to shorten the `:prompted` instruction. Frame 3 binds active
  output policy. Keep the same policy and schema when resuming.
- For a `:prompted` union (candidate), use
  `ExAgent.Output.tool(Schema, name: "invoice")` for a short outer key.
  Unnamed modules use `final_result_<name>`. Ask for one branch wrapper such as
  `{"invoice": {...}}`. Read `result.output_name` and `result.output` from the
  accepted result.
- Use `exagent_field_descriptions/0` (candidate) for Ecto field guidance and
  `exagent_field_aliases/0` (candidate) for exact keys during lenient repair.
  Conflicting spellings or a remap that fails validation preserve the strict
  output or error.
- Build a runtime JSON Schema with `ExAgent.OutputSchema.Builder` (candidate).
  Rebuild the same map when resuming a durable run.
- Use `output_stream: [stream_text_fields: [:summary], not_null: [:vendor]]`
  (candidate) to publish text prefixes once `vendor` is complete and non-null.
  Stream drafts remain provisional. Read `result.output_checks` (candidate)
  for advisory verdicts on the final accepted value. In the candidate
  `[:exagent, :output, :checks]` event, `failed_checks` and `error_checks`
  list names in declaration order.
- `KinoExAgent.playground/2` previews the strict output projection and shows
  provisional structured drafts when streaming. `ExAgent.Telemetry.metrics/0`
  counts accepted runs with advisory checks and failed or error verdicts by
  output mode. Dashboard shows the qualified cache-hit ratio per active
  conversation, with unknown when evidence is incomplete.

### Candidate function tool constraints and delegation

- Set `strict_tools: true` on the agent to require a strict wire schema on
  every function tool. OpenAI and Azure Responses with tool support and
  `Models.Test` declare the capability. Every Fallback leaf must support it.
  Optional properties must already accept null. Local argument validation
  uses the original schema and receives null values as supplied. Use
  `output_strict:` separately for structured output.
- Set `max_depth:` on volatile `run_child/4` or delegation to limit depth
  relative to the parent. The immediate child counts as one. Use
  `history: :transcript` for bounded text from completed parent turns.
  Attachment grants are explicit and the subtask prompt stays intact.
  `Coordination.subagent_tool/2` (candidate) offers one tool for a catalogue of up to 32
  specialists chosen by ID. Persistent runs refuse that tool at admission.

### Measure output and request stability

- In an Eval suite, use `Eval.output_checks/1` (candidate) for named
  output verdicts, `Eval.tool_sequence/2` (candidate) for chronological
  function calls and `Eval.budget/1` (candidate) for exact host counters and
  estimated cost limits. An unknown cost fails an explicit cost limit.
- Use `Message.Usage.cache_hit_ratio/1` (candidate) with qualified usage.
  The ratio requires complete input and cache read coverage, plus complete
  cache write coverage when creation tokens contribute to the denominator.
- Use `ExAgent.Case.assert_stable_prefix/3` (candidate) with a Test agent
  or a factory to check the first request across runs and consecutive
  projections within each run.
- Use `ExAgent.Optimize.reflect/3` (candidate) with Eval cases, evaluators and
  a reflection model to propose bounded edits to one static instruction part
  or user tool descriptions. Read the `%ExAgent.Optimize.Result{}` (candidate) from
  `{:ok, result}` for reports, chosen agent, diff, usage and stop reason. Review
  the result against optional `validation_cases:` before adopting an edit.
- With provider consent, use `mix exagent.qualify --model P:ID --suite structured_output --json` (candidate)
  to record schema acceptance, repairs, retries, instruction bytes and latency
  across the supported profile modes.

### 3.2.0 additions: keyed actors, signals, model-free tools, Jobs FIFO and ReqLLM 1.32

- **Stable `ExAgent.Jobs` FIFO queue:** pass `max_queued:` (default `0`,
  per-node FIFO) and optional `:store_label` to `ExAgent.Jobs.start_link/1`.
  Opted-in hosts handle `:queued` in `%ExAgent.Jobs.Job{}` snapshots and
  `"queued"` in submission tools. The deadline and `started_at` start at
  admission and notification slots are reserved at admission. Retiring a keyed
  actor cancels its queued jobs with `effect: :not_started` (in-flight
  interruptions stay `effect: :unknown`). Use `ExAgent.RateLimiter`
  `concurrency:` for LLM bursts and `ExAgent.Jobs.Durable` for cross-replica
  persistence.
- **Model-free tools (candidate):** run local function tools without an LLM via
  `ExAgent.Tool.execute/3` (candidate) (`{:ok, %ExAgent.Tool.Receipt{}}` (candidate)),
  `ExAgent.Tool.execute_many/2` (candidate) (up to 64 parallel non-exclusive
  entries), `ExAgent.Tool.chain/3` (candidate) (up to 32 sequential steps) with
  reverse-confirmation-order compensation, and `ExAgent.Coordination.ToolStep.new/4`
  (candidate) for C7 durable `Composition` (candidate) or `Flow` (candidate) leaves without Oban. Telemetry
  marks them `standalone: true` (`exagent.tool.standalone.count`).
- **Keyed actors, checkpoints, Calendar & Topology (candidate):** supervise
  `{ExAgent.Coordination.Actors, runtime}` (candidate) for pure
  `ExAgent.Coordination.Actor` (candidate) callbacks. Re-arm volatile timers,
  sources and `{:spawn_process, ...}` children on `:recovered` (`%{from: :checkpoint | :input}`).
  Back `:checkpoint_store` with `ExAgent.Coordination.Actors.CheckpointStore.store/2`
  (candidate) (ETS or PostgreSQL unified migration version 2; CAS + writer
  fencing; ETF `:safe` default or `{:json, dump/1, load/1}`). Use
  `ExAgent.Coordination.Actors.Calendar` (candidate) (optional `:crontab` +
  IANA TZDB, required `fold: :first | :second`) for `:cron`, and
  `ExAgent.Coordination.Actors.Topology` (candidate) for CAS wave-reconciled
  teams. Test pure handlers with `ExAgent.Coordination.Testing` (candidate)
  (`run_handler/3` and the `assert_signal/3` macro) and
  scaffold with `mix exagent.gen.actor` (candidate).
- **Signals, Router, Bus, Journal & Webhooks (candidate):** build domain inputs
  with `ExAgent.Coordination.Signal` (candidate) (zero dynamic atoms; CloudEvents
  1.0 codec reading 1.0/1.0.x), match with `ExAgent.Coordination.Router` (candidate),
  fan out with `ExAgent.Coordination.Bus` (candidate) (`before_publish:`,
  `await/3`; from an actor return `{:publish, ...}` instead of calling
  `Bus.publish/3` (candidate)), retain bounded volatile history with
  `ExAgent.Coordination.Journal` (candidate) (`{epoch, seq}` cursor,
  `:cursor_expired`, pair with a PostgreSQL/Oban outbox for restart durability),
  and deliver single-attempt HMAC-SHA256 webhooks with
  `ExAgent.Coordination.Webhook` (candidate) (run in a job and reconcile
  `:unconfirmed` by signal ID).
- **Models & ReqLLM 1.33:** check the profile's `forced_tool_choice` field
  (candidate, struct default `false`; ReqLLM resolves it per model) on
  `Model.profile/1`. Tool-based structured output on Claude Sonnet 5.5, Opus
  5.5, Fable 5.1/5.2 and Mythos 5.1/5.2 (direct Anthropic,
  `priv/anthropic-unforced-tools.txt`) — and on Anthropic Messages or
  OpenRouter with `reasoning_mode: :enabled` — automatically uses auto tool
  choice and `:output_retries` (Mythos 5.1/5.2 require a catalogue with tools
  enabled or an inline `LLMDB.Model` spec declaring tools, else bare string
  IDs return `{:unsupported, :tools}` before HTTP; inline specs can also set
  `capabilities.tools.forced_choice`). ReqLLM `~> 1.33.0` preserves valid
  `Retry-After` headers on buffered OpenAI Chat errors in `RequestError`'s
  `:retry_after_ms` field, maps Anthropic `stop_reason: "refusal"` to
  `:content_filter` without `stop_details`, and emits `usage_reported`
  cache-count flags across built-in providers.
- **Telemetry & debug logging:** `ExAgent.Telemetry.metrics/0` now also defines
  Jobs queue series (`:store_label` on `exagent.job.queue_depth.depth` (candidate
  gauge)), `exagent.tool.standalone.count`, and candidate actor, topology, router,
  Bus, Journal and webhook series (filter if unwanted). `ExAgent.Continuation.retry_effect/4`
  logs a fixed content-free reason at `:debug` level on `{:error, :invalid_effect_retry}`.

## Common LLM traps

| DO | DO NOT |
|---|---|
| Use `Tool.new/1` with `call:`. Set `takes_ctx: false` for `fn args -> ... end`. Match JSON string keys. Declare `effect: :read` for pure reads or calculations. | Use `callable:`, assume atom keys, use unary callbacks with the default context, or assume tools default to read. The default is `effect: :write`. |
| Deliver `result.output` only after matching `status: :succeeded`. Persist a paused reference as pending work. | Treat every `{:ok, result}` or stream draft as a delivered answer. |
| Queue the exact `:continuation` from the confirmed decision or result-supply reply. Replaying the same command can recover its receipt. | Resume with the replaced pause reference, synthesize a reference from three keys, or upgrade a delayed job to the latest revision. |
| Inspect the run error's `:partial` and authorized effect journal after failure. On `:execution_uncertain` or an `:unknown` write, reconcile via a declared read-only lookup such as `Continuation.reconcile_tool/4`. | Resubmit a write on timeout, restart, worker failure, cancellation or a lost acknowledgement. |
| Retry the save via `Server.checkpoint/1` or `Session.checkpoint/1` when the owner is dirty. | Replay the prompt, tool or state callback to obtain an acknowledged save. |
| Script one response for every model request in `%ExAgent.Models.Test{script: [...]}`. Include the turn after a tool and the final output-tool call (usually `final_result`) with typed `:tool` output. | Script only the first tool call or send final text for a required output tool. The script cannot supply an extra turn after exhaustion. |
| Send stock ReqLLM wire tool arguments as a one-field object `{"arguments": {...}}`. Empty arguments use `{"arguments": {}}`. For logical `ToolCall` args and Elixir callbacks, use the inner map. | Dispatch any sibling of a rejected batch, guess missing JSON, or wrap an already decoded TestModel call. |
| Use `ollama:`, `vllm:` or `lmstudio:` for local `:chat_tools_v1` routes with plain thinking and `:tool`/`:prompted` output (use `vllm:` + `base_url:` for llama.cpp). | Assume local `:chat_tools_v1` supports `:native` structured output or replays plain thinking in history. |
| On any stock ReqLLM route (live or Frame 3), complete JSON objects with unique keys and no stock argument error auto-retry envelope shape mismatches — spending `max_retries` per distinct function tool or `output_retries` once for a batch with an output tool. | Retry truncation, non-object or unparseable JSON, stock argument errors, observable duplicate keys, zero/exhausted budgets, or malformed envelopes in Frame 10/11. Some stock routes normalize duplicates before ExAgent can see them. |
| Derive namespace, actor, tool permissions and versioned bindings from authenticated host state. Apply ancestor limits to children. Use explicit allowlists via `Permissions.new!/1`. | Accept actor, scope, authority or a callable supplied by prompt, deferral, receipt or restored data. |
| Keep exact dispatch counters, qualified token/cost fields and lower-bound subtotals distinct. Use the content-free event/Telemetry projections at external boundaries. | Turn missing usage into zero or serialize live results, tools and model structs for logs. |
| Return `{:publish, tag, bus, signal}` from an actor handler, re-arm volatile resources on `:recovered`, and reconcile `:unconfirmed` webhook deliveries by signal ID. | Call `ExAgent.Coordination.Bus.publish/3` (candidate) inside `handle_signal/3`, store PIDs/refs/closures in actor checkpoints, or auto-retry an `:unconfirmed` webhook. |

## Durable operations

- Preserve the exact version 1 continuation reference, including `:version`,
  `:id`, `:record_id`, `:revision`, `:run_id` and any `:attempt_id`. To restore a
  legacy three-key reference, look up its authorized revision and verify the
  originating decision before scheduling delivery.
- Give each scope its own Jobs owner. Bind `Jobs.tools/2` to that owner.
  Route volatile job notices to the authorized `Conversations.via/2` address.
  Use `job_status` on the same scope to read the result.
- Use stable `Catalog` bindings with `Continuation.census/2` and
  `Continuation.adopt/4` when replacing an in-use definition version. Reconcile
  uncertain effects first. Bind the original admission key when reopening an
  owner after unconfirmed `Conversations.stop/3`.
- For PostgreSQL, `mix exagent.upgrade --yes` (candidate) generates the pinned
  host migration. Review, then apply with `mix ecto.migrate`. Unified version 1
  includes C7 run headers, keyed turn receipts, segmented snapshots,
  the pending timer index, Budget attribution and thresholds, and scheduled
  follow-ups. Unified version 2 adds `exagent_actor_checkpoints` for
  PostgreSQL-backed `ExAgent.Coordination.Actors.CheckpointStore` (candidate).
  Rebuild and verify run headers on each enrolled table with 2.x C7
  journals before enabling writers or Recovery. Opt into fragmented writes
  with `segments: true`. Retain the per-adapter helpers for historical migrations.
- Offer confirmed terminals to `Eval.Online`. For C7, bind the authorized source
  Store. For durable grading, bind the effective evaluator version with
  `Eval.Online.Durable` (candidate). Treat a confirmed cancellation and an
  uncertain cancellation as different evidence.
