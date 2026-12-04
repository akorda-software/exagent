# ExAgent 3.1.0

ExAgent 3.1.0 is a strictly additive minor release over 3.0.0: every stable 3.0
API and `ExAgent.Store` format level `1` remain unchanged, with no database
migration required.
[Upgrade from 3.0 to 3.1](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/migration.md#upgrade-from-30-to-31)
· [Changelog](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/changelog.md)

## Structured output and strict decoding

- **Provider-constrained decoding (candidate):** opt into `output_strict: true`
  for closed-object decoding on OpenAI Responses (`:native` and `:tool` output),
  OpenAI Chat (`:native`), and qualifying Anthropic Messages (`:native`), and
  opt into `strict_tools: true` for closed-object function tools on OpenAI/Azure
  Responses and `Models.Test`. Local JSV and Ecto validation remain authoritative
  and never mutate returned nulls.
  [Require provider-constrained output](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/tools-and-output.md#require-provider-constrained-output)
  · [Require strict function tools](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/tools-and-output.md#require-strict-function-tools)
- **Lenient repair, compact schemas and prompted unions (candidate):** opt into
  `output_repair: :lenient` across `:prompted`, `:native` and `:tool` output
  modes (including one leading `<think>…</think>` block and Ecto
  `exagent_field_aliases/0`, running `:tool` alignment only after the mandatory
  tool-argument envelope check while preserving raw `ToolCall` arguments in
  history and spans), `output_schema_format: :compact` for shorter TypeScript-style
  prompted schemas, and prompted structured unions with explicit single-key
  branch envelopes.
  [Compact and lenient output](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/tools-and-output.md#compact-prompted-schemas-and-lenient-output-repair)
- **Checks, dynamic schemas, semantic streaming and request preview (candidate):**
  add non-blocking `output_checks`, pure `ExAgent.OutputSchema.Builder`,
  `output_stream: [stream_text_fields: [...], not_null: [...]]`, optional Ecto
  `exagent_field_descriptions/0`, and zero-IO `ExAgent.preview_request/2..3`.
  Frame 3 persists non-default output policies without bumping the Store format
  level (default 3.0 agents keep byte-identical fingerprints and descriptors).

## Per-run overrides, subagents, evaluation and optimization

- **Per-run and Server per-turn output overrides (candidate):** pass `:output`
  and its six companion output options directly to `ExAgent.run/3`, `run!/3`,
  `run_stream/3`, `preview_request/3`, and guarded volatile `ExAgent.Server`
  turns (`chat/3`, `send_message/3`, `regenerate/2`). Durable continuations and
  unguarded text Servers fail closed before IO.
  [Override output per run or Server turn](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/tools-and-output.md#override-output-per-run-or-server-turn)
- **Subagent catalogs, bounded transcripts and depth limits (candidate):** bundle
  1–32 specialists behind `ExAgent.Coordination.subagent_tool/2` (strict-compatible
  closed schema), share bounded completed parent turns via `history: :transcript`,
  and cap recursive volatile delegation via relative `:max_depth` without altering
  `%ExAgent.UsageLimits{}`.
  [Subagent catalogs](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/coordination.md#subagent-catalogs-bounded-transcripts-and-depth-limits)
- **Evaluation, cache metrics and reflective optimization (candidate):** add
  `Eval.output_checks/1`, `Eval.tool_sequence/2`, `Eval.budget/1` (`unknown != 0`),
  `Message.Usage.cache_hit_ratio/1`, `Case.assert_stable_prefix/2..3`,
  `mix exagent.qualify --suite structured_output | all`, `exagent.output.checks.*`
  Telemetry metrics, and in-memory Pareto-reflective prompt/tool-description
  optimization via `ExAgent.Optimize.reflect/3` and `Optimize.Result` without
  changing `%Eval.Result{}` or published `Eval.Report` JSON v1.
  [Optimize prompts](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/testing.md#optimize-prompts-and-tool-descriptions)

## Dependencies and maintenance

- Updated locked dependencies across the checkout, including JSV 0.28.3,
  Ecto and Ecto SQL 3.15.0, ex_aws_auth 1.7.0 and tls_certificate_check 1.37.0.
  The Ash candidate requires Ash 3.39.1 for upstream authorization fixes.
  The core keeps its existing dependency ranges.
- Retired the local Unicode `minLength`/`maxLength` length override now handled
  natively by stock JSV in both supported JSON Schema drafts.
- Added a weekly automated maintenance workflow for `mix hex.audit`, outdated
  dependency reporting across all checkout graphs and the offline `ReqLLM main`
  canary.

## Verification

- **Offline and SQL:** on Elixir 1.20.0 / OTP 29, `bin/check --partitions 9`
  passed all 19 stages (**4,653 offline tests and 15 properties**, zero
  unfiltered Dialyzer warnings and zero obsolete filters across all 4 Mix
  projects, 53/53 executable documentation examples, strict ExDoc/link checks,
  and deterministic Hex TAR checks). Private PostgreSQL 17.4 passed **439 core
  tests + 4 properties** and **4 Dashboard tests**. The offline canary passed
  against upstream `ReqLLM main` (4,668 cases). After the dependency update,
  Elixir 1.18.4 / OTP 28 passed **92 focused tests**, and the Phoenix
  `gen-live` profile passed **62 checks** against its updated lock.
- **Live provider qualification (2026-11-29 / 2026-11-30):**
  - `mix exagent.qualify --suite structured_output`: `openai:gpt-6-luna` passed
    **56/56** cells (18/18 strict), `anthropic:claude-haiku-5-5` passed
    **46/46** (8/8 strict), and `google:gemini-3.5-flash-lite` passed **19/19**
    non-rate-limited cells (11 hit HTTP 429, concentrated in `union_*` and
    `object_list_*`, leaving those two shapes largely unmeasured on Gemini;
    native mode is not applicable on Gemini).
  - `strict_tools: true` with parallel `deftool` calls (including an optional
    nullable parameter) passed buffered and streamed on `openai:gpt-6-luna`.
  - Multi-turn guarded `Server` `:tool` override followed by a plain-text turn
    passed on `openai:gpt-6-luna` and `anthropic:claude-haiku-5-5` (Gemini,
    Chat Completions and Bedrock remain unmeasured for this history pattern).
  - `ExAgent.Optimize.reflect/3` improved an unseen holdout split from `0.0` to
    `1.0` in 1 iteration on `openai:gpt-6-luna`.
  - OpenAI Chat strict native output, Azure Responses `strict_tools: true`, and
    local `:ollama`/`:lmstudio`/`:vllm` native structured output remain
    unqualified live (local providers stay on `:tool` and `:prompted`).
  [Support and release status](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/status.md#310-verification)

Install `{:exagent, "~> 3.1.0"}` from Hex. Companion packages
`exagent_dashboard 0.1.0` (`~> 3.1`), `kino_exagent 0.2.0` (`~> 3.1`), and
`exagent_ash 0.1.0` (`~> 3.0`) remain candidates pending independent publication.
[Try the companion packages](https://github.com/akorda-software/exagent/blob/v3.1.0/docs/guides/getting-started.md#try-local-release-candidates-together)
