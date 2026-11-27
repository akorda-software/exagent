# Support and release status

This checkout targets **ExAgent 3.0.0**, which is in development and not
published. The latest published release is
[2.3.0](https://hex.pm/packages/exagent/2.3.0)
([HexDocs](https://hexdocs.pm/exagent/2.3.0/)). What each published version
supports is described in its versioned documentation and in the
[changelog](changelog.md).

## 3.0.0 in development

3.0.0 is the window to fix 2.x contracts before stabilizing them. The plan,
its order and each unit's state are in the [roadmap](development/roadmap.md).
Until the release gates pass, `main` makes no support promise beyond 2.3.0.

- **Candidate contracts and migration:** see the grouped [release notes](changelog.md)
  and [2.x upgrade guide](guides/migration.md#upgrade-from-2x-to-30).
- **Reviewed base (2026-11-24):** 2,532 offline tests, 73 excluded, with
  strict docs, links, package identity and isolation checked, after a final
  independent review. The package installs and passes its smoke cases in four
  clean consumer graphs, and the generated Phoenix chat passes eight consumer
  tests with Models.Test and PostgreSQL 17.4. The approval demo covers editing,
  denial with a message and a deferred result after restart. See the
  [roadmap](development/roadmap.md) for the separate G3 and G4 gates.
- **Companion package:** candidate `exagent_dashboard` 0.1.0 is read-only
  by default. The run inspector shows delegated Frame3 pauses. Hosts can
  authorize forking saved turns and capturing supported root-only C7 runs
  for Eval. The inspector tests run on ETS and PostgreSQL against this core
  and from both Hex TARs. Publication is pending.
- **Latest real acceptance (G3, 2026-11-24):** the ChatApp consumer passed its
  35 scenarios against the OpenAI API with `openai:gpt-6-luna`
  (`:openai_responses_v1`) and 34 against the Anthropic API with
  `anthropic:claude-haiku-5-5`. Native JSON output (08) does not apply to
  Anthropic; `prompt_cache` (33) passed once Anthropic caching was added.
  `real_providers_test.exs` passed 25 of 25 on both direct APIs. On OpenRouter, `:chat_tools_v1` with `openai/gpt-6-luna`
  passed its three qualification cases and `:openrouter_chat_tools_v1` passed
  the five selected integration cases on two models. MCP stdio passed against
  two official third-party servers in a network-less sandbox and against the
  official Python SDK.

## Published releases

| Version | Date | Kind |
|---|---|---|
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
