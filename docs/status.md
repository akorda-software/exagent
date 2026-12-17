# Support and release status

ExAgent 3.2.2 is a maintenance release for 3.2.x. All stable APIs and
`ExAgent.Store` format level `1` remain compatible, so existing databases need
no migration. See the [changelog](changelog.md) and
[upgrade guide](guides/migration.md#upgrade-from-321-to-322).

## 3.2.2 verification

The live provider qualifications below belong to their dated releases; this
patch was verified offline using scripted models, local HTTP/SSE fixtures, ETS
and a private PostgreSQL 17.4 cluster (no paid provider calls).

- **Full validation gate (`bin/check --partitions 9 --integrations`).** Passed
  all 21 stages on Elixir 1.20.0 / OTP 29: **5,081** core offline cases across
  9 isolated partitions, **37** Dashboard, **10** Ash and **15** Kino tests,
  clean Dialyzer across all four Mix projects (zero unfiltered warnings, zero
  unnecessary skips), strict ExDoc and HTML/Markdown/EPUB link verification,
  optional-dependency probes (`without_ecto`, `without_nx`, `without_crontab`),
  and byte-identical Hex TAR isolation checks.
- **PostgreSQL 17.4.** Private PostgreSQL 17.4 passed **457** core SQL tests
  (453 tests + 4 properties) and **4** Dashboard SQL tests on `postgrex 0.23.1`
  and `oban 2.24.3`.
- **Clean TAR consumer profiles & dependency audit.** All five repository
  lockfiles passed `mix hex.audit` with zero advisories and zero retired
  packages, and `toml` is removed from every lockfile via LLMDB `2026.12.2` /
  ReqLLM `1.33.0`. On Elixir 1.18.4 / OTP 28, all four clean TAR consumer
  profiles (`none`, `api`, `sdk`, `exporter`) passed **8/8** runtime contracts
  with **zero** dependency compiler warnings (`exit 0`). On Elixir 1.20.0 /
  OTP 29, `none`, `api` and `sdk` passed **8/8** contracts with **zero**
  compiler warnings, and `exporter` passed **8/8** contracts with only the 9
  upstream `gproc 1.2.0` OTP 29 diagnostics (held back by `grpcbox 0.18.0`,
  test-only in ExAgent).

## 3.2.1 verification

The live provider qualifications below belong to their dated releases; this
patch was verified offline using scripted models, local HTTP/SSE fixtures, ETS
and private PostgreSQL clusters (no paid provider calls).

- **Runtime matrix and test suites.** Three consecutive full runs of
  `bin/check --partitions 9 --integrations` passed on Elixir 1.20.0 / OTP 29
  (including a constrained 2-scheduler pass and an 8-seed cluster-chaos + soak
  pass), with **5,081** core offline cases, **37** Dashboard, **10** Ash and
  **15** Kino tests passing per run and clean Dialyzer across all four Mix
  projects on Elixir 1.18.4 / OTP 28, 1.19.7 / OTP 28 and 1.20.0 / OTP 29 (zero
  obsolete filters). Private PostgreSQL **17.4** and **18.7** each passed **457**
  core and **4** Dashboard SQL tests.
- **Upgrade and rollback compatibility.** Compared directly against the
  published `3.2.0` Hex archive, the package preserves exports, stability
  tiers, struct fields (760 defaults), 363 types and required callbacks across
  all 117 stable and 88 candidate modules. PostgreSQL schema dumps match byte
  for byte for unified migration versions `1` and `2` (default and custom table
  names). Separate VMs read and resumed 12 records in both directions
  (`3.2.0 → 3.2.1` and `3.2.1 → 3.2.0`) across PostgreSQL 18.7 restarts using
  both inline and segmented layouts — covering pending approvals, delegated
  runs, workflow continuations and actor checkpoints.
- **Fault injection and 20-minute soak.** Across three BEAM nodes and
  PostgreSQL 18.7, 16 injected failures exercised 316 operations: 311 completed
  and 5 remained open as `:uncertain` (184 confirmed writes, 2 lost model
  responses reconciled from the scripted model's independent receipt, and zero
  duplicate effects, unexpected deliveries or unmarked losses).
- **Interoperability, load and retention.** Generated Phoenix hosts ran with
  and without authentication, AI SDK `7.0.183` decoded 14 streams, MCP interop
  exercised Python SDK `2.2.0`, TypeScript SDK `2.4.0` and two local servers,
  and OpenTelemetry Collector `0.162.0` delivered traces and histograms to the
  local receiver. On PostgreSQL 17.4 and 18.7, both storage layouts retained
  the expected 300 admission receipts across three waves; local probes also
  covered 1,000 MCP lifecycles, 100 streams under backpressure and an 800-step
  run.
- **Dependency diagnostics.** All five lockfiles passed `mix hex.audit`, and
  all four clean TAR consumer profiles passed their runtime contracts on Elixir
  1.18 and 1.20. Strict dependency compilation still reports upstream warnings
  from TOML `0.7.0` (and `gproc 1.2.0` on OTP 29 with the test exporter); no
  local patches, forks or overrides are used.

## 3.2.0 verification

- **Runtime, compatibility and test suites.** Compared directly against the
  published `3.0.0` and `3.1.0` Hex packages: zero public removals across all
  117 stable modules, byte-identical unified schema v1 DDL, and verified
  3.1 → 3.2 PostgreSQL 18.7 snapshot/C7 resume and uncertain-effect
  reconciliation on both schema v1 and v2. On Elixir 1.20.0 / OTP 29 and
  Elixir 1.18.4 / OTP 28, four full offline seeds passed **4,968/4,968** cases
  with zero intermittent failures; `bin/check --partitions 9` passed all
  stages with 4 clean Dialyzer projects (zero unfiltered warnings, zero
  obsolete filters), 53/53 executable documentation examples, zero ExDoc/link
  errors across 245 HTML / 244 Markdown / 243 EPUB pages, and byte-identical
  Hex TAR verification. Private PostgreSQL 18.7 passed all migration,
  checkpoint-store, and coordination recipe suites (including 51×2 concurrent
  coordination stress repetitions offline and on PostgreSQL).
- **Live Anthropic qualification with stock ReqLLM 1.32.0 (2026-12-07).**
  - `anthropic:claude-haiku-5-5`: `g3` qualification (**12/12**), `coord32`
    (**7/7**), `coordload32` (**6/6** with private PostgreSQL 18.7, 64-actor
    fan-out, 50-trial cancellation race, 12-step durable composition crash
    recovery, process relay and 10-minute soak with `[-1, 0]` process delta,
    `+5.96 MB` max memory drift and `0` new ETS tables), `erase30`, `media`
    (`anthropic_files`), `citations` (**2/2**), `integration` (**12/12**) and
    `evalk33` all passed. `stress32` passed **60/61** oracles (8/9 cases;
    30-turn tool loop, ETS/JSON history roundtrip, adaptive reasoning replay,
    prompt caching, 100 nested tool extractions + strict native, 20 stream
    interrupts, error surface; `large_context` recovered 4/4 needles in order
    with extra prose on its synthetic repetitive filler). A controlled 7-trial
    long-context diagnostic on a realistic **598,653-token** archival corpus
    passed **3/3 exact** (Haiku 5.5 2/2, Sonnet 5.5 1/1).
  - `anthropic:claude-sonnet-5-5`: passed **9/9** live checks (text sync/stream,
    tools + signed reasoning replay, Ecto `output_mode: :native` with
    `output_strict: true` in 1 turn sync/stream, closed JSON Schema
    `output_mode: :tool` in 1 turn sync/stream, and tools + strict Ecto).
  - Other providers (OpenAI, Gemini, OpenRouter, Azure, Bedrock) rely on stock
    ReqLLM 1.32.0 and offline/loopback contract suites without fresh live
    re-qualification on 3.2.0.
- **Companion releases.** `exagent_dashboard` (`0.1.0`, `exagent ~> 3.1`),
  `kino_exagent` (`0.2.0`, `exagent ~> 3.1`), and `exagent_ash` (`0.1.0`,
  `exagent ~> 3.0`) remain candidates pending independent publication; all
  three pass strict compilation and offline suites against 3.2.0.
  [Try the companion packages](guides/getting-started.md#try-local-release-candidates-together)

## 3.1.0 verification

- **Runtime and test suites.** On Elixir 1.20.0 / OTP 29, `bin/check --partitions 9`
  passed all 19 stages with **4,653 offline tests and 15 properties**, zero
  unfiltered Dialyzer warnings and zero obsolete filters across all four Mix
  projects, 53/53 executable documentation examples, and byte-identical Hex TAR
  verification. Private PostgreSQL 17.4 passed **439 core tests + 4 properties**
  and **4 Dashboard tests**. The offline `ReqLLM main` canary passed all 4,668
  cases.
- **Live structured-output qualification (`mix exagent.qualify --suite structured_output`, 2026-11-29).**
  `openai:gpt-6-luna` passed **56/56** cells (18/18 strict),
  `anthropic:claude-haiku-5-5` passed **46/46** (8/8 strict), and
  `google:gemini-3.5-flash-lite` passed **19/19** non-rate-limited cells (11 hit
  HTTP 429, concentrated in `union_*` and `object_list_*`, leaving those two
  shapes largely unmeasured on Gemini; native mode is not applicable on Gemini).
  OpenAI Chat strict native output and local server native output remain
  unqualified live.
- **Live 3.1 feature proofs (2026-11-30).** `strict_tools: true` with parallel
  `deftool` calls (including an optional nullable parameter) passed buffered and
  streamed on `openai:gpt-6-luna`; guarded `Server` `:tool` override turn 1
  followed by a plain-text turn 2 passed on `openai:gpt-6-luna` and
  `anthropic:claude-haiku-5-5` (Gemini, Chat Completions and Bedrock remain
  unmeasured for this history pattern); and `ExAgent.Optimize.reflect/3`
  improved an unseen holdout from `0.0` to `1.0` in 1 iteration on
  `openai:gpt-6-luna`. Azure Responses `strict_tools: true` awaits live
  qualification.
- **Companion releases.** `exagent_dashboard` (`0.1.0`, `exagent ~> 3.1`),
  `kino_exagent` (`0.2.0`, `exagent ~> 3.1`), and `exagent_ash` (`0.1.0`,
  `exagent ~> 3.0`) are candidates pending independent publication.
  [Try the companion packages](guides/getting-started.md#try-local-release-candidates-together)

## 3.0.0 baseline verification

- **Runtime and test suites.** Elixir 1.18.4 / OTP 28 and Elixir 1.20.0 /
  OTP 29 each passed 4,381 offline and 427 PostgreSQL tests in the runtime
  matrix. Later Elixir 1.20.0 / OTP 29 runs passed 4,445+ offline and 436+
  PostgreSQL tests. Dialyzer passed in all four Mix projects.
- **Six-hour PostgreSQL soak.** The generated chat, jobs and approvals
  workload ran 5,654 cases with 254 injected faults and zero duplicate
  effects. The gate exited 1 because one VM's startup memory grew at
  1.010 MiB/min against a 1 MiB/min threshold.
  [Soak evidence](development/roadmap.md#estado)
- **Live acceptance (G3).** Selected OpenAI Responses, Anthropic Messages,
  Gemini and OpenRouter profiles were exercised against their APIs. MCP
  interoperability was exercised with third-party stdio servers and the
  official Python SDK. [Acceptance evidence](development/roadmap.md#estado)
- **Loopback profiles.** Azure OpenAI, Vertex AI, Bedrock Claude InvokeModel,
  Groq, DeepSeek, Mistral and xAI have HTTP and streaming loopback evidence.
  Ollama, LM Studio and vLLM also have loopback coverage.
  [Supported features and limits](guides/support.md#select-the-capability-you-need)
- **Live local model (P1).** Inkling-2-Mini on llama.cpp via the vLLM route
  recorded 200/200 valid tool envelopes and successful single-tool round
  trips. The exact-answer check scored 0/200.
  [Local models](guides/models-and-limits.md#local-models)
- **Tool envelope correction (P2).** A batch of complete JSON objects with a
  malformed envelope can take a correction turn with zero tool effects when
  retries are available. With retries disabled or exhausted, the malformed
  envelope fails the request. Truncated or invalid JSON, non-object arguments,
  observable duplicate keys and stock argument errors always fail the request.
  Inkling-2-Mini recovered typed output and a streaming tool call. It recovered
  a parallel batch when asked to reissue both calls. With zero retries,
  `mix exagent.qualify` passed 4/7 cases and exited 1.
  [Tool argument envelope](guides/models-and-limits.md#tool-argument-envelope)

## Published releases

| Version | Date | Kind |
|---|---|---|
| [3.2.0](https://hex.pm/packages/exagent/3.2.0) | 2026-12-07 | Additive minor release: keyed actors, Topology, Signals/Bus/Journal/Webhooks, Jobs FIFO queue, standalone tools, ReqLLM 1.32 |
| [3.1.0](https://hex.pm/packages/exagent/3.1.0) | 2026-12-04 | Additive minor release: strict/lenient/compact output, overrides, subagents, Optimize, strict_tools |
| [3.0.0](https://hex.pm/packages/exagent/3.0.0) | 2026-11-28 | Major release with durable OTP execution and API stability tiers |
| [2.3.0](https://hex.pm/packages/exagent/2.3.0) | 2026-11-17 | Features: memory, jobs, reviewers, tool controls, evals |
| [2.2.4](https://hex.pm/packages/exagent/2.2.4) | 2026-11-16 | Dependency security and catalogue updates |
| [2.2.3](https://hex.pm/packages/exagent/2.2.3) | 2026-10-28 | Dependency refresh |
| [2.2.2](https://hex.pm/packages/exagent/2.2.2) | 2026-10-23 | Maintenance |
| [2.2.1](https://hex.pm/packages/exagent/2.2.1) | 2026-10-18 | Maintenance |
| [2.2.0](https://hex.pm/packages/exagent/2.2.0) | 2026-10-12 | Features |
| [2.1.0](https://hex.pm/packages/exagent/2.1.0) | 2026-10-08 | Features |
| [2.0.1](https://hex.pm/packages/exagent/2.0.1) | 2026-10-04 | Patch |
| [2.0.0](https://hex.pm/packages/exagent/2.0.0) | 2026-10-04 | Major: ReqLLM backend, persisted approval and continuation |

Each release is tagged `vX.Y.Z`. The GitHub release workflow publishes to Hex
and verifies the public package and documentation; see
[releasing](development/releasing.md).

## Reading support claims

- **Supported** means covered by offline contract tests and, where stated, by a
  dated real-backend acceptance with a named profile. It does not mean every
  provider, model or deployment combination.
- **Excluded tests are not passes.** Real-provider and PostgreSQL tests only run
  in their explicit profiles.
- **Content is off by default** in traces. Langfuse and Opik previews therefore
  show no input or output unless the application enables content capture.

User-facing limits are in [supported features and limits](guides/support.md)
and [known limits](guides/known-limits.md). Maintainer limits, with their
causes, are in [known limits (development)](development/known-limits.md).
Status history up to 2.3.0, with its dated receipts, is in the
[status archive](archive/2026-v2-development/status-history.md).
