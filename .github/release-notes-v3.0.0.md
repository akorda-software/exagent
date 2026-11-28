# ExAgent 3.0.0

ExAgent runs one-shot agents with `ExAgent.run/3` without a dedicated
agent process or database. This major release extends the supervised OTP
runtime and changes public contracts and persisted formats from 2.3.0.
[Upgrade from 2.x to 3.0](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/migration.md#upgrade-from-2x-to-30)
· [Changelog](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/changelog.md)

## Durable execution on OTP

`ExAgent.Server` owns conversations and publishes versioned events.
C7 persists approval requests, decisions and continuations so workers
can resume the confirmed revision after a restart. Durable deferrals,
timers and delegation preserve pending work in supported configurations.
Recovery requires explicit reconciliation of unconfirmed effects before
execution can proceed.
[Durability and approvals](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/durability-and-approvals.md#use-persisted-approval)

Phoenix generators scaffold LiveView chat, Oban-backed background agents
and an authenticated approvals inbox in the host application.
[Phoenix chat](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/getting-started.md#generate-a-phoenix-chat)
· [Background agents](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/runtime-and-events.md#run-work-in-the-background)
· [Approvals inbox](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/getting-started.md#generate-an-approvals-inbox)

## Providers and MCP

The release uses stock ReqLLM 1.31.0. The `:chat_tools_v1` profile exposes
plain thinking returned by Chat Completions in buffered responses and as
streaming deltas, and omits it on provider replay. Ollama, LM Studio and
vLLM can use this profile. R1.2 requires a complete
`{"arguments": {...}}` object for each tool call before effects. A batch of
complete JSON objects with a malformed envelope can take a correction turn
within the existing retry budget, with zero tool effects on that turn.
A malformed envelope fails the request when retries are disabled or exhausted.
Truncated or invalid JSON, non-object arguments, observable duplicate keys
and stock argument errors always fail the request.
[Local models](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/models-and-limits.md#local-models)
· [Tool argument envelope](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/models-and-limits.md#tool-argument-envelope)

Streamable HTTP supports MCP `2026-07-28` with Bearer challenges and OAuth
discovery helpers for host-managed authorization. With a peer that advertises
the extension, the candidate Tasks client can poll long-running calls by ID
and reconcile them through persisted continuations.
[HTTP authorization](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/mcp.md#handle-an-http-authorization-challenge)
· [MCP Tasks](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/mcp.md#call-long-running-mcp-tools)

## Evaluation and upgrades

`ExAgent.Eval` runs suites in CI with recorded model cassettes and tool
substitutes. `ExAgent.Eval.Online` samples confirmed outcomes for grading.
[Replay in CI](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/testing.md#replay-an-evaluation-suite-in-ci)
· [Online evaluation](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/testing.md#sample-confirmed-terminals)

ExDoc labels stable APIs covered by SemVer and candidate APIs that can
change in a minor release with a documented migration. HexDocs is organized
into dedicated human guides (starting with
[Mental model and architecture](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/mental-model.md))
and a coding-agent track (`usage-rules.md`, 11 package skills, dense LLM
contract pages, `llms.txt` and single-fetch `llms-full.txt`). Unified
PostgreSQL migration 1, `ExAgent.Migration.up(version: 1)`, covers new
installs and 2.x upgrades.
[API stability](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/support.md#api-stability)
· [PostgreSQL upgrade](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)

## Provider verification

On Elixir 1.20.0 / OTP 29, the verification suites passed 4,445+ offline
and 436+ PostgreSQL tests.

Live G3 acceptance covers selected OpenAI Responses, Anthropic Messages,
Gemini and OpenRouter profiles and MCP interoperability with third-party
stdio servers and the official Python SDK. Azure OpenAI, Vertex AI,
Bedrock Claude InvokeModel, Groq, DeepSeek, Mistral and xAI have HTTP and
streaming loopback coverage.

Live P1 on llama.cpp with Inkling-2-Mini via the vLLM route produced 200/200
valid tool envelopes and successful single-tool round trips. The exact-answer
check scored 0/200. Live P2 recovered typed output and a streaming tool call.
It recovered a parallel batch when asked to reissue both calls. The zero-retry
`mix exagent.qualify` run passed 4/7 cases and exited 1.
[Support and release status](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/status.md#300-verification)

Install `{:exagent, "~> 3.0.0"}` from Hex. The `exagent_dashboard`,
`exagent_ash` and `kino_exagent` companions are candidates with separate
releases pending.
[Try the companion packages](https://github.com/akorda-software/exagent/blob/v3.0.0/docs/guides/getting-started.md#try-local-release-candidates-together)
