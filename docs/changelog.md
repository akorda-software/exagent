# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project adheres
to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Target: **3.0.0**. This release changes published 2.x contracts: option
validation, error and outcome shapes, telemetry, MCP stdio defaults and some
persisted bindings and tool fingerprints. Grouped notes and a migration guide
will replace this list before publication.

- Generated chats display user text and assistant text in history. On a lost
  admission reply they retain the request ID and wait for a matching event.
  Hosts that generated the candidate chat earlier should port the updated
  `ChatLive.Show` handlers, render function and tests to their owned files.
- Fixture attempts allow 1,024 combined target and grading entries, including
  reused entries. Exceeding the limit preserves the prior recording. A judge
  fixture failure exits Mix eval with code 2 at every pass-rate threshold.
  Portable evaluation reports retain their v1 schema.
- Pending review items expose the execution's persisted expiration in
  milliseconds, or `nil` for an execution without expiration.

- **Phoenix chat generator** — Install optional Igniter in the host, run
  `mix exagent.install` and then `mix exagent.gen.live Chat` to generate
  owner-scoped LiveViews, host migrations and an Oban resume worker.
  Existing applications can adopt individual statements from
  `ExAgent.Store.Postgres.migration_sql/2` in Ecto migrations.
  `ExAgent.Models.ReqLLM.codec/0` restores the host-supplied adapter without
  serializing credentials. Existing Store records require no migration.

- **Local conversations** — Supervise `ExAgent.Conversations` for keyed lazy
  restore, attachment-aware idle eviction and OTP hibernation. Standalone
  Servers can opt in with a Store and finite `:idle_timeout`. Runtime v1 now
  returns integer `idle_ms` and `attachments`. Handle the new `:server_stopped`
  event and retain checkpoint conflicts on abort for reconciliation.

- **Changed** — Replace `kind: :unapproved` with `requires_approval: true`.
  Marked tools need a synchronous approval or a durable review even under an
  allow rule. Without either they are denied. Compose inventories with
  `ExAgent.Toolset`. Policies match the final names. Restore the same names,
  MCP remote mapping and approval flags when resuming existing runs.

- **Runtime inspection** — Server, Session and Jobs now summarize their state
  in OTP status and crash diagnostics. Migrate status scrapers to
  `ExAgent.Runtime.list/1`, `info/2` and `pending/2`. These read-only v1
  projections redact classified content on the originating node by default.
  Session accepts an opt-in bounded event buffer and Jobs accepts a namespace.

- **Security** — A continuation-backed Server checks the record identity and
  its confirmed conversation snapshot before starting or resuming a turn. A
  superseded Server cancels queued requests and exits. ETS and PostgreSQL
  now reject competing snapshot saves with `{:error, :superseded}`. Direct
  snapshot writers must advance the revision by one or retry the identical
  snapshot. Custom Stores can implement the same atomic check and advertise
  `snapshot_cas: true`. Existing stored versions remain readable.

- **Changed** — Composition and Flow return `%ExAgent.Coordination.Result{}`.
  Move transcript and branch reads to `steps`. Each step exposes its portable
  error and confirmed status. Terminal reads preserve the revision and return
  `{:workflow_failed, portable_error}`, `:cancelled` or `:expired` on error.
  Claimed, pending and uncertain records return `{:continuation_not_ready, state}`.
  Server resume now also reports the state as an atom. Frame10/11 validation feedback now includes ordered diagnostics and the omitted
  count within the 4096-byte error budget. Read new records with 3.0. Existing
  records retain their original validation feedback.

- **Changed** — Approvals and continuation administration (K6). Seven
  changes for a 2.x consumer:
  1. `decide(store, id, :approve | :deny, opts)` is gone: read the run's
     review inbox with `Continuation.pending/2` (it replaces the unpublished
     `pending_approvals/2`) and pass an item to `decide/4`. The ID form keeps
     only `:cancel` and `:expire`. `list_runs/2` entries report `:pending`
     (open approvals plus deferrals) instead of `:pending_approvals`.
  2. A denial no longer ends the run, also for pending 2.x records: the
     resumed call returns `:denied` with the reviewer's message (by default
     "The reviewer denied this tool call.") and the model continues. Use
     `:cancel` to stop a run. The `:denied` status is only read from 2.x
     records.
  3. Every mutation (`decide/4`, `supply_result/4`, `recover/3`,
     `reconcile/5`, `reconcile_model/5`, `retry_effect/4`,
     `acknowledge_history/3`) returns one `t:ExAgent.Continuation.admin_reply/0`,
     `%{status, revision, replayed, continuation, pending}`; `record` and
     `receipt` come only with `diagnostics: true`. Read `reply.status` and
     `reply.continuation` instead of `reply.record["execution"]["state"]`.
     `:approved` now means the last write was a decision or supplied result:
     after `recover` or `reconcile` a resumable run is `:ready`.
  4. `Server.decide/3` is `Server.decide/4` (`target` is an item of the new
     `Server.pending/1` or `:run` for `:cancel`/`:expire`); an item of another
     agent or namespace returns `{:error, :stale_request}` before any IO.
  5. `get/2` adds `:kind`, `:revision`, `:record_id`, `:run_id`, `:pending`
     and `:effects`, a typed projection of the journal without arguments
     (`effect_id`, `kind`, `run_id`, `call_id`, `tool_name`, `phase`, `state`,
     `status`, `args_source`). Read evidence there instead of from `record`,
     whose fields are not a contract.
  6. An unknown, duplicate or missing required option of an administrative
     call raises `ArgumentError` before any read or authorization; it
     previously returned an error tuple. Invalid reviewer values (decision,
     arguments, message, result) still return `{:error, reason}`.
  7. A lost reply of a write from an earlier run can no longer be replayed
     once `start` compacted its receipt: repeating it returns `:conflict`.
     Resolve it with `get/2`.

  Requests read by one `pending/2` call can be decided in any order: each
  binds its record, approval ID and payload hash instead of the whole
  revision, and a retry with the same item replays its receipt. A stale item
  returns `:stale_request`, another lifetime `:record_mismatch` and an item
  already decided `:decision_conflict`. Composition and Flow roots take the
  same administration: `:approve` or `:deny` (with a message) per call,
  `:cancel`, `:expire` and pruning of cancelled and expired roots; `reconcile`,
  `reconcile_model`, `retry_effect` and the other effect-recovery operations
  return `:unsupported_operation`, replacing
  `:unsupported_structural_operation`. Persisted formats keep their record,
  execution and frame versions; 2.0–2.3 records restore as before.

- **Added** — Rich reviewer decisions. `decide/4` takes `:approve`,
  `{:approve, args: map}` (an edit; pass the offered `ExAgent.Tool` as
  `:tool`), `:deny`, `{:deny, message: text}` (1 to 4096 bytes of UTF-8) or
  `:cancel`; `ApprovalRequest.decisions` lists what a request accepts
  (`[:approve, :edit, :deny]` for an agent, `[:approve, :deny]` for
  Composition and Flow), and anything else returns `:unsupported_decision`.
  An edit is checked against the tool's name and schema fingerprint
  (`:tool_mismatch`), its validation, JSON normalization and
  `max_payload_bytes` (`{:invalid_args, errors}`), persisted with its digest
  and bound to the effect intent; arguments equal to the model's are a plain
  approval. The resumed call runs the edited arguments once; the model's tool
  call in the history is not rewritten. `authorize` sees `:edit` separately
  from `:approve`, and its target adds `:original_args`, `:args`, `:message`
  and `:result`. The one-shot `:approve` callback of `Permissions` accepts the
  same decisions, and `Permissions.resolve/3` returns `{:allow, args}` and
  `{:deny, message}` as well. Edited arguments that fail validation when the
  run resumes fail it with `{:tool_approval_failed, name, {:invalid_args, _}}`
  and record the call `:not_executed`.

- **Added** — Deferred tool calls. A tool returns `{:defer, meta}` or
  `{:defer, meta, kind: :external | :input}` when its work continues outside
  the run. A durable agent run pauses; `pending/2` lists the call as an
  `%ExAgent.Continuation.DeferredCall{}` (`meta` is for the host, never the
  model) and `Continuation.supply_result/4` or `Server.supply_result/4`
  records `{:succeeded | :failed | :denied | :not_executed, content}` without
  running the callable again; then resume. A different result for the same
  call returns `:decision_conflict`. Cancelling an open `:external` deferral
  leaves the run `:uncertain` (its result can still be supplied); an `:input`
  deferral cancels cleanly. Without a durable `:continuation`, or in a
  delegated child, the call is `:unknown` and the run fails with
  `{:deferral_unsupported, name}`. Composition and Flow nodes do not support
  deferrals.

- **Changed** — Receipts are bounded per run instead of per lifetime. A run
  holds up to 1024 receipts; an agent `start` keeps only the last receipt of
  each of the 64 most recent earlier runs and rejects their run and
  continuation IDs (`:invalid_start`). A durable Server conversation no longer
  ends in `:receipt_limit`, and a 2.3 record at the old limit starts its next
  turn. Server events add `:deferred_result_supplied`; `:approval_decided`
  carries `action`, `approval_id`, `call_id` and `tool_name`, and
  `:approval_requested` the argument-free `pending` items. None of them
  carries arguments, messages, meta or results.

- **Changed** — Agent runs, resumes, stream terminals and agent run error partials
  return `%ExAgent.Result{}`. Match the struct or its fields. Use the message
  codec to export history. Progress snapshots with `:running` remain maps.
- **Added** — Tool-mode output unions accept schema modules, named
  `ExAgent.Output.tool/2` branches and optional `:text`. The selected tool name
  is in `result.output_name`. Rename application and skill tools beginning
  with `final_result` before upgrading. Existing single-schema checkpoints keep
  their tool name and fingerprint. Union checkpoints require the new reader.

- **Added** — `ExAgent.Fixture`, the `fixture:` run option and per-case Eval
  cassettes (`exagent.fixture` v1). The Mix task `exagent.eval` replays named
  suites with a live-model guard, exports JSON v1 or JUnit, and gates changes
  against a saved baseline. Replayed usage and cost originate in the recording.
- **Changed** — `Eval.judge/1` now requests reasoning followed by a final
  `VERDICT: PASS` or `VERDICT: FAIL` line. Update scripted reviewers or pass
  `reasoning: false` for the previous prompt and parser.

- **Changed** — `ExAgent.run_stream/3` yields typed `{type, data}` elements
  with explicit keys and ends with exactly one terminal, `{:result, result}`
  (also for a durable pause) or `{:error, %ExAgent.RunError{}}`. Before it:
  `:run_started` (`run_id`, `root_run_id`, `parent_run_id`, `attempt_id`),
  `:run_step_started`, `:text_delta` and `:thinking_delta` (`step`, `text`),
  `:model_response` (the effective response), `:tool_call_started` (the
  validated, authorized call), `:tool_call_finished` (one per executed call:
  `return`, `duration_ms`, `duration_measured`), `:approval_requested` and
  `:run_step_finished` with `outcome` `:continued`, `:retry`, `:succeeded`,
  `:paused` or `:failed`, also on failure and pause. `:tool_call_delta`
  previews appear only with the new run option `tool_call_deltas: true`.
  Delivery is synchronous backpressure for the run and its tool tasks: each
  hands over one element and waits for the next demand. Migrate:
  `{:delta, text}` becomes `{:text_delta, %{text: text}}`; keep a catch-all
  clause for the other elements, and match the terminal rather than assuming it
  is the second element. A run whose worker is killed ends with the terminal
  alone, without `:run_step_finished`.

- **Removed** — `ExAgent.Server.stream/3`: use
  `Server.send_message(server, prompt, stream_text: true)` and the Server's
  `:text_delta` events. `send_message/3` queues behind an active run or a
  pending continuation where `stream/3` returned `{:error, :busy}` or
  `{:error, :continuation_pending}`. The `deps.on_text_delta` and
  `deps.on_tool_call_delta` callbacks are no longer called (they are plain
  dependencies now): consume `run_stream/3` elements or Server events, with
  `tool_call_deltas: true` for argument previews. Delegation and composition
  leaves no longer accept `:on_event`.

- **Changed** — `ExAgent.Event` envelope version 2. Every event carries the
  lineage `run_id`, `parent_run_id` and `root_run_id` (a Server run is a root;
  `nil` outside a run). Run event payloads are `ExAgent.Event.payload/2` of the
  stream element, one shape per type: `:tool_call_started` carries `tool_name`,
  `tool_call_id` and `args`; `:tool_call_finished` carries `status` and
  `content` and no longer `success`; `:model_response` carries the effective
  response as `ExAgent.Message.to_json/1` (new); `:approval_requested`
  carries only `continuation` (its `attempt_id` is inside the reference);
  `:run_step_finished` is published for every step with `outcome`, not only on
  success.
  `:run_finished` and `:run_paused` (`result_payload/1`) drop `messages` and
  `steps` and keep `new_messages`: read the conversation with
  `Server.history/1`. Session events use the same envelope. Migrate: match
  `version: 2`, read lineage from the envelope and replace reads of
  `payload.messages`, `payload.steps`, `payload.success` and the
  `:approval_requested` `payload.attempt_id`.

- **Added** — `ExAgent.Event.strip_content/1` sets every content field
  (prompt, deltas, responses, tool arguments and results, outputs, new
  messages) to `nil`, and empties the payload of an unknown type.
  `Event.cursor/1` (`"emitter_id:seq"`), `Event.after?/2` and
  `ExAgent.Server.events_since/2` replay the events after a cursor from a
  bounded buffer, configured with the new Server option
  `event_buffer: [max_events: 1024, max_bytes: 524_288]` (the default; sizes
  are Erlang external term bytes) or `false`. A cursor of another emitter or
  older than the buffer returns `{:error, {:cursor_expired, current}}`.
  `ExAgent.RunContext` gains `:agent_name`.

- **Changed** — Telemetry carries no content. `[:exagent, :run, :start]` no
  longer has `:prompt`; every `[:exagent, :run, *]` event carries `:run_id`,
  `:root_run_id`, `:parent_run_id` and `:attempt_id`. `[:exagent, :tool, :stop]`
  adds `:run_id` and `:tool_call_id` (`:success` stays).
  `[:exagent, :compaction, :stop]` adds `:agent`. New
  `[:exagent, :model, :request, :start | :stop | :exception]`, one start and
  one stop or exception per model request (output retries included), with
  token measurements (`:input_tokens`, `:output_tokens`, `:cache_read_tokens`,
  `:cache_write_tokens`, `:reasoning_tokens`) only for the dimensions the
  provider reported: an unknown dimension is absent, never zero. Migrate:
  handlers that read `metadata.prompt` must read the prompt from the
  application or from `:run_started` events.

- **Changed** — OpenTelemetry profile `exagent.gen_ai.v2`, pinned to
  `open-telemetry/semantic-conventions-genai` commit
  `371eb36a5258cfef7d80328755d5ef65251c2145` and recorded as
  `exagent.gen_ai.revision`, with no dual emission of the v1 names. Spans are
  `invoke_agent {agent}`, `chat {model}` (kind client) and
  `execute_tool {tool}` instead of `exagent.run`, `exagent.model` and
  `exagent.tool`, with `gen_ai.operation.name`, `gen_ai.agent.name`,
  `gen_ai.conversation.id`, `gen_ai.request.stream`,
  `gen_ai.response.finish_reasons`, `gen_ai.tool.name`, `gen_ai.tool.call.id`
  and `gen_ai.tool.type`; `exagent.usage.reasoning_tokens` becomes
  `gen_ai.usage.reasoning.output_tokens`. Opt-in content uses the redactor
  fields `:system_instructions`, `:input_messages`, `:output_messages`,
  `:tool_arguments` and `:tool_result` instead of `:input` and `:output`, and
  the attributes `gen_ai.system_instructions`, `gen_ai.input.messages`,
  `gen_ai.output.messages`, `gen_ai.tool.call.arguments` and
  `gen_ai.tool.call.result` instead of `exagent.content.*`. The redactor
  receives and returns data in the semconv message schema
  (`%{"role" => _, "parts" => [...]}`), exported as JSON; a result outside the
  schema drops the field. Up to three content fields fit per span. Migrate:
  rewrite trace queries on the span names, `exagent.content.*` and the
  reasoning attribute, and redactors that matched `:input`/`:output` or
  returned a binary.

- **Changed** — Stable workflow API. Use the direct values of `new/1` and `binding/1`,
  and `steps:` in Flow. Invalid workflow configuration raises `ArgumentError` before Store IO.
  Input, select and merge callbacks return `{:ok, value} | {:error, reason}`.
  Adapt in-flight 2.x selectors and merges without bumping their versions to preserve
  the binding. Match live callback failures by phase and terminal Flow reads with
  `{:workflow_failed, portable_error}`. Supply `:step` when grading workflow histories.

- **Changed** — Multi-provider models (`ExAgent.Models.ReqLLM`).
  `ExAgent.new(model: "anthropic:claude-sonnet-5-5", tools: tools)` runs tools
  and streaming: the one-line form reads the provider key on each request
  through `ReqLLM.Keys` and never stores it, while `Models.ReqLLM.new/1` and
  `Model.resolve/2` still never read the environment. One `profile:` option
  (`:auto` by default) replaces `tool_profile:` and `output_profile:`; it is
  selected from the provider and the catalogue's wire surface, never the model
  name, and stored: `:chat_tools_v1`, `:openrouter_chat_tools_v1`, the new
  `:openai_responses_v1` and `:anthropic_messages_v1`, or `:text_v1`
  (`:gemini_v1` is reserved for 3.1; Google stays text). An explicit profile
  that contradicts the catalogue, tools on `:text_v1` and `output_mode:
  :native` outside OpenAI Chat/Responses raise `ArgumentError` in `new/1`.
  `reasoning_mode` is `:disabled | :enabled` (resolved from the catalogue when
  omitted and always stored) and `reasoning_effort` a string. Anthropic
  replays signed and redacted thinking byte for byte and never forces a tool
  choice with thinking; a thinking budget that does not fit `max_tokens`
  rejects with `{:unsupported, :thinking_budget}`. Responses is stateless
  (`store: false`, encrypted reasoning replayed, no `previous_response_id`),
  sends `max_tokens` as `max_completion_tokens` (at least 16) and treats any
  status other than `completed` as incomplete, so no tool runs. Streaming emits
  `{:thinking_delta, text}`. `total_timeout` defaults to 120,000 ms in both
  modes (1..300,000) and no longer inherits `config :req_llm`. One continuation
  rule for every profile: a response is native when its continuation matches,
  a text-only response without one is accepted, anything else is
  `{:continuation_mismatch, :target | :routing | :mode}` unless
  `foreign_history: :portable`; Fallback skips all three. `ModelProfile` keeps
  `supports_tools`, `supports_json_schema_output` and `accounting_quality`;
  `output_mode` loses `:prompted` and `:auto`. Persisted: responses write
  continuation v5 (adds `profile`, effort and typed `reasoning` items) and runs
  bind ReqLLM and Fallback binding v2; v1–v4 continuations and v1 bindings
  written by 2.x are still read, and 2.x cannot read 3.0 records (no
  downgrade). Migrate: drop `tool_profile:`/`output_profile:` or pass
  `profile:`; `reasoning_mode: :none` → `:disabled`; `reasoning_effort:
  :medium` → `"medium"`; set `total_timeout` for buffered calls longer than
  120 s; remove the retired `ModelProfile` fields from custom models; pass
  `foreign_history: :portable` for histories with tool calls but no
  continuation (for example from `Models.Test`). OpenAI IDs that stock routes
  to Responses (`gpt-4o`, `gpt-4.1`, `gpt-5`, o-series) now select
  `:openai_responses_v1`; continue a 2.x text conversation on them with
  `profile: :text_v1`. See `guides/migration.md`.

- **Changed** — Capability v2 (`ExAgent.Capability`). Every callback is
  optional and hooks act on one phase: `before_model_request(cap, req, ctx)`,
  `after_model_request(cap, response, req, ctx)`,
  `on_model_request_error(cap, reason, req, ctx)` (observer of
  `{:model_request_failed, _}`), `before_tool_call(cap, call, ctx)` and
  `after_tool_call(cap, return, call, ctx)`, each returning `{:ok, value}` or
  `{:error, reason}`. Model hooks receive the new public
  `ExAgent.ModelRequest` instead of the run state: `messages`, `tools`,
  `settings` and `model` are writable; `history`, `inventory`, `output`,
  `step` and `final_step` are read-only, and counters are no longer visible.
  `before_*` hooks run in list order and `after_*`/`on_*_error` hooks in
  reverse. A hook that changes a read-only field (call identity, response
  usage or finish reason, a return's status), offers a tool outside the
  inventory, returns an invalid value or raises fails the run with
  `{:capability_failed, module, hook, reason}`, which replaces
  `{:tool_hook_failed, name, reason}` and `:tool_call_identity_changed`;
  2.x silently kept the original value instead. Permissions and approvals
  decide on the effective call after every `before_tool_call`. Migrate:
  rename `before_tool_execute/3` to `before_tool_call/3` (arguments
  `cap, call, ctx`) and `after_tool_execute/4` to `after_tool_call/4`
  (`cap, return, call, ctx`), read `req.*`/`ctx.*` instead of the state,
  return `{:ok, value}`, and list `Tool.OutputLimit` **before** capabilities
  whose `after_tool_call/4` needs the full result. `use ExAgent.Capability`
  raises `CompileError` for a 2.x hook and `ExAgent.new/1` raises
  `ArgumentError` for a module that exports one.

- **Added** — Capability packages: `tools/1`, `settings/1` and
  `instructions/2`. `ExAgent.new/1` resolves the agent's `:tools` followed by
  each capability's `tools/1` into `agent.tools`; an identical tool is kept
  once and another tool with the same name raises `ArgumentError`. Capability
  tools are authorized, validated, persisted and resumed like the agent's
  own. Settings precedence is capabilities < agent < run < hook.
  `instructions/2` is evaluated once per run attempt and enters the request
  projection as system parts after the first request's instructions, never
  the history or `new_messages`. `ExAgent.RunContext` gains `:deadline`.
  `Tool.Search` and `Skills.Gate` contribute their tools this way: remove
  `Search.tools(search)` from `:tools` (harmless if kept: it is identical),
  and use `Skills.capabilities(skills, opts)` instead of
  `Skills.tools/2` plus `Skills.capabilities/1`. Persisted records are
  unchanged: tool fingerprints use the same `definition/1`, and the persisted
  tool evidence code stays `"tool_hook_failed"`. One persisted value changes:
  a tool hook that changed the call identity was stored as `"runtime_error"`
  and is now `"tool_hook_failed"`, like every `{:capability_failed, _, _, _}`
  of a tool; readers accept both codes.

- **Changed** — Capability v2 at durable and composed boundaries (K4 review).
  An agent continuation's frame `settings` now hold the run's settings, where
  every request starts; a request's own settings, which a hook may change,
  stay in its persisted request data and a persisted retry sends those.
  Resume restores the run's settings from the record, so later requests
  start from the same settings as a run that never paused; the run-level
  `model_settings` given to `resume` do not replace them, as in 2.x. The
  record format is unchanged and 2.0–2.3 records restore as before; a 2.3
  reader refuses a persisted retry whose settings a hook changed
  (`:retry_model_request_changed`), so do not mix versions during a
  deployment. A durable `Composition` or `Flow` step (frames 10/11) whose
  capability projects the request messages (`instructions/2`, compaction)
  now fails with `{:unsupported, :composition_request_projection}`, and one
  that offers other tools or settings than the step's earlier requests (for
  example `Tool.Search`) with `{:unsupported, :composition_request_change}`,
  both before the model intent is written and without model IO; before, the
  write was rejected as `{:invalid_record, _}`. Observing hooks are
  unaffected. `Composition.new/1`, `Flow.new/1`, `Coordination.delegation_tool/2`
  and durable delegation builders now apply the 2.x hook guard and the
  inventory check of `ExAgent.new/1` to an agent updated with
  `%{agent | capabilities: ...}`, raising `ArgumentError` (a builder result
  fails the call before the child runs). A hook may re-offer the struct a
  capability contributed through `tools/1`, and the `settings` a hook returns
  must be what `ExAgent.ModelSettings.new/1` builds, otherwise
  `{:capability_failed, mod, :before_model_request, {:invalid_field, :settings}}`.
  A `model` chosen by a hook carries over to later requests, because the
  struct holds the model's state.

- **Changed** — Compaction v2: `compact(messages, opts, ctx)` with
  `ctx = %{deadline, params, run_id, step}` and an optional `validate/1`.
  `ExAgent.Compaction.capability(compactor, opts)` checks `opts` at
  construction with the compactor's optional `validate/1`, raising
  `ArgumentError` when it fails (`Compaction.Summary` rejects unknown,
  duplicate or invalid options; a compactor without `validate/1` receives its
  options unchecked), and replaces
  `Compaction.Summary.capability/1`; `%Compaction.Capability{}` is private
  and `Summary.compact/2` is now `compact/3`. A failure still keeps the
  incoming projection and the run continues, but is now reported by the new
  `[:exagent, :compaction, :stop]` telemetry event with `status: :error`.

- **Changed** — Tool callbacks follow one closed result contract,
  `t:ExAgent.Tool.result/0`: a value, `{:ok, value}`,
  `{:ok, value, %Usage{}}`, `{:tool_error, message}`,
  `{:tool_error, message, %Usage{}}`, `{:retry, message}`, `{:error, reason}`
  or `{:unknown, reason}`. Anything else now records `:unknown` and fails the
  run with `{:invalid_tool_result, name, :unsupported_return}`. A bare `:error`
  was previously a successful value; other tuples, including a three-element
  `{:ok, value, other}` without a `Usage`, failed with
  `{:invalid_tool_result, name, json_errors}`; a `{:retry, _}` whose message is
  not a UTF-8 string was a retry. A usage reported with an invalid
  `{:tool_error, _, %Usage{}}` is still counted. Background job functions
  follow the same contract, and a job failure reason that holds maps or lists
  reaches the model as `:details_withheld`. Fix the return in the tool.

- **Added** — `{:tool_error, message}` and `{:tool_error, message, %Usage{}}`
  report a confirmed, final tool outcome the model can act on, with the new
  `ToolReturn` status `:tool_error`. The model sees the message as an error
  (ReqLLM sends the error flag to Anthropic and Bedrock; on OpenAI-compatible
  Chat the text is the only signal), the run continues, the call spends no
  `max_retries` and resets the tool's retry count, and a resumed continuation
  never runs it again. MCP `isError` replies, `ExAgent.Memory` command
  errors, `ExAgent.Skills` load and file errors and an unavailable
  `Tool.Advisor` use it, and in a job function it marks the job failed: Memory errors and the advisor note
  were `:succeeded`, MCP `isError` was `:failed` and ended the run, and Skills
  errors were `:validation_error` and spent retries. Add `:tool_error` to any
  `case` over tool statuses (UIs, `Eval` checks). Direct
  `MCP.Client.call_tool/3` callers handle `{:tool_error, text}`. Return
  `{:tool_error, message}` where a tool returned `{:error, message}` meant for
  the model. A 2.x node rejects a continuation record holding `"tool_error"`,
  so do not run 2.x and 3.0 nodes against one Store during a rolling deploy.

- **Changed** — A fatal tool cause no longer enters the history or a provider
  request. A `:failed` return carries the fixed notice "The tool failed." and
  an `:unknown` return "The tool did not return a confirmed result.", also for
  delegated children and batch timeouts; the reason stays in
  `RunError.reason`, for example `{:tool_execution_failed, name, reason}`.
  Read diagnostics from the `RunError`, not the `ToolReturn` content.

- **Removed** — A returned `%ExAgent.ModelRetry{}` and
  `{:error, %ExAgent.ModelRetry{}}` as a retry, from tools and output
  validators. A tool now fails with
  `{:invalid_tool_result, name, :unsupported_return}` and a validator with
  `{:output_validation_failed, {:invalid_validator_result, _}}`. Return
  `{:retry, message}` or `raise ExAgent.ModelRetry`.

- **Changed** — With `ExAgent.Models.ReqLLM`, tool arguments that fail the
  tool's JSON Schema inside a well-formed `{"arguments": {...}}` envelope, and
  calls naming a tool the request did not offer, are correctable
  `:validation_error` returns with the JSON Schema errors or
  `{:unknown_tool, name}`, on every model adapter. Schema-invalid arguments
  were already corrected with the Test model and custom models; with ReqLLM
  they previously failed the request with `:invalid_tool_arguments`. An
  unknown tool previously failed the run with every adapter. A malformed
  envelope or invalid JSON is still fatal before any hook or effect.
  `before_tool_execute` hooks can now receive arguments that fail the schema;
  the effective arguments are validated after them. The history keeps the
  arguments the model sent. Set `max_retries: 0` on a tool to fail on the
  first invalid call without a second request. An unknown tool gets one
  correction (none in durable compositions).

- **Changed** — Typed output in tool mode checks `final_result` with JSON
  Schema before the changeset, as native mode did, so the changeset no longer
  casts a value the advertised schema rejects, such as `"7"` for an integer;
  the model receives a correction instead. `Tool.prepare/1` and the run error
  return `{:invalid_tool_schema, name, errors}`, naming the tool, instead of
  `{:invalid_tool_schema, errors}`. Update matches to the three-element tuple.

- **Changed** — Configuration errors use one boundary. Constructors and the
  run calls accept options only as a keyword list. Unknown, duplicate and
  missing required keys raise `ArgumentError` in one format that names the
  keys, never their values: `unknown or duplicate <label> options: [...]`,
  `missing required <label> options: [...]` or
  `invalid <label> option :key: expected ...`. `Tool.new/1`, `Judge`,
  `Tool.Advisor`, `Memory.tool/2`, `Models.Fallback`, `ModelSettings.new/1` and
  `Observability.OpenTelemetry.new/1` previously raised `KeyError` for some
  of these, and several messages changed, for example
  `duplicate Models.Fallback option: :models`. Match `ArgumentError` rather
  than the message text.

- **Changed** — `ExAgent.new/1` checks every value it can know without
  running: the `:output`/`:output_mode` combination, `:max_payload_bytes`
  and `:max_history_bytes`, `:usage_limits`, capabilities, `:model_settings`
  and `:observability`. It raises `ArgumentError` where a run used to fail with
  `{:invalid_usage_limit, field}`, `:invalid_retention_limits` or an output
  configuration error. `run/3`, `run_stream/3`, `resume/3` and
  `resume_stream/3` check the definition again, so an agent changed with a map
  update to an invalid value raises there too. Build definitions with
  `ExAgent.new/1` and fix the reported option.

- **Changed** — `run/3`, `run_stream/3`, `resume/3` and `resume_stream/3`
  check option values before any IO. An invalid `:permissions`, `:approve`,
  `:deadline`, `:max_concurrent_requests`, `:estimate_cost` arity,
  `:model_settings` or retention override raises `ArgumentError` instead of
  returning a `RunError` such as `:invalid_execution_scope_options`.
  `resume/3` without `:continuation` raises instead of returning
  `:invalid_continuation_configuration`. `RunError` now reports operational
  and runtime-only facts; the
  [catalogue](guides/models-and-limits.md#configuration-errors-and-run-failures)
  lists its reasons.

- **Changed** — Passing `:approve` together with `:continuation` raises
  `ArgumentError`. The callback was previously ignored, because a persisted
  continuation pauses every `:ask`. Decide those requests with
  `ExAgent.Continuation.decide/4`.

- **Removed** — The undocumented `:output_type` alias of `ExAgent.new/1`.
  Use `:output`; the struct field keeps its name.

- **Removed** — `:usage_limits` as a run option, with the
  `{:unsupported, {:run_option, :usage_limits}}` reason. It is now an
  unknown key. Set the limits on the agent passed to `run/3` or `resume/3`.

- **Changed** — `Eval.run/3` raises `ArgumentError` when two evaluators share
  a name, before any target runs. It previously logged a warning and pooled
  their scores under one name. Give each criterion a distinct `:name`.

- **Changed** — `Models.ReqLLM.new/1` checks option types and enumerations
  offline: `:model` is required, credentials are binaries, `:base_url`,
  `:total_timeout`, profiles, reasoning options, `:prompt_cache`,
  `:foreign_history`, `:provider_options` and `:http_options` are checked
  with `ArgumentError`. The checks before each request stay in place for
  structs updated after `new/1`.

- **Changed** — `Tool.OutputLimit.new/1`, `Tool.RepeatGuard.new/1` and
  `Models.Fallback.new/1` no longer accept a map or stream of options.
  Pass a keyword list.

- **Changed** — `ModelSettings.new/1` rejects unknown and duplicate fields
  and values of the wrong type with `ArgumentError`. `:timeout` accepts a
  positive integer or `:infinity`; a settings struct is returned unchanged.

- **Changed** — `Coordination.delegation_tool/2` checks the child's run
  option values and the continuation descriptor when the tool is built,
  with the same rules as `run/3`.

- **Changed** — `MCP.Client.start_link/1` validates keys per transport. An
  unknown or repeated key, a key of the other transport or a missing
  `:command`, `:url` or `:finch` raises `ArgumentError` before any process
  starts, instead of returning `{:error, {:invalid_option, key}}`. Invalid
  values raise as well; see the MCP error entry below.

- **Removed** — The undocumented stdio `:protocol_version` option of
  `MCP.Client` and its continuation binding. Stdio always uses
  `2024-11-05`, the value previously used by default.

- **Added** — `Compaction.Summary.capability/1` builds a validated
  compaction capability and raises `ArgumentError` for unknown options, a
  missing `:summarize` or invalid values. A hand-built
  `%Compaction.Capability{}` still works without validation.

- **Removed** — Continuation prototype formats that no published release
  wrote are no longer read or written: runtime Frame 1/2 and 4–9, abort
  frame 1, and lifetimes left open in Frame 7/8/9. Records written by
  2.0–2.3 (record 1/2, Frame 3 with its child node frames, Frame 10,
  Frame 11 and abort frame 2) still restore. A record in a removed format is
  rejected before any model or tool IO, with `:invalid_continuation_frame`
  for an agent record and `:invalid_record` for a composition record. Finish,
  cancel or delete such records with the pre-release build that wrote them.

- **Removed** — Atomic continuation records no longer accept the `:session`
  kind: `Store.load_record/3`, `Store.transition/5` and
  `Continuation.Record.key/1` return `{:error, :invalid_record_key}` for it.
  No release wrote such records. Key continuation records with `:agent`;
  session snapshots are unchanged.

- **Removed** — `ExAgent.Jobs` no longer serves callers or timers from 2.x.
  A 3.0 store does not accept the 2.x start, wait and list messages: a 2.x
  caller sending one receives `{:error, :unsupported_request}`. Remote
  `list/2` queries are now filtered by the store. Drain running jobs, then
  upgrade job stores and their clients together; do not hot-load 3.0 into a
  running store.

- **Removed** — Hot code upgrade from 2.x is not supported for live
  capabilities: `Tool.Search` no longer reads indexes built by 2.3.x, and
  `Memory.ETS` and Memory tools no longer accept state or closures created
  before an upgrade. Restart the node, or rebuild the capabilities with
  `Tool.Search.new/1` and `Memory.tool/2` and restart the Server.

- **Removed** — `MCP.Protocol.to_tool/3` ignores the non-standard
  `input_schema` key. A tool without `inputSchema` gets the default empty
  object schema. MCP servers must send `inputSchema`.

- **Removed** — `Eval.Report` no longer reads results or summaries saved by
  2.x, whose fields predate `token_coverage`, `known_cost_cents`,
  `run_status` and the grading error counts. Rerun the evaluation, or format
  saved 2.x reports with 2.x.

- **Removed** — `Model.resolve/2` no longer handles the `opencode:` and
  `zai:` shortcuts. Such strings go to `ReqLLM.model/1` like any other
  provider prefix, and an unknown one returns
  `{:error, :invalid_model_spec_or_options}`. Pass a model the ReqLLM
  catalogue knows, or an explicit model map with its endpoint and auth.

- **Removed** — `ExAgent.Models.Test` no longer has the `received` field.
  Record calls from a script function instead.

- **Changed** — `Server.start_link/1` and `Session.start_link/1` validate
  option values in the caller and raise `ArgumentError` naming the key,
  never its value. This covers invalid agents, IDs, namespaces, stores,
  metadata, limits, observability, PubSub, policies, participants, codecs
  and continuation settings. `{:error, {:restore_failed, reason}}` is now
  only returned for Store load, decode and snapshot failures. For example, an
  invalid participant ID no longer returns `:invalid_participants` inside
  `restore_failed`. Fix the reported option instead of matching
  `restore_failed`; under a supervisor the child fails to start with the
  exception.

- **Changed** — Each Server request function accepts only its own options and
  raises `ArgumentError` for any other. `chat/3` accepts the shared run
  options plus `:message_history`, `:timeout` and `:request_id`.
  `send_message/3`, `steer/3` and `stream/3` accept `:message_history` and
  `:request_id` but not `:timeout`, because admission does not wait for the
  run. `resume/2` accepts only `:timeout` beyond the shared options, so it keeps the
  run's original `request_id`. `:usage_limits` is no longer a Server
  request option, because every run that received it failed. Set
  `usage_limits` on the agent and remove options that do not apply.
  Server requests also validate option values in the caller, like
  `ExAgent.run/3`: an invalid `:max_concurrent_requests`, `:permissions` or
  `:approve` raises `ArgumentError` instead of returning a `RunError` with
  `:invalid_execution_scope_options` or `{:crashed, _}`. A Server started with
  `:continuation` raises for an `:approve` callback, because it persists
  `:ask` decisions for `decide/3`; the callback previously crashed the run.

- **Changed** — Server IO controls and Session mutations take a trailing
  keyword list whose only option is `:timeout`. Server has `abort/2`,
  `abort_run/3`, `set_model/3`, `reset/2` (5000 ms) and `checkpoint/2`
  (`:infinity`). Session has `join/3`, `leave/3`, `start/2`, `take_turn/4`,
  `update_state/4`, `end_turn/3`, `handoff/3`, `pause/2`, `resume/2` and
  `close/2` (5000 ms), and `checkpoint/2`, `complete_turn/5` and
  `reconcile_turn/4` (`:infinity`). Calls without options are unchanged.
  Pass `timeout:` when a slow Store needs a longer wait.

- **Changed** — Calls that end without a reply share one vocabulary across
  Server, Session, Jobs, `BoundedProcessor.shutdown/2` and
  `Observability.ReqLLM.Maintenance.stats/0`. `{:error, :unavailable}` means
  that no process had that pid or name and nothing was sent.
  `{:error, {:delivery_unconfirmed, request_id}}` means that a submission was
  sent without an admission reply. `{:error, :result_unconfirmed}` means that
  the effect may have happened. This changes several replies:
  - Server submissions now generate their ID before sending and return it in
    the tuple instead of a bare `:delivery_unconfirmed`.
  - A dead or unregistered Server or Session returns `:unavailable` instead
    of `:result_unconfirmed`.
  - `Server.continuation/1`, `Session.continuation/2`, `Jobs.status/2`,
    `Jobs.wait/3` and `Jobs.list/1,2` return `:unavailable` instead of
    exiting.
  - `Jobs.notify_server/2` returns `{:delivery_unconfirmed, job.id}`.
  - `BoundedProcessor.shutdown/2` returns `:result_unconfirmed` when a
    running instance does not reply.
  - `Maintenance.stats/0` returns `:unavailable` instead of `:not_running`.
  Repeat an `:unavailable` call as needed. For the other two replies, check
  the state, events or job with that ID before repeating the call.

- **Changed** — Server and Session report persistence with one shape:
  `%{mode: :disabled | :snapshot | :atomic, status: :confirmed | :unconfirmed,
  revision: revision, error: error}`. It appears in `health/1` and in event
  `persistence` payloads. An atomic Server continuation previously reported
  `dirty`, `record_revision` and `execution_status`. Without a Store, the
  former `status: :disabled` is now `mode: :disabled` with `status: :confirmed`.
  While a save is pending, every mutation returns
  `{:error, :checkpoint_pending}` in both modes, where snapshot mode
  previously repeated the `CheckpointError`. The operation whose save failed still
  returns the `CheckpointError`. `Server.checkpoint/2` returns `:ok` or
  `{:error, %CheckpointError{}}` and no longer exposes a replay flag.
  `health/1` no longer reports `continuation_abort_run_id`. Read
  `persistence.status` and `persistence.mode`, and match
  `:checkpoint_pending` where you matched a repeated `CheckpointError`.

- **Changed** — Each Session error now has a single meaning.
  `{:error, :not_a_participant}` is returned for an ID outside the roster,
  including `leave/3`, which returned `:not_found`, and turns, which returned
  `:not_your_turn`. `{:error, :not_your_turn}` is reserved for a member who
  cannot act now. A pending continuation binding returns
  `{:error, :continuation_pending}` instead of
  `{:session_continuation_pending, id, reason}`, and
  `health.continuation_blocked` reports `%{participant_id: id, reason: atom}`.
  `start/2` on an empty roster returns `{:error, :no_participants}` without
  events or a checkpoint. A policy with no turn to give at start returns
  `{:ok, :done}`. Update matches on these errors and use `health/1` for the
  pending participant.

- **Changed** — `Session.child_spec/1` uses `{:exagent_session, session_id}`
  as the child ID, generating a missing `:session_id` once, and
  `restart: :transient`. One supervisor can host several sessions, and a
  session stopped normally is no longer restarted. Use the new ID with
  `Supervisor.terminate_child/2` and `restart_child/2`.

- **Changed** — `Jobs.list/1,2` returns `{:ok, jobs}` instead of a bare list.
  A Jobs store replies `{:error, :unsupported_request}` to an unknown call
  instead of exiting. Match `{:ok, jobs}`.

- **Changed** — An agent continuation configuration accepts only its
  documented keys. These are `store`, `id`, `durability`, `definition`,
  `policy`, `model_ref`, `model_codec`, `expires_at`, `lease_ms`,
  `deadline_at`, `active_time_limit_ms`, `max_checkpoint_bytes` and
  `rehydrate_tools`. The model codec must have exactly `dump` and `load`.
  Other keys or values return `:invalid_continuation_configuration`. The
  Server's `:continuation` option also rejects `:store`, `:id` and the keys
  it sets for its own runs, raising `ArgumentError`. Remove extra keys; the
  Server supplies `store` and `id` from its own options.

- **Changed** — `Continuation.Record` and `Continuation.Checkpoint` are
  internal and hidden from the documentation, and the checkpoint token is
  opaque. The Store's atomic
  callbacks are no longer described as experimental. They are implemented
  only by the bundled ETS and PostgreSQL adapters, whose reducer is internal.
  A custom Store should implement the snapshot callbacks. Without
  `capabilities/1`, it reports `continuation: :none` and continuations refuse
  it. Do not call these modules directly; use `ExAgent.Continuation`.

- **Changed** — Integration recipes moved from `docs/development/` to
  `docs/guides/recipes/`, and their HexDocs pages keep their names. The Hex
  package no longer ships internal development records; it still ships the
  guides, the architecture overview and the examples.

- **Changed** — A terminal model response that is not usable ends the run
  with one reason for every model: `{:incomplete_response, finish_reason}`,
  where the finish is `:length`, `:content_filter`, `:unknown`, `:incomplete`
  or `:error`. The response is in `RunError.partial.pending_response` and never
  in `messages`. A custom model previously produced `{:max_tokens_exceeded,
  model}`, `{:content_filter, model}` or `{:incomplete_model_response, finish}`
  with the truncated response appended to the history, and ReqLLM produced
  `{:model_request_failed, %RequestError{reason: {:incomplete_response, f}}}`.
  The run now stops before `after_model_request` hooks, which can no longer
  replace the provider's finish reason, and the reason takes precedence over
  `:deadline_exceeded`. An adapter still reports this case as a
  `RequestError` with `reason: {:incomplete_response, f}` and the response in
  `partial_response`. The model span's outcome is `failed` for every
  incomplete finish. A response larger than `max_payload_bytes` keeps this
  reason for every model, with only its finish, usage and a `payload_omitted`
  marker in `pending_response`; a custom model's used to end with
  `{:retention_limit_exceeded, _}`. A stream whose text exceeds the bound
  before its terminal still ends with `{:retention_limit_exceeded, %{boundary:
  :stream}}`. Match `{:incomplete_response, _}` and read the response from
  `pending_response`.

- **Changed** — A model failure inside a run is always
  `{:model_request_failed, %ExAgent.RequestError{}}`, and `Model.request/4`
  and `Model.request_stream/4` return every error result as a `RequestError`.
  A bare reason from a custom model (`{:error, :busy}`), a result outside the
  callback contract (`{:invalid_model_result, value}`) and the stream
  dispatch failures `{:unsupported, :streaming}`, `:incomplete_stream` and
  `{:invalid_stream_event, event}` keep their reason inside a `RequestError`
  with `provider: nil`. The run and `Model.request_stream/4` also wrap an
  exception, a throw or an exit of the adapter; `Model.request/4` lets it
  propagate to its caller. A persisted run reports a failure of the model's
  continuation preflight (`validate_resume/4`, checked before resuming and
  before each request) with the same shape, also when every Fallback
  candidate reports a continuation mismatch; it used to end with the
  callback's own reason. Only `:model_continuation_preflight_required` and
  `:invalid_model_continuation_preflight` keep their reason.
  `ExAgent.Continuation.reconcile_model/5` still returns the callback's
  reason. Event and `RunError` message projections show a wrapped
  exception's module (`%{exception: "Elixir.RuntimeError"}`), never its
  message. An exhausted or invalid
  `Models.Test` script uses `provider: :test`, and Fallback's own failures
  (`{:invalid_option, field}`, `{:invalid_model_result, value}`, an empty
  stream) use `provider: :fallback`. A model identity that fails at admission
  is `%RequestError{reason: :invalid_model_identity}`. `RequestError.reason`
  is typed `term()`. Match `%RequestError{reason: reason}` instead of a bare
  reason after `:model_request_failed`.

- **Changed** — The continuation mismatch reasons of `Models.ReqLLM` are
  `{:continuation_mismatch, :target | :routing | :mode}` instead of
  `:continuation_target_mismatch`, `:continuation_routing_mismatch` and
  `:continuation_mode_mismatch`. `Models.Fallback` now skips a candidate for
  any of the three, without a request or retry, where it only skipped a target
  mismatch and ended the request for the other two. A custom candidate's
  `validate_resume/4` can return the same reason in a `RequestError` without
  status, transport or partial response to be skipped.

- **Changed** — Success is `:succeeded` in every public projection.
  `Composition` and `Flow` results and their `steps[].status` report
  `:succeeded` instead of `:completed`, and Flow `branches` and the outcomes
  passed to `merge/1` (also the default merge output) report `"succeeded"`
  instead of `"completed"`. A Flow result already persisted by 2.x keeps the
  `"completed"` it stored. `Eval` no longer accepts `:completed` as a run
  status. Persisted records and `Continuation.get/2` statuses are unchanged.
  Replace `:completed` and `"completed"` in matches on workflow results.

- **Changed** — `Server.abort/2` and `Server.abort_run/3` end the run with
  `RunError.reason` `:cancelled` instead of `:aborted`, the same reason as a
  stopped stream. The `:server_request_cancelled` event still identifies the
  cause. Match `:cancelled`.

- **Changed** — `ExAgent.RunError` is an exception, and `ExAgent.run!/3`
  raises the same `%RunError{reason, partial}` that `run/3` returns. Its
  message is the bounded projection of the reason, never the partial state.
  A run paused for a persisted approval raises the new `ExAgent.RunPaused`,
  whose `result` carries the `:continuation` reference for `resume/3`.
  `run/3` and `run_child/4` are specified as `{:error, RunError.t()}`. Rescue
  `ExAgent.RunError` and `ExAgent.RunPaused` instead of
  `ExAgent.UnexpectedModelBehavior`.

- **Removed** — `ExAgent.UnexpectedModelBehavior`. Exhausted retries are
  flat reasons: `{:output_retries_exhausted, error}` and
  `{:tool_retries_exhausted, tool_name, error}` instead of
  `{:unexpected_model_behavior, {...}}`. Persisted error codes are unchanged.

- **Removed** — The internal options `:on_event`, `:run_id`,
  `:prepend_instructions`, `:parent_context` and `:observability_operation`
  from `run/3`, `run_stream/3`, `resume/3`, `resume_stream/3` and
  `run_child/4`. They raise `ArgumentError` as unknown keys. A
  `parent_context` passed to `run/3` bypassed the guard of `run_child/4`.
  `run_child/4` now checks its options like `run/3` and raises for these keys
  and for `:execution_scope`, which it used to drop. Inside a durable run
  without a descriptor it returns
  `{:error, %RunError{reason: :continuation_child_descriptor_required}}`
  instead of the bare reason, also for a context whose `:continuation` was
  cleared: the execution scope records that a Writer journals the tree.
  Composition and Flow `:step_options` and the options a
  `:delegate_definitions` loader returns accept only the `run/3` options of a
  durable leaf (`:deps`, `:model_settings`, `:max_payload_bytes`,
  `:max_history_bytes`, `:on_progress`, `:permissions`, `:approve`,
  `:estimate_cost`, `:deadline`, `:max_concurrent_requests`) under the same
  value rules. `:on_event`, `:prepend_instructions`, `:permission_floor`,
  `:permission_floors` or an invalid value raise `ArgumentError` before opening
  a workflow record. Invalid loader options give `:invalid_delegation_definition` before admitting the child. Use `run_child/4` for nested runs, `Server` or `run_stream/3`
  for events and `:on_progress` for workflow steps.

- **Changed** — MCP stdio and Streamable HTTP share one error vocabulary.
  `start_link/1` raises `ArgumentError` naming the key for an invalid option
  value on both transports, including `:continuation_binding`, instead of
  returning `{:error, {:invalid_option, key}}`, `:invalid_http_configuration`
  or `:invalid_mcp_continuation_binding`; it returns `{:error, reason}` only for
  spawn, handshake and protocol binding failures. A JSON-RPC error on stdio
  returns `{:error, {:jsonrpc_error, code}}` like HTTP, from `call_tool/3`,
  `tools/1` and the handshake, instead of the server's error map. An
  unreadable HTTP reply returns `:invalid_jsonrpc` instead of
  `:invalid_jsonrpc_response`, unreadable HTTP tool content returns
  `:invalid_tool_result` instead of `:unsupported_tool_content`, and a reply
  that cannot be mapped returns `:invalid_tools` (discovery),
  `:invalid_tool_result` (tool call, unconfirmed for generated tools) or
  `:invalid_jsonrpc` instead of `{:invalid_response, exception}`. The stdio
  protocol profile is unchanged.

- **Fixed** — A fresh typed approval request with an edited tool name or
  arguments returns `{:error, :invalid_decision}` before authorization. An
  application could previously display an edited request and still approve
  the original stored arguments.

- **Fixed** — `Memory.Postgres.store/4` returns `{:error, :conflict}` when
  the expected version exceeds PostgreSQL's `bigint` range. Previously
  a direct replacement or deletion with such a token raised an encoding error.

- **Added** — `Memory.tool/2` accepts `overwrite_on_create: false` to reserve
  new file names without overwriting an existing file, including when two
  agents create the same path concurrently. The default still allows replacement.

- **Changed** — PostgreSQL now filters out reserved agent keys in the
  database when listing snapshots through an unscoped `ExAgent.Store`.
  The Repo receives only candidate legacy agent rows.

- **Fixed** — Listing agent snapshots in an ETS namespace now selects
  candidate keys before loading snapshots. An unrelated namespace's large
  histories no longer incur JSON decoding, and a damaged value in that
  namespace can no longer interrupt the listing.
  Listing through `ExAgent.Store` without a namespace also skips reserved
  physical keys before reading their values.

- **Added** — `ExAgent.Jobs.list/2` accepts a single `:status` and a
  non-negative `:limit` for host queries. The store returns only matching
  jobs, newest first, locally and across nodes.

- **Fixed** — A failing model checkpoint codec now returns a capture or
  restore error even if it throws or exits. A failed initial capture leaves
  the writer available and releases the uncommitted delegate's run ID.
  Malformed dump returns report `:model_state_not_persistable`. A load
  exception reports `:model_state_not_restorable`, including on paths that
  previously classified a valid frame as invalid.

- **Fixed** — If a custom model's `system/1` or `model_name/1` raises, throws
  or exits during run admission, the caller receives
  `{:model_request_failed, :invalid_model_identity}`. A persisted step can
  retry with the same writer. Root runs and streams previously included
  the adapter's exception or thrown term in an `:execution_failed` reason.

- **Fixed** — Agent runs reject a malformed Fallback group before counting a
  model request. Buffered runs and streams now report
  `{:model_request_failed, {:invalid_option, field}}` even when the primary
  candidate is invalid or the list is empty or improper. Attaching a step
  with such a group returns an error to the continuation writer's caller.

- **Fixed** — Fallback validates the mandatory model callbacks of every
  candidate before sending a request. An unresolved catalogue entry could
  previously raise `UndefinedFunctionError` after the primary had already
  been called. Resolve `LLMDB.Model` entries with `ExAgent.Model.resolve/2`.
  A candidate returning an unusable model struct with a provider error
  now ends the request with that error and the last usable group state.

- **Fixed** — Fallback stops candidate selection when the shared request
  deadline expires, including inside nested groups. An expired request
  previously could run every compatibility check and report a history
  mismatch. It now returns a total timeout or the last dispatched error.

- **Breaking change** — `Tool.OutputLimit` omits an oversized `:on_truncate` hint
  and gives its space back to the preview. Earlier versions displayed the
  prefix of the hint, which could turn a recovery ID into an unusable key.
  Hosts relying on a visible prefix should return a concise, complete hint.

- **Added** — `Tool.RepeatGuard` and `Tool.OutputLimit` accept
  `tools: {:except, names}` to apply to every other tool, including tools
  added to the inventory later. Applications that inspect the `tools`
  field can now encounter this tuple. Use the earlier list form before
  rolling back to a version that predates exclusions.

- **Changed** — RepeatGuard's projected warning identifies the latest
  matching tool call by position when a batch uses the same tool with
  different arguments. In-flight conversations that reconstruct an
  ambiguous warning on upgrade can see the new wording in their request prefix.

- **Fixed** — Tool search recognizes keywords across Unicode camelCase
  boundaries and keeps combining marks in words such as `खोज`. Rebuild
  long-lived search capabilities on upgrade to index their catalogues
  with these rules. A shortened search result can yield different matches
  when its original query is replayed.

- **Performance** — Background jobs enforce `:max_finished` using the counts
  of all tracked jobs and of jobs still running. This avoids traversing the
  full completion queue for each job when retaining large histories.

- **Fixed** — Background jobs now report `:timeout` when the worker finishes
  preparing its result at or after the deadline, even when the process
  responsible for stopping the job runs late.

- **Added** — `Memory.preload/3` accepts `:priority_paths` to place selected
  notes first in the agent's initial context. These files share the same
  byte budget as the rest of the scope.

- **Added** — A paused Eval result exposes its logical `continuation_id`
  even when grading times out or exits. A host can locate the pending
  approval in its scoped Store using the ID from the attempt.

- **Added** — Eval reports expose `summary.request_coverage` for the model
  request subtotal, and `summary.tool_calls` with `summary.tool_call_coverage`
  for tool-call reservations. CI can distinguish explicit zeros from
  missing counts for each metric, including in partial results from failed runs.

- **Performance** — The ETS and Postgres stores decode a snapshot's outer JSON
  object once when loading it or checking it before a save. Long conversations
  and sessions with large shared state benefit on both paths.

- **Fixed** — The ETS and Postgres snapshot stores now check that their reader
  can load a candidate before replacing the previous checkpoint. This protects
  agent histories, timestamps that overflow when converted to UTC, and legacy
  session snapshots that fail validation after normalization. Invalid candidate
  data is reported before checking for an existing atomic record. A custom
  session policy returning an invalid snapshot version now fails checkpoint
  construction for every store. Callers that inspect `CheckpointError.reason`
  receive the checkpoint constructor's `{:exception, %ArgumentError{}}`.
  Correct the policy and retry the pending save
  with `Session.checkpoint/2`.

- **Performance** — Reading an agent snapshot in a continuation record reuses
  the serialized message history after the snapshot codec has validated it.
  This reduces the cost of reading long conversations, including while an
  execution is waiting for approval.

- **Fixed** — Composition and Flow validate each direct step agent's
  `usage_limits` before opening or claiming a run, including unselected
  branches and reads of completed workflows. Invalid limits previously could
  terminate the Writer and its caller after an earlier step had executed.
  A durable delegate loader that supplies invalid limits now returns a run
  error before the child is attached. Use `nil` for no extra restriction or a
  valid `ExAgent.UsageLimits` struct. A zero request limit is a valid quota.

- **Added** — `Eval.judge/1` accepts `step: "id"` to grade the workflow's
  final answer against a direct step's retained messages. Each evaluator can
  select its own evidence on the same target run.

- **Fixed** — Composition and Flow now reject invalid `max_history_bytes` or
  `max_payload_bytes` on any direct step before opening or claiming the run.
  Previously, an earlier step could execute tools, or a router could complete
  by selecting a different branch. This also applies when rereading a completed
  run through `resume/3`. Correct the agent default or supply a valid override
  for that step, then reuse the same ID or current reference.

- **Changed** — For a confirmed Flow selector or merge failure,
  `RunError.partial.error_phase` now reports `:select` or `:merge`, including on
  terminal resume. Hosts matching this field exhaustively should handle both.
- **Fixed** — New Flow records describe the selector or merge failure in their
  portable diagnostic. They previously attributed these failures to a tool
  batch, even when the workflow had called no tools.

- **Added** — `Eval.tool_called/2` accepts `step: "id"` to score calls in the
  retained history of a single Composition step or Flow branch. The option
  works with the existing argument, status and count filters.

- **Fixed** — A completed Composition or Flow now preserves the token coverage
  and price recorded for each operation in its version 2 scope ledger. A known
  total can coexist with partial token usage. Eval reports retain the same
  price and directional coverage. Reading an existing completed record through
  `resume/3` applies the correction without running its steps again.

- **Fixed** — Eval retains `:completed` in `run_status` when a function target
  returns the result of a finished Composition or Flow. Earlier reports stored
  `nil`, which is indistinguishable from a target that omitted its status.

- **Performance** — A successful Flow branch now sends a small completion
  message to its coordinator. The coordinator reads the branch output from
  the journal, avoiding a copy of the branch's model state and message history.

- **Fixed** — While waiting for branches, `Flow.run/3` and `Flow.resume/3`
  could consume a completion message from another job in the caller's
  mailbox. Branch replies now identify their execution attempt.

- **Fixed** — Passing a Flow definition to `Composition.run/3` or
  `Composition.resume/3` returns a run error with reason
  `:invalid_composition_definition` before accessing the Store. Previously
  the sequence runner could claim the continuation ID and then reject the
  first branch. A fresh call to `Flow.run/3` can now use that ID immediately.

- **Added** — Eval reports expose `summary.grading_error_runs`, the number
  of target attempts affected by a grading error. Several grader failures
  on the same attempt count once. `summary.errors` counts target failures.
- **Changed** — The first line of `Eval.Report.format/1` labels target errors
  explicitly and shows the number of attempts with grading errors when
  positive. CI scripts that parse the old `N errors` text can read the
  summary fields directly.

- **Fixed** — Eval preserves a complete input or output token count when a
  successful run reports incomplete coverage only for the other direction.
  Previously both directions appeared partial in the result and suite
  summary. Saved reports retain their original labels.

- **Changed** — `CostGuard.estimator/1` raises `ArgumentError` when its
  pricing map contains an unrecognized key. A misspelled rate previously
  lowered the amount counted toward an estimated budget. For catalog rows,
  pass just `:input_per_1k_cents` and `:output_per_1k_cents` after converting
  the catalog's units. For JSON, map the supported field names explicitly to
  those atoms. Omit a rate or pass `nil` to indicate that its price is unknown.

- **Fixed** — An estimated budget now includes updated token counts when a
  model stream omits a previously reported direction from a later cumulative
  usage report. Previously the old price could allow a tool to run after the
  updated subtotal reached the budget. A host estimator receives the earlier
  count with partial coverage and the newly reported count with its own
  coverage. Existing checkpoints keep their recorded prices.

- **Fixed** — New Eval reports exclude a run's input or output count from
  the suite subtotal when that dimension has `:unknown` coverage. Individual
  results retain the original count. Formatting a saved summary uses its
  stored subtotals.

- **Changed** — Hosts can pass `{:partial, cents}` and `:unknown` to
  `UsageLimits.check_before_request/4`. An estimated monetary limit now
  compares the numeric subtotal and allows an unknown price subject to the
  remaining limits. Previously both forms could produce a spurious budget
  error. Negative prices and malformed quotes return `:invalid_cost_estimate`
  as the error reason.

- **Changed** — `CostGuard.estimator/1` returns `{:partial, cents}` when
  only part of the usage can be priced. This includes a missing rate for one
  used direction and token counts explicitly marked partial, even when the
  subtotal is zero. Previously the former returned `:unknown` and the latter
  could return a number that a host accepted as the full price. A count marked
  unavailable yields `:unknown`, including when recalculating from legacy
  history that lacks accounting metadata. Previously saved prices retain their
  recorded coverage. Custom `estimate_cost` callbacks can return the same tuple.
  Direct callers and wrappers should handle it alongside numbers and `:unknown`,
  preserving the tag when adjusting the amount.

- **Changed** — `Models.Fallback.new/1` raises `ArgumentError` if an option
  appears twice. Previously the last value selected the candidate list or
  retry policy. If you concatenate defaults and overrides, use
  `Keyword.merge(defaults, overrides)` with one entry per key in each list.

- **Fixed** — `Models.Fallback` counts time spent in synchronous retry
  telemetry toward the scheduled backoff. Previously a slow handler could
  make a retry miss its deadline even after the provider's minimum wait
  had elapsed.

- **Fixed** — When an earlier Fallback attempt failed without reporting usage,
  `RequestError.partial_response.usage` now preserves the last attempt's tokens
  and cost subtotal with partial coverage. Previously callers could read that
  subtotal as the full cost in both buffered and streaming errors.

- **Fixed** — When a failed adapter returns updated model state,
  `Models.Fallback` runs that state's optional continuation preflight before
  sending a retry. Previously it could send the history to a candidate that
  would reject it. A target mismatch moves on to the next candidate and a
  terminal preflight error ends the request. This also applies to streaming.

- **Performance** — `Tool.OutputLimit` measures structured tool results as
  JSON iodata. Results that fit their byte limit keep their original value
  without allocating a contiguous copy of the encoded JSON in the hook.

- **Fixed** — On a miss, `Tool.Search` labels its list of suggested names
  as partial when the catalogue exceeds 200 tools. Queries with no searchable
  keywords now skip scoring after checking for exact names.

- **Performance** — Exact-name queries in `ExAgent.Tool.Search` stop scanning
  once the result limit is reached or every requested name has been found.
  Matches retain catalogue order.

- **Changed** — `Eval.run/3` rejects malformed case structs before executing
  any attempt. Previously an invalid name could prevent formatting a finished
  report, and malformed options could reach a function target or produce
  per-attempt errors. When building cases by hand, use a binary name, map
  metadata and a keyword list for `:run_opts`. Function targets can still
  use custom or repeated atom keys.

- **Fixed** — Case-insensitive `Eval.equals/1` and `Eval.contains/1` now
  match Unicode case variants such as `Straße` and `STRASSE`, and the two
  lowercase forms of Greek sigma. Regrade affected baselines with the same
  package version before comparing pass rates.

- **Fixed** — Reviewer and advisor transcripts now mark model response parts
  omitted during retention. Previously an imported response with all its parts
  omitted disappeared from the transcript. Visible text and tool calls still
  appear when only usage details were omitted.

- **Fixed** — `Eval.tool_called/2` could certify zero calls from an imported
  history whose model response parts had been omitted. It now treats the
  visible count as a lower bound and records a grading error when that bound
  cannot decide the criterion. A visible match still establishes presence.
  Usage-only omissions and omitted tool result content preserve call counts.

- **Changed** — `Eval.run/3` raises `ArgumentError` before running any
  cases if an evaluator struct has an invalid name, callback or threshold.
  Previously a negative threshold could turn every negative grade into a
  pass and make a candidate appear to improve. When updating an evaluator,
  keep its threshold numeric and within the inclusive range 0 to 1.

- **Changed** — When evaluating an `ExAgent` target, `Eval.run/3` checks
  the merged run options of every case before making model requests.
  Unknown or duplicate effective keys and malformed message history raise
  `ArgumentError` naming the case. Previously these configuration mistakes
  counted as failed attempts and other cases could incur costs. Function
  targets keep their own option contract.

- **Fixed** — `Jobs.agent_tool/1` checks child run option names, duplicates
  and message history before submitting work. Invalid static options raise
  `ArgumentError` at construction. If the options callback returns malformed
  data, the tool reports `"not_started"` without a job ID. Previously these
  cases could create a job that failed before the child's first request.

- **Fixed** — `Jobs.background/2` raises `ArgumentError` when the original
  tool's callback and `:takes_ctx` disagree. Previously the wrapper could
  submit a job that failed on invocation, or run a one-argument callback
  with an invalid flag. Use `takes_ctx: true` for `fn ctx, args -> ... end`
  and `takes_ctx: false` for `fn args -> ... end`.

- **Fixed** — A successful background job could be reported as failed when
  its JSON encoder threw or exited. `Jobs.wait/3`, `job_status` and
  completion notifications now report success with the bounded inspect
  representation already used when encoding raises.

- **Changed** — Session sets the existing `Event.participant_id` on member
  joins, departures, shared-state updates and turn changes. A turn change
  identifies the incoming participant. Previously subscribers had to read
  the ID from the payload, where it remains available for older producers.
  Integer and string IDs retain their types.

- **Fixed** — A JSON encoder throwing or exiting while the Server prepares a
  terminal event could stop the conversation after a confirmed checkpoint
  and leave `chat/3` reporting `:result_unconfirmed`. The caller now receives
  its original result. The event substitutes the existing serialization
  error marker for an unencodable output. Binary output with invalid UTF-8
  also leaves `payload.output_text` as `nil` so the event can be encoded.

- **Performance** — Starting a Session with a long explicit `:initiative`
  order no longer scans the entire preferred list for each participant.
  Omitted members still follow in their original roster order.

- **Fixed** — Built-in Session turn policies now use the same exact ID
  comparison as the roster. In a session without a Store, `1` and `1.0`
  have separate turns. Previously a worker could be skipped or the current
  participant could get a second turn when another left. An explicitly
  configured `supervisor: false` now selects the participant with that ID.
  Omit the option or pass `nil` to select the first participant.

- **Changed** — A stored Session now restores its confirmed membership
  when the original startup options still name an unbound participant who
  has left. Previously the replacement failed with `:snapshot_roster_mismatch`,
  which could exhaust the supervisor's restart limit. A surplus unbound
  ID in the startup options is ignored. Hosts that require an exact roster
  can compare IDs and kinds with `Session.participants/1` after startup.
  Use `Session.join/2` for an intended addition. A kind mismatch or a
  binding for an absent member still prevents restore.

- **Fixed** — When a Session shared-state codec returns data that fails
  JSON conversion, `CheckpointError.reason` now carries the same fixed
  `ArgumentError` as a failing `encode/1` callback. Hosts that matched
  Jason exceptions or thrown terms can handle the checkpoint error and
  retry saving with `Session.checkpoint/2`. The error's `result` retains
  the outcome of the turn.

- **Changed** — With a Store, Server and Session require `:metadata` to
  encode as a JSON object at startup. An invalid value raises
  `ArgumentError` for `:metadata` in the caller, before the first Store
  read or turn. Wrap scalar or list metadata in a map and replace values
  such as functions with portable data. Checkpoints use the object captured
  at startup and events retain the original value. If an earlier version
  saved a snapshot with a non-object root in its metadata field, restore a
  valid copy or start under a new ID.

- **Changed** — New sessions using the `:supervisor` turn policy validate
  the supervisor and worker rotation at startup. Previously a session could
  confirm its first checkpoint and then fail to restore it. Put the supervisor
  and each named worker in the initial roster, with each worker listed once.
  To add workers later, start with the supervisor present and call
  `Session.join/2` as they arrive. This also applies to sessions without a
  Store. An existing invalid snapshot still requires recovery from a valid
  copy or starting a new session.

- **Added** — `Session.health/1` returns `:session_id` alongside `:namespace`
  and `:emitter_id`. A host with the session PID can now subscribe to its
  events even when the runtime generated the ID.

- **Fixed** — A supervised Server or Session keeps its generated conversation
  or session ID when OTP restarts the child. Previously the replacement could
  start empty while its confirmed snapshot or pending approval remained under
  the original ID. Each newly built child specification gets a fresh default
  ID. Build a separate specification for each independent conversation and
  supply an explicit ID to restore it after rebuilding the supervision tree.

- **Performance** — Memory checks the resulting byte counts before joining
  the pieces of an insertion or replacement. Rejecting growth in a large
  host-seeded file previously allocated a second file-sized binary.

- **Changed** — A memory scope selector that throws or exits now fails the
  tool call before the backend is touched. The error identifies the failure
  as `:throw` or `:exit` and omits the term supplied by the selector.
  Hosts calling the tool callback directly can match
  `{:error, {:memory_scope_failed, kind}}` in place of catching the throw or exit.

- **Changed** — When a custom memory backend throws during a read or write,
  host callers now receive `{:error, {:memory_backend_throw, term}}`. Match
  that return value if you previously caught the throw. The memory tool lets
  the model continue after a failed read and reports a write with a missing
  acknowledgement as `:memory_write_unconfirmed`. Both report `:unavailable`
  in command telemetry.

- **Performance** — After loading a memory file, `view_range` locates the
  first requested line and renders through the end of the page. Previously
  a two-line read counted every line in the file before rendering.

- **Performance** — Memory's `insert` command locates a line by byte
  offset. Editing a large file with many short lines previously allocated
  a list of every line and could exhaust the tool process heap.

- **Performance** — Checking valid JSON objects for duplicate keys takes
  less CPU work when decoding tool arguments and MCP messages. The check
  uses the decoded key names, including Unicode escapes.

- **Changed** — `Jobs.notify_server/2` returns `{:error, :job_running}` for a
  running snapshot, including one returned by `Jobs.wait/3`. Previously it
  could start a conversation turn describing an unknown error before the job
  finished. Pass the terminal snapshot to deliver its result. For an
  intentional progress turn, use `Server.send_message/3` with the status text
  from `Jobs.notification/1`.

- **Fixed** — Eval records a grading error when a custom evaluator wraps an
  already explained score in a second pair. Previously the outer explanation
  could replace the grader's reason and the run could pass. When composing
  evaluators, return one `{score, reason}` pair and propagate grading errors
  as `{:error, reason}`.

- **Fixed** — When Judge asks a reviewer to correct a malformed verdict, the
  second request uses the model state returned by the first. A stateful
  reviewer could previously repeat its first reply and let an answer pass
  under the default error policy. In scripted tests, provide two replies
  when exercising the format retry.

- **Fixed** — `Judge.approver/1` now rejects misspelled, duplicate or malformed
  options at construction. A misspelled `:escalate` could leave an ASK verdict
  without its human callback. Use `Keyword.merge(defaults, overrides)` when
  replacing an option and pass run settings separately.

- **Fixed** — `Judge.output_validator/1`, `Eval.judge/1` and `Judge.approver/1`
  now reject blank or invalid UTF-8 criteria and policies at construction.
  An invalid criterion could previously cause the default output validator
  to accept an answer without a review. Supply non-blank UTF-8 text when
  loading these settings from a file or environment variable.

- **Fixed** — `Eval.Report.format/1` displays complete totals below 0.01
  cents at their reported precision. A small positive cost could previously
  appear as zero. Integer totals print exactly (`17 cents` for an integer
  input), including amounts too large to convert to a float.

- **Fixed** — Comparing repeated evaluations can now report an exact tie
  when successes move between shared cases. Previously, rounding each
  case's change separately could make a balanced result fail a CI check
  for `common_case_pass_rate_delta >= 0.0`.

- **Fixed** — Loading a tool return with an omission marker and a missing
  status could turn an uncertain effect into a reported success.
  `Message.from_json/1` now rejects that combination, including when only
  usage details were omitted. For an affected export, restore the status
  recorded by the producer. Unmarked legacy returns retain their default.

- **Fixed** — `Eval.tool_called/2` with a status filter could credit an
  earlier call with a later turn's tool result when a function target supplied
  a trimmed history. A user part now closes outstanding calls at its position.

- **Performance** — The default compaction estimator counts encoded JSON
  bytes without copying each structured tool result or schema into a single
  binary. The estimate and the threshold for summarizing stay the same.

- **Fixed** — After history trimming, a shortened `Tool.Search` result could
  offer tools from an earlier search with the same call ID. Each tool result
  or retry now consumes its pending query, and a user part clears outstanding
  queries. Structured results still restore their tool names independently.

- **Added** — `Compaction.Summary` accepts `keep_recent: {:turns, n}` to
  preserve complete user turns. With `{:turns, 1}`, all tool calls and
  results from the active turn stay after the user's prompt while earlier
  work can be summarized. The default remains six messages.

- **Performance** — `Tool.RepeatGuard` uses message positions to place
  warnings in an unmodified request history. It indexes full responses only
  when placing a warning in a rewritten projection. This reduces work in
  long tool loops, especially when responses contain extensive reasoning.

- **Performance** — The built-in summary compactor validates the projected
  history once per successful compaction, including on a memo hit. This saves
  a second pass over retained tool calls and their results. Custom compactor
  outputs still pass through the capability's validator.

- **Fixed** — In agents with instructions, a conversation summary now keeps
  later updates after the first user prompt. Previously, compaction could
  present the original value as the most recent one. Imported histories with
  instructions interleaved with conversation may retain more messages.
  A cached summary that crosses one of those groups is rebuilt on demand.

- **Performance** — When a summarizer returns a slice of a larger binary,
  the compaction memo now keeps only the summary bytes. This can release
  an entire HTTP response body while the summary remains available for reuse.

- **Added** — `Compaction.Summary` accepts a two-argument `:summarize`
  callback. It receives the messages and the run's effective deadline, so a
  shared summarizer can bound its own model requests for each chat. Direct
  `Summary.compact/2` calls and runs without a deadline pass `nil`.

- **Fixed** — Built-in summary compaction now uses the run's remaining time
  when waiting for a memo read or write. It also checks the deadline before
  calling the summarizer. Previously a busy memo could delay the run by
  seconds and trigger a new summarizer request after the deadline.

- **Changed** — `Compaction.Memo.start_link/1` raises `ArgumentError` before
  startup for unknown or duplicate options. Previously a typo in `:max_entries`
  selected the default capacity of 1,024 conversations, and the first of two
  limits won. Merge defaults and overrides with `Keyword.merge/2`. Supply
  supervisor settings such as `:restart` through `Supervisor.child_spec/2`.

- **Changed** — `Tool.OutputLimit.new/1` and `Tool.RepeatGuard.new/1` raise
  `ArgumentError` for duplicate options. Previously the last value won, so
  appending defaults could raise a byte limit, delay a repetition warning
  or exclude a tool from either capability. Use
  `Keyword.merge(defaults, overrides)` to choose the effective options.

- **Fixed** — `Tool.Search` now offers the same tools before and after a
  JSON history round trip when a result hook returns plain maps with atom
  keys, such as `%{tools: [%{name: "list_logs"}]}`. An empty list also stays
  empty. Previously the next request could omit a match or offer tools the
  hook had removed.

- **Performance** — `Tool.Search` skips keyword normalization for exact tool names
  and counts short keyword matches without building a temporary set for each
  field. Search results retain their catalogue order for ties.

- **Performance** — When counting repeated tool calls, `Tool.RepeatGuard`
  skips indexing responses that contain no watched call with decodable
  arguments. This reduces work in long turns that use a mix of tools.

- **Changed** — `Skills.tools/2` raises `ArgumentError` at construction for
  unknown, duplicate or malformed options. A misspelled byte limit previously
  selected the default, and the first of two limits won. Pass
  `[max_file_bytes: limit]` explicitly when reading shared configuration.
  Use `Keyword.merge/2` to combine skill-tool defaults and overrides.

- **Fixed** — `load_skill` now marks a partial file list when its entry or
  directory-depth limit leaves part of the tree unvisited, including when
  the list contains no filenames. Load the skill again to refresh a result
  recorded by an earlier version.

- **Changed** — A compaction memo rebuilds its summary when an earlier message
  becomes eligible, even if the cached projection would fit. Previously, a user
  update could appear after a later tool result and reverse their meaning.
  After a long tool-using turn, the next turn can therefore call the summarizer
  with all eligible originals. Replace a live memo on upgrade to discard
  summaries that may already have been generated out of order.

- **Performance** — Conversation compaction selects messages for summarization
  in one pass over validated groups, allocating positions only for eligible
  messages. This reduces selection time on long tool-call histories.

- **Changed** — The default compaction estimate now includes the native
  output schema alongside advertised tools. An agent using
  `output_mode: :native` can invoke its summarizer earlier, including any
  model calls the host makes in that callback. A custom `:token_counter` still
  supplies the entire estimate.

- **Changed** — `Compaction.Summary` rejects empty and whitespace-only
  summaries with `{:error, :invalid_summary}`. The capability sends the
  incoming request projection in that case. A later request can retry
  summarization, including when a live memo contains an old blank entry.
  Return `{:no_change}` to keep the projection, or a nonblank omission
  notice if your policy deliberately discards earlier context.

- **Performance** — A tool can return small binary slices in lists or plain
  maps, including map keys, without its conversation history keeping the
  larger source buffers alive through those slices. Equal slices share one
  copy within the result. Checking a structured result adds a traversal.

- **Changed** — `Message.from_json/1` rejects a tool return missing its
  `content` field. Previously, restoring and saving such a history wrote
  JSON `null` in its place. Custom exporters must preserve explicit nulls
  and the content field on returns with omission markers. Histories written
  by ExAgent already include the field.

- **Performance** — While collecting Eval scores, the runner releases a
  case's private history as soon as it builds that case's report entry.
  This reduces memory retained while waiting for later graders. The full
  target results still accumulate before scoring starts.

- **Added** — `Eval.tool_called/2` accepts a `:status` filter. Combine it
  with `:args` to require a recorded return for the same call, even when
  several calls to one tool share a batch. Omitting `:status` keeps the
  existing count of requested calls.

- **Changed** — A missing required option in `Eval.judge/1`,
  `Judge.output_validator/1` or `Judge.approver/1` raises a `KeyError`
  containing only the missing key. Its `term` field is now `nil`.
  Read `error.key` to identify the option. Previously the exception
  retained the supplied model, review text and settings.

- **Changed** — `Eval.judge/1` and `Eval.matches/2` reject unknown or
  duplicate options at construction. A misspelled transcript limit previously
  let the judge use its default, and a repeated `:model` selected the first
  reviewer. Merge defaults with `Keyword.merge(defaults, overrides)` before
  construction. Remove any `:threshold` passed to these two constructors,
  which previously ignored it.

- **Added** — Eval callbacks can return `{:error, reason}` with a text reason
  when grading cannot finish. The score records `error: true`, and
  `summary.evaluators[name].errors` counts grading errors included in
  `scored`. Use this count to check grader availability separately from the
  quality threshold. `summary.errors` still counts target failures.
- **Changed** — A judge without a usable verdict and a `contains` evaluator
  with an invalid reference now fail even at threshold zero. When matching
  entire score or summary maps, allow the additional keys. Earlier reports
  do not record the grading-error count.
- **Performance** — Tools validate a text result's UTF-8 bytes directly.
  Large strings containing quotes, newlines or control characters no longer
  require an escaped JSON copy during result validation.

- **Fixed** — A background job could succeed with an encoded result that
  `job_status` could not deliver to the model. Jobs now checks the complete
  JSON from structured results before shortening it. Malformed JSON,
  duplicate object keys and values outside Jason's decoding limits use
  bounded Elixir inspect text. A valid fragment keeps its original bytes.

- **Added** — `Tool.Search` can discover tools by the descriptions of their
  top-level arguments when a search by tool name, tool description and
  argument name returns no matches. As with other ranking changes, restoring
  a shortened search result uses the current catalogue and ranking.

- **Changed** — `Jobs.start/4` rejects job names containing invalid UTF-8
  before submission. `Jobs.background/2` and `Jobs.agent_tool/1` reject
  them when building the tool. Previously a job could finish successfully
  and then fail to deliver its Server notification or a readable tool status.
  Encode binary identifiers as text before submission. Jobs already in memory
  and submissions from older nodes retain their original names until eviction.

- **Performance** — `Tool.OutputLimit` checks a binary tool result's byte
  size before scanning its text. Results within `:max_bytes` now pass through
  the hook without a UTF-8 scan.

- **Performance** — Tool Search resolves previously discovered tools in one
  pass over the current offer and checks the agent's inventory only for names
  still missing. This reduces preparation time for large restored catalogues
  and later turns with many loaded tools.

- **Changed** — `Tool.Search.new/1` rejects unknown and duplicate options at
  construction. A misspelled `:max_results` previously loaded up to five
  tools per search. Repeating the option used its first value. Use
  `Keyword.merge(defaults, overrides)` to set the intended limit. Malformed
  option lists, a missing catalogue and an invalid search tool name now raise
  the documented `ArgumentError`.

- **Fixed** — Paginated MCP tool discovery now stops with
  `{:error, :session_invalidated}` if the registered client is replaced or an
  HTTP session reconnects between pages. Earlier versions could send the old
  cursor to the new peer and return a catalogue assembled from both. Call
  `Client.tools/1` again on the ready client to restart discovery.

- **Changed** — MCP clients validate `:timeout` and the HTTP-only
  `:control_timeout` before opening a transport. Configure each as an integer
  from 1 to 4,294,967,295 milliseconds. An oversized stdio wait could previously
  succeed with an immediate reply or fail after sending `initialize`. An
  oversized HTTP control wait could open a session and later fail to send its
  `DELETE` on close.

- **Fixed** — `Server.chat/3` and `BoundedProcessor.shutdown/2` now validate
  the caller's wait before sending the request. Invalid waits raise
  `ArgumentError`. In earlier versions an oversized integer could raise
  `:timeout_value` after delivery. If that happened, check the conversation
  history or the processor's state before repeating the operation.
- **Changed** — `PubSub.subscribe/2` and `unsubscribe/2` now return
  `{:error, {:pubsub_subscription_unconfirmed, operation, module}}` when a
  callback raises, exits, throws or returns an unexpected value. Callers that
  rescued these failures should handle the tuple. The subscription may have
  changed before the callback failed.
- **Fixed** — Suspending a one-shot stream on its final result or error now
  releases the guardian and its monitor before the consumer handles the terminal.
- **Changed** — Run start, stop and exception metadata now include
  `:telemetry_span_context`, an opaque string shared by the events of one
  attempt. Handlers comparing complete metadata maps should include the new key
  or match the fields they consume.
- **Fixed** — Continuation pruning reports `:invalid_store_return` for a row
  when its adapter acknowledges deletion with a retained record or receipt.
  Custom atomic Stores must return `{:ok, %{record: nil, receipt: nil, replayed: false}}`
  only after deleting the row at the expected revision.
- **Changed** — A confirmed approval pause now emits `[:exagent, :run, :stop]`
  with `status: :paused`. Successful completion emits `status: :succeeded`.
  Filter on `:succeeded` when counting completed runs or aggregating their
  final usage and steps. These totals include work done before the pause.
- **Fixed** — Run start telemetry now reports Unix system time in native units.
  Handlers that added a time offset to this field should remove that conversion.
  Job start timestamps and stop durations now begin at admission, including task
  startup and time spent in synchronous start handlers.
- **Fixed** — Background jobs with names extracted from larger binaries now
  retain only the name bytes from admission through completion.
- **Fixed** — A custom atomic Store could return a fresh intent receipt
  alongside a record updated by a subsequent cancellation and let model
  dispatch proceed.
  Inconsistent revisions now return `:invalid_store_return`. Adapters
  should return the record committed by the same transaction for a fresh
  write. A replay keeps the original receipt and can return a later record.
- **Performance** — Reading an atomic continuation from ETS or PostgreSQL
  now parses the stored row's JSON once for classification and validation.
- **Fixed** — Store scans, continuation listing and pruning accept a
  returned cursor longer than 4,096 bytes. Long physical keys could
  previously prevent access to the next page. Hosts that relied on the
  old input check should keep cursors server-side or enforce their own
  limit at their API boundary.
- **Performance** — ETS continuation scans skip row lookups and full key
  decoding for keys outside the requested namespace. Each physical key
  still counts toward the page limit.
- **Fixed** — `Continuation.prune_page/4` can delete an eligible terminal
  record even when a host operation already used the generated delete ID.
  The delete still checks the scanned record ID and revision.
- **Changed** — `Continuation.get/2` offers effect retries only for an
  `:uncertain` agent run. Model intents also need saved request data.
  To monitor in-flight work, inspect the intents in the record. Read fresh
  retry bindings after recovering an expired claim.
- **Fixed** — A late model response could overwrite a retired attempt and
  skip its authorized retry. Reconciliation now preserves the original
  uncertainty, including for direct model and tool Store commands. If an
  earlier release confirmed a retired model attempt, read its receipt with
  `Continuation.get/2` before resuming. Repeating that API call now returns
  `:invalid_model_reconciliation`. Existing records receive no automatic repair.
- **Changed** — `Continuation.reconcile_model/5` authorizes a portable proposal
  before invoking the codec or adapter checks. A denied proposal returns
  `:unauthorized` ahead of any adapter, codec or profile rejection. Data and
  portability checks precede authorization. Authorizers may see proposals
  that later fail validation, and the Store receipt confirms the write.
- **Changed** — `Continuation.get/2` and `list_runs/2` report `:executing` for
  claimed records with an unconfirmed host callback. Operator views that used
  only `:claimed` for these records should also include `:executing`.
- **Fixed** — Composition and Flow apply estimated cost limits to the recorded
  subtotal before preparing a successor. When this check stops a Composition
  step, its failure phase is `:prepare`.
- **Fixed** — Composition can resume a recovered ready sequence at its initial
  boundary or between steps when the completed results are available. It
  restores recorded usage and starts the next step without replaying the
  confirmed prefix.
- **Changed** — Judge output validation fails in durable runs with a model
  request, token, cost or model concurrency limit, even with capacity left
  and `on_error: :accept`. Validation detects the conflict after the executor
  request and before sending the review. Cancel affected in-flight records
  and use a separate durable step for reviews that must share those limits.
  Permitted separate reviews inherit the scope's deadline.
- **Changed** — Advisor skips consultations in durable runs with a model
  request, token, cost or model concurrency limit on the run or an ancestor,
  even when capacity remains. The tool returns an unavailable note. Use a
  continuation-aware delegation to consult another model under those limits.
  Separate consultations that can run also honor the scope's deadline.
- **Changed** — `Jobs.cancel/2` returns `{:error, :unavailable}` when the
  store is observed absent before sending and `{:error, :result_unconfirmed}`
  when cancellation has no reply. Replace exit handlers with these return
  branches. The `cancel_job` tool reports an unconfirmed cancellation with
  the original job ID so the agent can query its status.
- **Performance** — Judge, Advisor and Eval defer rendering conversation
  entries until needed for the bounded transcript.
- **Fixed** — An approval callback that raises, throws or exits leaves the tool
  `:not_executed`. When handling this failure, match
  `{:tool_approval_failed, name, cause}` in `RunError.reason` in place of the
  former `:tool_execution_failed` reason. The tool history receives a fixed notice.
- **Fixed** — Judge stops the run when shared concurrency or strict accounting
  prevents a verdict, including with `on_error: :accept`. The run retains
  usage already recorded for the answer and review.
- **Fixed** — Native JSON output rejects duplicate object keys, including
  escaped equivalents. If a response reaches validation after resume, the
  same check can use the run's output retry budget to request a correction.
- **Fixed** — Fallback rejects a malformed buffered model result before tools
  execute or a Server adopts the candidate state. Custom adapters must return
  a `Message.Response` and a model struct on success.
- **Fixed** — Resuming or halting a suspended run stream from a different
  process raises `ArgumentError` before changing its progress. The process
  that started enumeration can still resume or halt it.
- **Changed** — Jobs limits pending and running completion notifications to
  `max_running`, with capacity tracked separately from job execution. Starts
  with `:notify` can return `{:error, :busy}` even when execution slots are
  free. Retry after a notification finishes, or omit `:notify` and use job status.
- **Fixed** — A job's timeout stops its task even while the Jobs store is
  busy. The store preserves results the task already sent and publishes
  terminal updates when its mailbox becomes available.
- **Fixed** — A Session with a Store validates participant IDs at startup and
  join. Use integers or valid UTF-8 strings. Convert other IDs to stable strings
  in the host before starting or adding participants. Sessions without a Store
  still accept any non-`nil` term.
- **Fixed** — Ordinary runs publish a tool's post-hook result in progress as
  soon as the runtime observes the task complete. A Server interrupted after
  that update keeps the transformed result even while a sibling is still running.
- **Fixed** — Aborting a Server run force-stops its owned task. This removes
  the graceful shutdown wait for models trapping exits and releases the
  shared task supervisor for other Servers.
- **Performance** — Direct streaming runs build cumulative responses during
  the stream only when an `:on_progress` callback receives them.
- **Fixed** — Malformed optional model state or partial response from a custom
  adapter no longer masks a `RequestError` or prevents the next Server turn
  from using a valid model.
- **Fixed** — A reserved model request rechecks shared token and cost limits
  before dispatch, so usage reported by a sibling during an observability
  callback or durable intent write can stop the request before provider IO.
- **Fixed** — When a model stream fails without a new usage report, its
  metered subtotal stays in the shared budget with partial coverage.
  Closing the stream does not call the estimator again for that report.

- **Fixed** — A terminal preflight error from a nested `Fallback` stops the
  request before an outer retry or backup, even when its status would normally
  trigger a retry for a dispatched request.

- **Changed** — Discovered stdio MCP tools project valid JSON-RPC errors to
  `{:jsonrpc_error, code}` and record a failed outcome. Update matches on the
  error map in `RunError.reason`, generated callbacks and `after_tool_execute`.
  For detailed server diagnostics, a direct `Client.call_tool/3` returns the
  full error map. Sanitize it before logging.

- **Changed** — `Client.call_tool/3` returns `{:error, :result_unconfirmed}`
  when its GenServer call exits without a reply. Migrate `catch_exit` handlers
  to this return and reconcile the remote effect before repeating the call.
  A local client PID already dead before sending returns
  `{:error, :client_not_running}`.

- **Changed** — Discovered MCP HTTP tools treat 500, 502, 503, 504, 520 and
  524 as `:unknown` outcomes. A server or proxy can return these codes after
  the tool has run. Hosts that matched `:failed` must reconcile before
  retrying, including during gateway outages. Use server-side idempotency for
  effects that may be repeated. Direct calls return `{:error, {:http_status, status}}`.

- **Changed** — Discovered MCP HTTP tools record `:unknown` when Finch begins
  writing the request body and fails before a final HTTP status. Reconcile
  these effects before retrying, including ambiguous failures on reused
  connections. Direct calls retain their error values. Keep Finch's default
  `TCP_NODELAY` for separate header and body writes. The request body callback
  requires HTTP/1.1. Pools that negotiate HTTP/2 return `:http_transport_error`
  for discovery and tool calls.

- **Fixed** — MCP Streamable HTTP waits for the final HTTP response after
  informational statuses such as 100 and 103. Only the final headers can
  select the MCP session or content type. Informational blocks count
  toward the response header budget.

- **Changed** — Discovered Streamable HTTP tools also record `:unknown` when
  the request receives a 2xx status other than 200 without a usable JSON-RPC
  response. Reconcile the effect before repeating the call. Direct callers
  receive `{:error, {:http_status, status}}` for these statuses.

- **Changed** — Discovered Streamable HTTP tools record `:unknown` when the
  local request worker exits without returning its result. Hosts that handled
  `:http_worker_down` as a confirmed failure must reconcile the effect before
  repeating the call. Direct `Client.call_tool/3` returns
  `{:error, :http_worker_down}`.

- **Changed** — A JSON-RPC error reply over MCP stdio requires an integer
  `code` and string `message`. Direct callers that matched malformed error
  strings or maps now receive `{:error, :invalid_jsonrpc}`. Discovered tools
  record an `:unknown` outcome. Stdio ignores messages that combine `method`
  with `result` or `error`, so the pending call can still receive its reply.

- **Fixed** — Memory rejects reads that pair version `0` with files. Write
  replies with a negative version, `0` for a nonempty scope, or the previous
  positive version leave the tool effect `:unknown`. Custom backends must
  return a fresh positive version even when storing identical files. Return
  `0` only when the scope is absent.

- **Changed** — `Memory.preload/3` raises `ArgumentError` for unknown,
  duplicate or malformed options before loading memory. Use `:max_bytes`
  for the budget and `Keyword.merge(defaults, overrides)` to combine options.

- **Performance** — `Memory.preload/3` skips formatting files that fall
  outside the displayed prefix, including files whose raw bytes exceed
  the remaining budget. It keeps the same rendered text and ordering.

- **Changed** — An unconfirmed `Memory.tool/2` write returns
  `{:unknown, :memory_write_unconfirmed}` and stops the run. A persisted
  continuation waits for reconciliation. Match the tool failure instead of
  looking for warning text in a successful result. Verify the write before
  repeating it. An immediate read can race a pending write.

- **Changed** — Owned MCP stdio subprocesses inherit only a small OS runtime
  allowlist plus explicit `:env` by default. Pass the server's credentials,
  proxy settings or other required variables through `:env`. Select
  `environment_policy: :inherit` to preserve full inheritance for a trusted
  server. Advance the persisted endpoint reference version when its launch
  environment changes. Binary environment entries now work alongside
  charlists and `false` removals. Invalid options and spawn failures return
  bounded reasons without including launch arguments or environment values.

- **Changed** — MCP stdio rejects JSON with duplicate object keys. A response
  with one valid ID gives a direct caller `:duplicate_json_key` and a
  generated tool an `:unknown` outcome. Messages without a single response
  ID are ignored. Reconcile an uncertain remote effect before retrying.

- **Changed** — A stdio MCP reply containing both `result` and `error` for the
  same request is rejected as `:invalid_jsonrpc`. A generated tool reports
  `:unknown`. Reconcile the remote effect before retrying.

- **Changed** — An unreadable MCP tool result with a matching request ID gives
  a generated tool `:unknown` and leaves a durable effect uncertain. Reconcile
  the remote effect before retrying. Direct `Client.call_tool/3` calls retain
  their original format errors.

- **Changed** — After a failed model request, `RunError.partial.model` holds the
  live model state. Read it there in place of the `RequestError.model` copy in
  `RunError.reason`. This keeps large model state from displacing the provider
  diagnosis under the error retention limit. Direct `Model` calls still return
  the updated state in `RequestError.model`.

- **Changed** — Fallback uses the state a candidate returns in
  `RequestError.model` for later attempts and keeps the group intact on error.
  Hosts that reuse a Fallback's `RequestError.model` now receive the updated
  Fallback, or `nil` when no attempt reported state.

- **Changed** — Fallback reports partial usage when an earlier dispatched
  attempt failed without reporting usage, including retries after a 429 or 503.
  A strict token or cost budget can now stop before tools execute. An explicit
  `:estimate_cost` callback can receive partial usage with input and output
  subtotals. A numeric estimate for that usage counts toward estimated thresholds
  and is reported as a subtotal rather than a full cost.

- **Changed** — Persisted OpenAI and OpenRouter Chat tool profiles bind the
  effective base URL, including when used through Fallback. Before upgrading,
  finish pending OpenAI runs with `reasoning_mode: nil` and no binding, and
  pending runs with an `endpoint: nil` binding, using the previous release and
  original endpoint. Those records and later endpoint changes return
  `:continuation_model_binding_changed`.

- **Changed** — When a Fallback request fails and every remaining candidate is
  skipped for a continuation target mismatch, the last provider error is
  returned. Handle its HTTP status or transport error in place of the mismatch
  previously returned in this case. An outer Fallback can use that provider
  error to reach its own backups.

- **Changed** — `Models.Fallback` returns a candidate's preflight rejection before
  dispatch. A continuation target mismatch still advances to the next candidate.
  For persisted runs, every candidate, including nested candidates, must implement
  `Model.validate_resume/4`. Add the callback to custom adapters used in persisted
  fallbacks and return `:ok` when they can accept the request. Ordinary fallbacks
  still allow adapters without the callback.

- **Fixed** — Buffered and streaming ReqLLM requests stop at the run deadline
  even while data is arriving. Expiry during the request reports
  `:deadline_exceeded` at the run boundary. A per-operation timeout returned
  before the run deadline retains its model error.

- **Fixed** — Ordinary runs check the reserved batch against accumulated usage
  after tool permission checks. An exhausted budget or unavailable strict
  accounting now skips the tool with `:not_executed`. A scope closure or deadline
  during approval also produces `:not_executed` with its cause, replacing `:denied`.

- **Changed** — `Server.abort/2`, `abort_run/3`, `set_model/3`, `reset/2` and
  `checkpoint/2` return `{:error, :result_unconfirmed}` when the call exits
  without a reply. Replace a catch for the call exit with a match on this tuple.
  Confirm the original operation before repeating a cancellation or reset.

- **Changed** — Session mutation calls that exit without a reply return
  `{:error, :result_unconfirmed}`. Replace a catch for the call exit with a
  match on this tuple. The mutation may have committed. Check the live or
  restored Session state before resubmitting it.

- **Changed** — If a failed child run reports an `:unknown` outcome in its new
  history, the enclosing tool records `:unknown` and a standalone continuation
  records the effect as uncertain. Match `:unknown` in place of `:failed` for
  these effects and reconcile before repeating them. A failed background job
  also advises checking the effect when its agent reports this evidence.

- **Changed** — Tools that return `{:error, :result_unconfirmed}`,
  `{:error, :delivery_unconfirmed}` or
  `{:error, {:delivery_unconfirmed, job_id}}` now record `:unknown` and leave
  persisted runs uncertain. The `RunError` retains the original cause. If you
  matched on `:failed` for these errors, handle `:unknown` and reconcile the
  original operation. Job callbacks returning these errors include an
  uncertainty notice in `Job.error`.

- **Fixed** — The MCP stdio client delivers complete replies from the same
  chunk before closing the transport after a failed ping reply.

- **Performance** — Continuation stores write the JSON bytes produced during
  record capacity validation.

- **Performance** — Continuation record decoding checks for duplicate JSON keys
  in the same parse that produces the record for validation.

- **Changed** — Generated MCP tools record `:unknown` when a stdio frame
  error or a failed reply to a server ping closes the transport while an
  already sent request is pending. Reconcile the remote effect before retrying.
  Direct calls still return the underlying error.

- **Changed** — Generated MCP tools record `:unknown` when Streamable HTTP
  accepts a call with HTTP 200 and the client loses or cannot decode the
  matching JSON-RPC response. Reconcile the remote effect before retrying.
  Direct client calls and discovery retain their error reasons.

- **Changed** — In Streamable HTTP, pending MCP calls and tool discovery can
  return `{:error, :session_invalidated}` when a separate POST reports session
  expiry. The request whose HTTP 404 is observed still returns `:session_expired`.
  Handle both errors to reconnect explicitly. Generated tools record
  `:session_invalidated` as `:unknown`, so reconcile the effect before retrying.

- **Changed** — `Jobs.Job.error` uses an interruption message with the
  exception class or exit kind. Run and provider errors contribute selected
  diagnostic fields, and unconfirmed checkpoints advise checking the effect.
  Return `{:error, "message for the reader"}` to supply deliberate failure text.

- **Changed** — `Jobs.start/4` returns `{:error, :unavailable}` for a store
  observed absent before sending and `{:error, {:delivery_unconfirmed, job_id}}`
  when the call exits without a response. Match these results in place of
  catching the exit. The unconfirmed job can still run.

- **Changed** — Continuation decisions, recovery, reconciliation, effect retry
  and history acknowledgement reject malformed option lists and unknown or
  duplicate keys (now with `ArgumentError`). This also applies to
  `Server.decide/4`. Use
  `Keyword.merge(defaults, overrides)` or `Keyword.put/3` to set one value
  per option.

- **Added** — Session publishes `:session_done` on its topic when the turn
  policy is exhausted. Subscribers that match event types exhaustively can
  handle or ignore the new type.

- **Changed** — `Server.start_link/1` and `Session.start_link/1` raise
  `ArgumentError` for malformed option lists and unknown or duplicate keys.
  Correct or remove unknown keys and use `Keyword.merge(defaults, overrides)`
  to combine startup settings.

- **Fixed** — Composition and Flow reject invalid step scope options before
  opening or claiming a continuation. All supplied `:step_options` entries are
  checked, including options for completed or unselected steps.

- **Changed** — Execution scopes reject permission values other than
  `ExAgent.Permissions` or `nil` before calling the affected agent's model.
  Use `nil` or omit the option to add no policy. To deny all tools, use
  `ExAgent.Permissions.new!(default: :deny)`.

- **Changed** — Single-agent run, stream and resume options and Server request
  options reject unknown or duplicate keys with `ArgumentError` before execution
  or submission. Use `Keyword.merge(defaults, overrides)` for policies and other
  overrides. For Server requests, correlate with `:request_id` and use its
  published events for progress. Resume loads and validates its own record.

- **Changed** — `ExAgent.new/1` raises `ArgumentError` for malformed option
  lists and unknown or duplicate keys. Pass `:permissions`, `:deps` and
  `:approve` in `ExAgent.run/3` or the Server request options. Use
  `Keyword.merge(defaults, overrides)` to override constructor defaults.

- **Changed** — Durable model responses with non-portable tool arguments or
  duplicate encoded keys return `:invalid_checkpoint_response` before the
  response is confirmed. The same evidence returns `:invalid_model_reconciliation`
  during recovery. Use strings for custom atom values and plain maps or lists
  for structured data. Keep object keys unique after converting atoms to strings.

- **Changed** — `ToolCall.args_as_map/1` now returns a `uniqueKeys` error for
  repeated object keys in raw JSON. ReqLLM rejects the same ambiguity when
  decoding a tool envelope. Emit each object key once, including equivalent
  escaped spellings. The check needs the original JSON argument text.

- **Fixed** — Function call size limits apply before decoding the prepared
  arguments. Oversized malformed arguments now record `:not_executed` with
  a retention error and consume no corrective retry. New composition records
  identify this rejection as `preparation_retention`.

- **Fixed** — Rejected tool arguments changed by `before_tool_execute` produce
  a fixed retry notice. Decoder and schema errors can contain the effective
  values and remain available to the host when retries run out.

- **Fixed** — Failed `before_tool_execute` hooks record a fixed diagnostic
  for `:not_executed` in standalone agent runs. The bounded cause remains
  available in `RunError`.

- **Fixed** — Histories and continuation records use fixed notices for
  unexpected tool exceptions, throws, and exits. Inspect the bounded
  `RunError` cause in trusted application code for details.

- **Fixed** — A duplicate declared tool name or an invalid declared tool schema
  fails before opening a continuation. Correcting the definition lets the host
  retry with the same ID.

- **Fixed** — Restored tools are checked for callable arity and execution
  controls before dispatch. An invalid definition in a resumed agent run
  preserves the ready revision and its remaining active time.

- **Fixed** — Restoring a continuation rejects duplicate names in either
  the agent's tools or the list returned by `:rehydrate_tools`. A duplicate
  can no longer select a different callback by list order.

- **Fixed** — A restored agent tool batch blocked by `on_max_steps: :final`
  returns the step-limit error before claiming the continuation or reserving
  its remaining active time. The same reference can be used with corrected limits.

- **Fixed** — When a restored tool batch stops before dispatch, its error
  history reports confirmed tool returns within the history limit. Stored
  receipts remain available through `Continuation.get/2`.

- **Changed** — A tool returning `{:error, %ExAgent.CheckpointError{}}` records
  an `:unknown` outcome and leaves a persisted continuation uncertain. The
  tool message contains a fixed notice. Reconcile the effect when handling
  this outcome in place of the former `:failed` status.

- **Changed** — `Server.decide/4` returns `{:error, :result_unconfirmed}` when
  the call exits before its reply. Match the tuple instead of catching an exit.
  The decision may already be stored.

- **Changed** — `Server.chat/3` and `resume/2` return
  `{:error, :result_unconfirmed}` when their call exits without a result.
  Match that tuple instead of catching a GenServer exit. Both calls wait
  indefinitely by default. The turn may still complete or have completed.

- **Changed** — `Server.send_message/3`, `steer/3` and `stream/3` return
  `{:error, {:delivery_unconfirmed, request_id}}` when the admission call exits. Match that
  tuple instead of catching a GenServer exit. The Server may still admit the turn.

- **Fixed** — `Continuation.get/2` leaves `:retryable_effects` empty for
  Composition and Flow records, where administrative effect retry is unavailable.

- **Changed** — ReqLLM sends tool results that encode to a JSON string, such as
  dates, decimals and atoms, as plain text, matching restored history. Update
  prompts that expected JSON quotes. To include literal quotes, return text
  that contains them.

- **Fixed** — An `after_tool_execute` hook can transform result content.
  ExAgent keeps the omission marker it recorded, so hook-supplied markers
  can no longer invalidate history or crash a durable writer.

- **Fixed** — `Continuation.reconcile_model/5` rejects missing, invalid or duplicate
  tool call IDs with `:invalid_model_reconciliation`. An older record with an
  invalid outstanding response is rejected on resume before tools run.

- **Fixed** — A model response that cannot be encoded for a persisted
  continuation returns a `RunError` with reason `:invalid_checkpoint_response`
  before tools run. The model attempt remains available for recovery.

- **Changed** — Tool call IDs in model responses must be UTF-8 and 1 to 512
  bytes in all run modes. An invalid ID returns `:invalid_tool_call_id` before
  tools run. Custom adapters can pass `nil` for a generated ID when the provider
  supplies none.

- **Changed** — `Jobs.start/4`, `Jobs.background/2`, `Jobs.agent_tool/1` and
  `Jobs.tools/2` raise `ArgumentError` for malformed option lists or unknown
  and duplicate keys. Use atom keys and `Keyword.merge(defaults, overrides)`
  to replace defaults such as `:timeout`.

- **Added** — Server `:tool_call_finished` events and `[:exagent, :tool, :stop]`
  telemetry metadata now include the tool return's `:status`, so subscribers can
  distinguish a denied call from a call whose effect is unknown.

- **Fixed** — When a tool worker exits before returning its duration,
  `:tool_call_finished` and `[:exagent, :tool, :stop]` report elapsed time
  for the batch. Filter on `duration_measured: true` for per-call latency.

- **Fixed** — A tool call that waits for a parallel execution slot now gets
  only the time remaining until the run deadline when its task starts.

- **Changed** — `ExAgent.Tool.Advisor.new/1` raises `ArgumentError` for malformed
  option lists and unknown or duplicate keys. Use `:max_uses` for the consultation
  limit and `Keyword.merge(defaults, overrides)` to replace an existing limit.

- **Changed** — `ExAgent.Coordination.delegation_tool/2` raises `ArgumentError`
  at construction for malformed option lists and unknown or duplicate keys.
  Use `:prompt_arg` to name the prompt field and `Keyword.merge(defaults, overrides)`
  when overriding a child option such as `:deadline`.

- **Changed** — When a tool propagates a failed `ExAgent.run_child/4`, match
  the parent's error as `{:tool_execution_failed, tool_name, child_reason}`.
  The third element now carries the child's cause directly. The existing error
  size limit still applies.

- **Performance** — Queuing a prompt or retaining it in Server history now keeps
  only the bytes in its text and attachment fields when they are slices of a
  larger binary, such as a decoded HTTP request body.

- **Performance** — When a tool returns a slice of a larger binary as its
  result, the conversation history now retains only the bytes in the slice.

- **Changed** — `ExAgent.Judge.output_validator/1` requires a keyword list and
  raises `ArgumentError` for unknown or duplicate options. When overriding a
  default such as `:on_error`, pass `Keyword.merge(defaults, overrides)`.

- **Fixed** — Host macros can now generate `deftool` and `tool_plain`
  declarations whose guards and bodies refer to their parameters.

- **Changed** — Tool parameters annotated with `byte()` now publish the same
  inclusive bounds as `0..255`, including inside lists. Finish pending
  continuations that use these tools before deploying the recompiled definitions.

- **Changed** — Ecto output fields declared as `{:map, type}` now advertise a
  JSON object, including inside arrays. Each value may be `null` or match the
  published value type. Send integer values as JSON numbers (for example, `7`).
  Complete pending continuations using an affected schema before upgrading,
  since their output schema fingerprint changes.

- **Changed** — `Eval.evaluator/3` now requires a keyword list containing at
  most one `:threshold` and rejects unknown options. To override a default
  threshold, pass `Keyword.merge(defaults, overrides)`.

- **Fixed** — Closing or stopping an MCP client while a generated tool is
  waiting for its reply now records the tool outcome as `:unknown`. Reconcile
  the remote effect before retrying the operation.

- **Changed** — ExAgent now requires ReqLLM `~> 1.31.0`. When the provider
  reports a USD charge, including zero, ReqLLM uses it ahead of catalogue
  pricing. ExAgent still records the cost as estimated. An existing budget
  can stop a run earlier, before its next tool or model request.

- **Performance** — Eval releases failed targets' histories before scoring a
  suite. Reports still include the error and the usage reported by each attempt.

- **Changed** — Tools returned by `ExAgent.MCP.Client.tools/1` now record
  `:unknown` when a call times out on either transport or the stdio server or
  port closes before replying. Hosts handling persisted tool outcomes should
  reconcile these calls with the remote system before retrying.

- **Fixed** — The MCP stdio client answers server `ping` requests during
  initialization, between calls and while a tool call is pending. Servers that
  check client liveness can now complete the handshake or return their tool result.

- **Fixed** — `Eval.equals/1` and `Eval.contains/1` raise `ArgumentError` at
  construction for unknown or duplicate options. Pass `:trim` and
  `:case_sensitive` as booleans, or omit them to use the evaluator's defaults.

- **Security** — The approval demo requires Phoenix LiveView 1.2.14 or a later
  1.2.x patch for the authorization fix. [Phoenix advisory](https://github.com/phoenixframework/phoenix_live_view/security/advisories/GHSA-v4p7-3pm2-wq6c)

- **Fixed** — The LiveView example reloads conversation history and continuation
  state when the tracked turn pauses or is cancelled by another caller. Its
  resume notice distinguishes a new pause from successful completion.

- **Fixed** — Deleting an agent or session snapshot through `ExAgent.Store`
  without a namespace now returns `{:error, reason}` for adapter exceptions,
  exits and invalid replies, matching scoped deletes. Both delete callbacks
  accept `:ok` or `{:error, reason}`. If confirmation is lost, the snapshot
  may already have been deleted.

- **Performance** — Listing agent snapshots for a PostgreSQL namespace now
  reads matching rows in a single query and validates each snapshot against
  the key returned with it.

- **Security** — Schema validation now uses JSV 0.28.x and requires IDNA 8.x
  when present. Hosts that pin IDNA 7 need to update that constraint and their
  lockfile. JSV's diagnostic for an extra property now puts the specific
  explanation at the property's path. [IDNA security advisory](https://cna.erlef.org/cves/CVE-2026-117678.html)

- **Added** — The Hex package includes `usage-rules.md` so applications using
  UsageRules can discover the integration guide for their installed version.

- **Fixed** — `ExAgent.Models.Test` identifies the request number when a script
  runs out or yields an unsupported response. These diagnostics use
  `ArgumentError` and omit the scripted value.

- **Fixed** — Estimated budgets now count a partial cost subtotal reported by
  a model when the host supplies no cost estimator. A subtotal at or above
  the budget stops the next tool batch or model request.

- **Fixed** — Fallback stops checking history compatibility at the first
  accepting model. An unused backup's preflight could exhaust the deadline
  before a healthy primary received a nested fallback request.

- **Fixed** — Memory `str_replace` now counts disjoint matches in large files
  while keeping only the first ten locations for its ambiguity diagnostic.

- **Fixed** — Local `Jobs.wait/3` and `wait_job` count time spent in the job
  store's mailbox toward the requested wait. When that time is used up, the
  store can return the current job status during the call's five-second grace period.

- **Changed** — `Eval.Report.format/1` now lists how many times each evaluator
  skipped, including evaluators that skipped every attempt.

- **Changed** — Tool arguments annotated with `nonempty_list(T)` or `[T, ...]`
  now require at least one element of type `T`. The untyped forms
  `nonempty_list()` and `[...]` also require at least one element. Use
  `list(T)` to accept empty batches. Resume continuations that recorded the
  earlier tool schema with their original tool definition.

- **Changed** — A memory file view whose range starts inside the file and ends
  past its last line now returns the remaining numbered lines. Paginators can
  recognize the final partial page by its length. A start past EOF still
  returns a range error.

- **Changed** — `Jobs.notify_server/2` sets the Server request ID to the job
  ID. If the call exits, match `{:error, {:delivery_unconfirmed, job_id}}` in place of
  `{:error, {:exit, reason}}`. The former exit reason could contain the full
  job output. The Server can still process a notification after a timeout.
  Admission errors such as `{:error, :queue_full}` retain their existing shape.

- **Changed** — `Eval.tool_called/2` now raises `ArgumentError` when an option
  is unknown or repeated, the count is invalid, or the argument filter has the
  wrong type or arity. Use `:times` for an exact non-negative integer count and
  `:args` for a one-argument filter. Omit `:times` or pass `nil` to require at
  least one matching call.

- **Added** — `Server.abort_run(server, run_id)` cancels the active run shown
  in a `:run_started` event. A stale cancel button gets `{:error, :run_not_active}`
  when a different turn has started.

- **Docs** — Corrected the claim that repeating `Server.abort/1` is harmless.
  Each call acts on the work current at the time the Server handles it.

- **Changed** — Server submissions now reject invalid `:request_id` values
  with `{:error, :invalid_request_id}` before starting or queuing work.
  Supply 1 to 512 bytes of valid UTF-8. For an opaque binary, use
  `Base.url_encode64(id, padding: false)` if the encoded text fits, or use a
  hex-encoded digest. Omission, `nil` and `false` still generate an ID.

- **Docs** — The PubSub catalog now lists Session pause and resume, identifies
  the run as the source of approval requests, and explains how to read token
  usage from `:run_finished` and observe compaction through OpenTelemetry.

- **Fixed** — The Server now emits the documented `:server_request_queued`
  event when a request enters the pending queue. Subscribers can use its
  request ID and insertion position to show which requests are waiting.

- **Fixed** — Terminal events from a continuation-enabled Server now report
  the execution status and record revision at the end of the attempt,
  including the revision confirmed during an abort.

- **Fixed** — A continuation-enabled Server keeps its confirmed history, model,
  usage and continuation reference when a new turn or resume returns a run
  error before its writer registers. A failed new turn releases the queue.
  After a failed resume, queued requests wait for explicit recovery.

- **Changed** — Server requests reject malformed prompts before starting a run
  or reserving queue space. Match `{:error, :invalid_prompt}` or
  `{:error, {:invalid_prompt_part, index}}` at submission. Previously these
  errors surfaced inside a `RunError` after admission and could leave a
  continuation-enabled Server blocked before its first record existed.

- **Changed** — Run and Server request functions raise `ArgumentError` in the
  caller for a malformed `:message_history` option. Restore saved ExAgent JSON
  with `ExAgent.Message.from_json/1` before passing the history. Previously a
  failed Server request could replace confirmed conversation history with raw maps.

- **Fixed** — `Eval.tool_called/2` and `Eval.judge/1` fail the criterion when a
  function target supplies malformed message history. A list of raw JSON maps
  previously looked like an empty transcript. Restore persisted ExAgent history
  with `ExAgent.Message.from_json/1` before returning it from the target.

- **Changed** — `Memory.tool/2` raises `ArgumentError` for unknown, duplicate
  or non-atom option keys. For read-only memory, pass `read_only: true` once.
  The misspelling `readonly: true` previously built a writable tool.

- **Fixed** — Memory's `insert` command preserves CRLF line endings in files
  that use them throughout, including when appending at the end.

- **Fixed** — RepeatGuard's synthetic notes now omit the timestamp so model
  adapters can compare the full message prefix across successive requests.

- **Fixed** — Tool Search matches canonically equivalent Unicode keywords in
  queries and catalogue entries, including composed and decomposed accents.

- **Changed** — `Eval.Case.new/3` raises `ArgumentError` for malformed option
  lists and unknown or duplicate keys. Use `:expected` for the reference answer,
  `:metadata` for custom case attributes and `:run_opts` for target options.

- **Fixed** — Native structured output now reports JSON Schema violations with
  the same path, keyword and message as tool argument validation. These details
  also appear in the reason when output retries are exhausted.

- **Fixed** — Structured output schemas now declare integer items for arrays
  of `:id` and string items for arrays of `:binary` or `:binary_id`, including
  nested arrays. Send integer IDs as JSON numbers and omit null elements.
  Fields and array items declared as `Ecto.UUID` now advertise a string with
  `format: "uuid"`. Complete pending continuations that use an affected output
  schema before upgrading.

- **Fixed** — Structured output schemas reflect integer and float
  `:not_equal_to` constraints from Ecto's `validate_number/3`. For example,
  a model can now see that a calibration offset must differ from zero.

- **Fixed** — Reviewer prompts now use a neutral omission notice when
  shortening the task, reference answer or final answer. Long verdict reasons
  use the same notice. Previously these fields were labelled as tool results.

- **Fixed** — `Tool.OutputLimit` drops an invalid UTF-8 hint from
  `:on_truncate`. Previously, the bytes before the first invalid sequence
  could point the model to a different stored result.

- **Changed** — `ExAgent.run/3`, `run!/3`, `resume/3` and the run and resume
  streams require a keyword list for options. A string key such as
  `"deadline"` previously allowed execution to proceed without the requested
  deadline. Pass `deadline: value`. Malformed options raise `ArgumentError`
  immediately, including when constructing a stream. The same check runs in the
  caller for `ExAgent.Server.chat/3`, `send_message/3`, `steer/3`, `stream/3`
  and `resume/2`, before a request can enter the Server's queue.

- **Fixed** — `Jobs.agent_tool/1` checks that the child's `:run_opts` are a
  keyword list. Invalid static options raise at construction. If the host's
  function returns malformed options, the tool reports `"not_started"`
  before submitting the job. Use atom keys such as `:deadline`.

- **Changed** — `ExAgent.Jobs.start_link/1` raises `ArgumentError` before
  starting the store if its options contain an unknown or duplicate key.
  Correct misspelled limits and pass each option once. Hosts that share a
  configuration list should pass only the store's options.

- **Changed** — `ExAgent.run/3` and its streaming variant return
  `:invalid_prompt` before calling the model for inputs such as `nil`, a lone
  map, a number or an improper list. Wrap a single content part in `[part]`.
  Encode domain data as text for the model or supply it to callbacks in `:deps`.
  Prompt text and the string fields of content parts must be valid UTF-8.
  Decode other character encodings in the host or send binary data as a base64 file part.

- **Changed** — Single-agent runs, resumes and Server requests reject a
  non-nil `:usage_limits` call option that previously allowed work to proceed
  under the agent's existing budget. Move the limits to `ExAgent.new/1` or
  pass an agent configured for that invocation. The run error reason is
  `{:unsupported, {:run_option, :usage_limits}}`.

- **Changed** — `Eval.run/3` raises `ArgumentError` for unknown or duplicate
  suite options before starting a target. Supply each option once. If a host
  shares a configuration list, select the suite keys with `Keyword.take/2`
  and pass target options under `:run_opts`. Set `:timeout` and
  `:evaluator_timeout` to durations of `1..4_294_967_295` milliseconds.
  Larger integers now raise before any target runs.

- **Documentation** — The tools guide explains how the number of online BEAM
  schedulers limits concurrent calls within a parallel tool batch.

- **Fixed** — The continuation job recipe routes a redelivery with an expired
  lease to host recovery so the Oban demo stops snoozing that job.

- **Fixed** — A tool diagnostic containing invalid UTF-8 can now be sent back
  to the model and saved in a continuation. Invalid bytes become `?` in the
  message history. List diagnostics that cannot be encoded as JSON retain
  their failure or retry status.

- **Added** — Tool Search uses top-level argument names when a query has no
  matches in tool names or descriptions. On restore, a shortened search from
  an earlier version can now find a tool by its argument names.
  When upgrading a running node, call `ExAgent.Tool.Search.new/1` again and
  start the replacement Server with the rebuilt agent and catalogue.

- **Fixed** — `Eval.tool_called/2` counts a named call even when its arguments
  are malformed. A `times: 0` check now fails if the model attempted that call.
  Use `args: fn _ -> true end` to count only calls with decodable argument maps
  (including calls with absent arguments).

- **Changed** — Transcripts for reviewers and advisors now number tool calls,
  matching results and matching runtime retries so reviewers can attribute
  each result or correction to its call.
  When the runtime omits a tool result, the transcript explicitly marks the missing value.

- **Fixed** — A background tool or `Jobs.start/3` callback that returns
  `{:retry, reason}` or `{:unknown, reason}` now finishes as `:failed` with
  that diagnostic. For an unknown outcome, the message asks the caller to
  verify the effect before retrying. Use `{:ok, value}` to return either tuple as data.

- **Fixed** — `Eval.Report.format/1` replaces invalid UTF-8 in console reports
  so a diagnostic copied from stderr can be printed alongside other failures.

- **Fixed** — `Eval.contains/1` now skips empty reference terms for structured
  outputs as well as text, preventing a false regression when the output type changes.

- **Documentation** — The coordination guide explains how to retry a shared
  state change safely when a caller or tool times out before receiving its reply.

- **Fixed** — Structured output schemas now describe the types and reflected
  constraints of virtual fields that the Ecto changeset marks as required.
  Resume pending runs that use those definitions on the version that created
  them. A continuation bound to the earlier output schema can report
  `:continuation_output_changed` after upgrade.

- **Fixed** — Overlapping Ecto `validate_required/2` calls now produce a valid
  `required` list for structured output in both tool and native modes.

- **Documentation** — The PostgreSQL snapshot and memory guides now explain how to serialize first-time schema creation across replicas.

- **Fixed** — `Store.Postgres` and `Memory.Postgres` reject invalid table
  options before issuing SQL. A misspelled option or an explicit `table: nil`
  previously sent writes to the default table. Pass the Repo alone for the
  default, or `{Repo, table: "archive"}` for a custom table.

- **Fixed** — The memory tool can display a short line range from a large
  host-seeded file without allocating a list of all its numbered lines.

- **Fixed** — ReqLLM now identifies a Finch connection failure or a timed-out
  wait for a stream event in `RequestError.transport`. With
  `retry_transport: true`, Fallback can make another request if the failure
  preceded the first event. The provider may bill the first attempt.

- **Fixed** — A run deadline could extend a ReqLLM candidate's receive timeout
  to the entire remaining run time. Direct and fallback requests now resolve
  the request or instance timeout first, then cap it at the remaining time.
  Use `nil` to inherit a timeout. An invalid selected value such as `false`
  returns a request error before HTTP dispatch.

- **Fixed** — ReqLLM rejects `max_tokens: false` before sending a streaming
  request or a buffered request with `reasoning_mode: :none`. Use `nil` to
  select the default of 4096 tokens in these profiles.

- **Changed** — `ExAgent.Message.from_json/1` rejects histories with misplaced
  message parts, invalid message roots or a `parts` field that is not an array.
  Snapshots use the same checks. Custom history writers should encode an empty
  parts list as `[]`.

- **Changed** — JSON history and persisted continuations now store a tool's
  `nil` result as null and a result such as `:settled` as `"settled"`, like
  the same atom inside a map. Booleans keep their JSON type. Strings written by
  earlier versions, including `"nil"` and `":settled"`, keep their exact text.
  During a rolling upgrade, keep runs that depend on the new representations
  on updated workers through completion. Older writers can turn null back into
  a string or compute a different outcome hash from a live atom.

- **Fixed** — Starting or resuming a persisted run now rejects an invalid
  monotonic `:deadline` or UTC `:deadline_at` before any model call or record
  change. Previously, combining deadlines could hide an invalid value.

- **Added** — Tools and output validators can raise `ExAgent.ModelRetry` with
  a binary `:message` keyword, using the same retry budget as the string form.

- **Fixed** — If the guardian of a public run stream dies during enumeration,
  the consumer now receives the failure without an extra one-second cleanup wait.
  Halting also stops a worker trapping exits when its guardian dies during close.

- **Added** — `deftool` and `tool_plain` derive required object properties from
  nonempty map annotations with distinct atom field names, including maps in
  lists. Previously these arguments accepted any JSON value. Use `any()` for
  that behavior. For pending durable runs, retain the original tool definition
  until they finish.

- **Fixed** — A long user message could displace even a one-line tool result
  from a reviewer's or advisor's transcript. Shortened transcripts now leave
  room for recent activity while retaining the beginning and end of the task.

- **Added** — Eval reports include `:scored`, the number of scores behind each
  evaluator's mean and pass rate. CI can check coverage for a required criterion
  even when other evaluators score the same cases.

- Output validators and evaluation judges now recognize PASS and FAIL labels
  formatted as inline code or with Markdown underscore emphasis. A formatted
  FAIL reaches the output validator as feedback on the first review.

- Reviewers and advisors now receive every rendered transcript entry when
  the entries and separators fit within `:max_transcript_bytes`. Previously
  space reserved for omission notices could cut evidence from a transcript
  that already fit.

- **Changed** — `Eval.contains/1` drops expected terms that normalize to an
  empty string before calculating the score. An all-empty reference now
  skips. With `trim: false`, a space still matches a literal space.

- **Changed** — `ExAgent.new/1` requires positive integers for `:max_steps`
  and `:tool_timeout` and a non-negative integer for `:output_retries`.
  Tool definitions also require a non-negative `:max_retries`. Invalid values
  raise `ArgumentError` at construction. Parse environment strings to integers
  before passing them in. Previously, string limits could allow extra model
  requests and tool calls. For `:tool_timeout`, omit the option to use 30
  seconds or replace `:infinity` with a finite duration in milliseconds.

- Tools selected by a capability now receive the same execution-control
  checks before the model request. An invalid control fails the run with
  `{:invalid_tool_control, name, field}`.

- Structured output leaves inclusion and exclusion lists containing a
  non-JSON choice, such as a `Decimal`, to the Ecto changeset. Decimal choices
  previously produced string alternatives on a numeric field.

- Structured output schemas now expose finite `validate_subset/3` choices on
  scalar array items, including the stored values of mapped Ecto enums.

- The Session guide shows how to reject a delayed form submission when the
  same participant gets another turn on a draft that has since changed.

- Added `ExAgent.PubSub.unsubscribe/2` for Local and Phoenix. Custom backends
  can implement the optional callback to support callers that switch topics.

- A PubSub broadcast callback that raises, exits, throws or returns an
  unexpected value now reports `{:error, {:pubsub_broadcast_failed, module}}`.
  Server and Session can finish their work during a bus outage. The Phoenix
  adapter also propagates reported broadcast and subscription errors.

- Eval results and summaries expose `known_cost_cents`. The formatted report
  shows the known subtotal when a complete target cost is unavailable.

- Jobs now raises `ArgumentError` before submission for configured job timeouts
  above 4,294,967,295 ms. The maximum `Jobs.wait/3` duration is 4,294,962,295 ms
  and the maximum `:max_wait` for job tools is 4,294,962 seconds. Lower larger
  configured durations before upgrading, including timeouts inherited from a
  tool wrapped with `Jobs.background/2`.

- Fallback now tries the next configured model when the local retry delay
  would exhaust the deadline, including on errors without `Retry-After`.
  Previously it could return the primary's error with time left for a backup.

- Background job notifications now escape mixed-case and uppercase
  `job_output` tags in both results and errors sent to a Server conversation.

- The memory guide clarifies that concurrent whole-file writes can overwrite
  edits made since a previous read. The default memory tool description now
  recommends `str_replace` for small edits.

- `Memory.update/3` rejects a struct returned in place of the file map with
  `:invalid_memory_files`. Previously an empty `MapSet` could replace existing
  files and advance their version, and a struct such as `Date` could raise.

- The asynchronous Server example now handles a persisted approval pause in
  the same receive as completion, failure and cancellation. The event catalog
  lists `:run_paused` and `:approval_decided`.

- `Eval.Report.format/1` shows `>99%` or `<1%` when rounding an intermediate
  pass rate would display `100%` or `0%`. This applies to both the suite and
  each evaluator.

- Tool macros now derive inclusive integer bounds from literal range
  annotations such as `1..5` and `-3..-1`. Calls outside the declared range
  previously passed validation and now receive an argument validation error.
  Unions such as `-1 | 0 | 1` also preserve negative numeric literals.
  Previously the negative branch let unrelated values through.

- Inspecting an approval request now omits its tool arguments. The tool
  name and identifiers remain available for diagnostics. Review interfaces
  can access the full arguments through `request.args`.

- A tool's `@doc` immediately before `deftool` or `tool_plain` now supplies
  its model-facing description in notebooks, scripts and releases with
  stripped documentation. Recompile the declaring module to embed the
  description. Use `@doc false` to leave it absent.

- Tool macros report unsupported defaults and argument patterns at compile
  time. Previously a default could register the operator itself as a required
  parameter. For optional arguments, define the schema with `ExAgent.Tool.new/1`
  and handle an omitted key in the callback.

- `deftool` and `tool_plain` now enforce their Elixir `when` guards on
  direct calls and agent tool calls. Previously a call outside the guard
  could execute the body and return success. Use an explicit JSON Schema
  to make constraints visible to the model during argument validation.

- Eval treats malformed optional usage, request, tool-call and cost metrics
  from function targets as missing. Previously one case could abort the
  entire report or reduce a token subtotal by supplying a negative count.

- Background jobs use bounded Elixir inspect text when a result map contains
  keys that encode to the same JSON name. Previously a JSON reader could
  silently discard one of the values in the stored result.

- Tool search splits acronym prefixes in operation names. Searching for
  `DB instances` now finds `DescribeDBInstances`. For a partial name,
  use its original casing or separate words instead of `dbinstances`.

- Direct MCP tool calls now return a local encoding error when two Elixir
  map keys encode to the same JSON member name, including in nested arguments.
  Previously a server could receive both names and silently discard a value.

- MCP tool calls with empty `content` now report `:invalid_tool_result`
  if the server supplies a non-object `structuredContent`. Both transports
  previously returned an empty success in this case.

- When a changeset applies several list-based inclusion or exclusion rules
  to one output field, the schema now lists their common allowed values and
  all excluded values. Previously one rule could hide another from the model.

- Structured output schemas now describe every dimension of nested Ecto
  arrays. A list of maps also advertises object elements, so a model can
  see the expected shape before it returns a result.

- Structured outputs now advertise standard JSON Schema `date` and
  `date-time` formats for Ecto dates and UTC timestamps, including array
  elements. Local times and naive datetimes are strings and can omit the offset.

- `Eval.judge/1` now shows the task text and file name when a multimodal
  case uses Elixir atoms for its content types. A judge previously saw
  image placeholders for both and could score an answer against the wrong task.

- Elixir model adapters can use atom or string keys for background agent
  submission, job status, waiting, cancellation, memory commands and advisor
  questions. Previously the schema accepted atom keys, but a job call could
  fail, memory could report a missing command, and `%{question: "..."}`
  could abort the parent run before the advisor received the question.

- Skill names now support lowercase Unicode names such as `revisión` and
  `技能`. Constructors and directory imports normalize names to NFKC before
  checking the 64-code-point limit and catalog uniqueness. A trailing
  line feed previously passed validation and could leave the advertised
  skill unusable. Remove it from affected names before importing them.

- Skill discovery now rejects a `SKILL.md` whose instruction body contains
  invalid UTF-8. Previously the model could see the skill in its catalog
  and encounter the error only when it tried to load it.

- MCP stdio discovery now returns `{:error, :invalid_tools}` if a page
  lacks a `tools` list. Previously the client could report a partial
  catalogue as complete. Servers with an empty page should send `"tools": []`.

- MCP stdio now returns `{:error, :invalid_tool_result}` when a tool reply
  lacks a content list or has a non-boolean `isError`. Previously a malformed
  reply could expose envelope metadata such as `_meta` in the tool text.
  Servers returning only structured data should send `content: []` alongside
  `structuredContent`.

- The memory tool accepts whole-valued JSON numbers for line positions.
  A model can now read lines with `view_range: [2.0, -1.0]` or insert
  after line `1.0` on its first attempt.

- Parallel skill loads now survive history imports that put each tool result
  in a separate message. All successfully loaded skills keep their tools and
  their recorded instructions after compaction.

- `Eval.judge/1` now calls the configured reviewer for a function target
  that returns only its output. This can incur reviewer cost where the
  evaluator previously failed before making a request. A malformed transcript
  fails locally. Missing or malformed `:new_messages` also produces a short
  `tool_called` failure reason without including the target's metadata.

- The `Tool.RepeatGuard` prompt now asks the model to check the latest
  result when a call repeats. A stateful tool can return a new value for
  identical arguments.

- `Tool.Search` now accepts exact tool names on separate lines or separated
  by tabs. A keyword match could previously displace a named tool in these lists.
  Elixir model adapters can also pass `%{query: "..."}` to `search_tools`.
  Previously this passed argument validation and then failed during execution.
  When loading older histories, a full search result keeps its recorded names.
  A shortened result is reconstructed using the corrected query.

- A local `Jobs.wait/3` call that timed out while the store was stalled could
  suppress the job's completion notification if its caller stayed alive.
  The store now checks the call deadline before replying to that waiter.

- If casting structured output raises again while ExAgent gathers validation
  errors, the model now receives a generic error and can use its remaining
  output retries. Previously the second exception ended the run.

- Structured outputs with `{:array, Ecto.Enum}` now advertise the allowed
  integer or string storage values for each element. A model following the
  schema can select a valid value on its first attempt.

- Structured output now works with nested Ecto schemas that omit
  `changeset/2`. The default requires single embeds and accepts an empty
  or omitted embedded list. A custom changeset that raises on missing
  input can now return a validation error even when its schema has embeds.

- Macro-defined tools now validate `list(t)` arguments just like `[t]`,
  including nested lists. Previously a scalar or an array with the wrong
  element type could reach the callback. Use `any()` if every value is valid.
  Before upgrading, finish durable runs that have saved the old tool definition,
  or keep that definition available through `:rehydrate_tools` for those runs.

- Structured output schemas now retain the tightest numeric bounds across
  `validate_number/3` calls. A `Decimal` threshold previously produced an
  invalid JSON Schema. ExAgent now leaves that threshold to the local changeset
  and includes its exact value in the validation message.

- Structured outputs now support custom Ecto validators tagged with an atom
  or other application metadata. Schema generation skips unrecognized metadata
  and the changeset still enforces the rule when validating the model's output.

- Structured output retries now identify the invalid field inside an Ecto
  embed. For example, an error in the second receipt item carries
  `path: ["items", 1, "name"]`. Previously a validation failure confined to
  embedded records could return an empty error list.

- The memory tool's `str_replace` command rejects overlapping matches. For
  example, replacing `---` in `----` previously edited the first three dashes.
  Supply enough surrounding text to identify the intended occurrence.

- Eval results retain the reported `run_status`. The summary counts
  `paused_runs` and the text report identifies their cases and attempts.
  Approval tests can still pass when their evaluator expects the run to pause.

- `Jobs.agent_tool/1` reports a failed job with an approval message when the
  child agent pauses. Previously it reported success with an empty result.
  The host can review and resume the pending continuation.

- `ExAgent.resume_stream/3` with a missing reference now yields one terminal
  error. It previously started a fresh run and could invoke models and tools.
  With valid continuation configuration, both resume APIs return
  `:continuation_conflict` for an incomplete reference.

- `Server.health/1` includes `:agent_id`. The LiveView recipe verifies both
  the namespace and the agent ID of the resolved conversation on mount and
  when resolving a target for a server operation. Reviewers following the same
  request now see its approval status update when another view decides through the Server.

- A tool batch rejected before dispatch because its per-return payload limit
  is too small reports `:tool_return` with the required reservation size.
  Insufficient space for the batch in history still reports `:history`.

- An ambiguous memory `str_replace` reports the exact match count and the
  line numbers of the first ten occurrences. Additional matches are counted
  in the diagnostic.

- ETS memory gives each stored record a fresh version across owner restarts
  within the same VM. An in-flight update now retries against a recreated
  scope instead of overwriting its new files.

- `Models.Test` streams only nonempty text chunks. Whitespace is preserved
  exactly. Tests that count text callbacks receive fewer events for the same
  response, and empty separators no longer consume the run's chunk allowance.

- Runs skip building intermediate progress reports when no progress callback
  is registered. This avoids repeatedly measuring unused report data in direct
  streaming runs that consume text deltas.

- `Coordination.Flow.new/1` now rejects router and parallel definitions whose
  portable identity exceeds 65,536 encoded JSON bytes, including the
  fingerprint. Such definitions previously failed at binding or execution.
  Binding an incomplete Flow struct returns `{:error, :invalid_flow_definition}`.

- Background job errors replace invalid UTF-8 sequences with `?` before
  truncation. Querying such a failure with `job_status` or `wait_job` now
  returns the diagnostic to the agent and lets its run continue.

- Eval reports count successful target runs where every configured evaluator
  skipped in `summary.all_skipped_runs`. The console summary shows the count
  when positive so a CI pass rate can be checked against scoring coverage.

- Security fix for `Judge.approver/1`. The model may review an action only
  when its complete JSON arguments fit in 8,192 bytes. Larger or invalid
  arguments go directly to the configured escalation callback. The default
  decision is denial.

- Fallback checks the run deadline after a candidate's preflight, before
  dispatching a buffered or streaming request. If the backup has run out of
  time, the caller can still inspect the primary's error.

- Finished jobs detach result and error text from larger backing binaries.
  Direct and wrapped `ModelRetry` failures now use the same 2,048-byte
  error limit as ordinary job failures.

- A bounded transcript for a judge or advisor can retain the beginning and
  end of a recent entry that would otherwise be dropped entirely. A byte
  count marks the omitted middle.

- `Eval.tool_called/2` counts calls with absent arguments and passes `%{}`
  to the argument filter, matching the value the tool receives.

- `Tool.RepeatGuard` now associates each warning with the occurrence that
  triggered it, including when a model returns identical response structs.
  Later repetitions preserve earlier warning counts in the model request.

- `Jobs.wait/3` releases the wait and its timer when the caller exits or its
  node disconnects. The job keeps running. A lost remote waiter no longer
  suppresses a completion notification once the store observes the disconnect.

- Deferred tool discovery preserves earlier matches when a later model
  response reuses a tool call ID and the search results were shortened.
  Restoring the conversation preserves their original discovery order.

- Evaluations without evaluators skip the scoring phase and discard unused
  target histories in the worker. A slow first case can now finish after
  later cases without holding their histories in the runner.

- `Eval.run/3` warns once before execution when evaluators share a name.
  Reports continue pooling scores under that name in 2.x. Set a distinct
  `:name` on each criterion before the next major version, which is planned
  to require unique evaluator names.

- Streaming HTTP failures from ReqLLM now expose their status when the stream
  error contains a direct HTTP cause. With `Models.Fallback`, an eligible
  429 or 503 before the first event can now trigger another request. Adapters
  can return `RequestError.retry_after_ms` to set a minimum wait. If the
  wait exceeds the configured ceiling or would reach the run deadline,
  Fallback skips the remaining retries on that candidate. A backup can run
  immediately. Applications can use `retry_statuses` to control that policy.

- Jobs strips message history from its notification context at submission.
  Argument-only tools also avoid sending the unused run context to the job
  store. Context-aware tools retain access to the original messages.

- Background submission tools return `status: "unknown"` with a queryable
  job ID when an acknowledgement is lost. Previously they said
  `"not_started"` and suggested retrying even if the original job then ran.
  Match the new outcome and query `job_status`. Upgrade remote job stores
  and their clients together.

- PostgreSQL continuation scans omit other namespaces' canonical row bodies
  before returning the physical page to the application. Existing cursors,
  page limits and Store schemas continue to work.

- Evaluation results and summaries expose `token_coverage` for input and
  output. The text report labels unknown counts and partial subtotals.
  Existing numeric subtotal fields remain available to CI consumers.

- `ExAgent.Eval.Report.compare/2` also returns `common_case_count` and
  `common_case_pass_rate_delta`. CI can distinguish changes in performance
  on shared cases from changes caused by adding or removing cases.

- `ExAgent.Continuation.list_runs/2` lists a bounded page of execution
  summaries in a scoped Store, optionally filtering by status. A reviewer
  can discover pending work across agent IDs before opening a specific request.

- Applications can list pending tool decisions with
  `ExAgent.Continuation.pending/2` and submit the returned request to
  `decide/4` with their authenticated actor and authorizer. A fully approved
  request returns the reference to resume.
- Added a runnable LiveView/Oban/PostgreSQL restart demo under
  `examples/approval_demo` and task-oriented model configurations in the model guide.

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
  without fork, vendoring, patch, monkeypatch, private wire parser or Jido runtime.
  Jido AI2.3.0 locks ReqLLM1.17.1; inspected main locks1.22.0 and does not solve
  invalid-arguments normalization, usage presence, hard RAM or atomic continuation.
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
  proof-of-concept consumers. Compare Jido, LangChain, Nous and Ash AI and recommend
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
