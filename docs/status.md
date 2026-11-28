# Support and release status

ExAgent 3.0.0 introduces explicit API stability tiers and a unified
PostgreSQL migration. See the [changelog](changelog.md) for the changes and
the [2.x upgrade guide](guides/migration.md#upgrade-from-2x-to-30) before
switching writers.

## 3.0.0 verification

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
- **Companion releases.** `exagent_dashboard`, `exagent_ash` and `kino_exagent`
  are 0.1.0 candidates pending independent publication.
  [Try the companion packages](guides/getting-started.md#try-local-release-candidates-together)

## Published releases

| Version | Date | Kind |
|---|---|---|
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
