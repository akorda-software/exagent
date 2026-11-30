# Documentation index

ExAgent 3.1 provides two complementary documentation tracks built from the same
release: **human-first guides** that explain what each feature simplifies with
clear working examples, and **LLM-optimized references** packed with exact
contracts, invariants and schemas for coding agents.

Upgrading from 1.x, 2.x or 3.0? Start with [Migration](migration.md).

## Start here (human track)

| Goal | Guide |
|---|---|
| See the big picture and choose the right pattern | [Mental model and architecture](mental-model.md) |
| Install ExAgent and run your first agent in 5 minutes | [Getting started](getting-started.md) |
| Understand layer ownership and extension points | [Architecture and ownership](../architecture/overview.md) |

## Core guides

| What you want to do | Guide |
|---|---|
| Define Elixir tools, permissions, guardrails and Ecto outputs | [Tools and structured output](tools-and-output.md) |
| Connect cloud or local models (Ollama/vLLM), set budgets and limits | [Models, budgets and limits](models-and-limits.md) |
| Give agents on-demand task instructions | [Skills](skills.md) |
| Remember facts and progress across sessions | [Long-term memory](memory.md) |
| Diagnose unexpected results or inspect your setup | [Troubleshooting](troubleshooting.md) |

## Production and operations

| What you want to do | Guide |
|---|---|
| Stream tokens, supervise conversations and wire LiveView / SSE / AI SDK | [Runtime and events](runtime-and-events.md) |
| Persist runs, pause for human approvals and survive deploys | [Durability and approvals](durability-and-approvals.md) |
| Erase a conversation, its branches and associated records | [Erase a conversation](durability-and-approvals.md#erase-a-conversation-and-its-branches) |
| Delegate sub-tasks, hand off turns, share state or run durable workflows | [Coordination](coordination.md) |
| Write deterministic offline tests, cassettes and CI evaluation gates | [Testing and evaluations](testing.md) |
| Export `:telemetry`, OpenTelemetry traces, Langfuse and Opik | [Observability](observability.md) |
| Connect external MCP tool servers or publish your own | [MCP](mcp.md) |

## Integration recipes

| Application need | Recipe |
|---|---|
| Persisted approval and queue wake-ups | [Continuation jobs](recipes/continuation-jobs.md) |
| Phoenix, LiveView and Oban wiring | [Framework integrations](recipes/framework-integrations.md) |
| Durable sequences and specialist selection | [Coordination recipes](recipes/coordination-recipes.md) |
| External data supplied through a tool | [Retrieval](recipes/external-retrieval.md) |
| Resuming an approved MCP request | [MCP continuation binding](recipes/mcp-continuation-binding.md) |
| OTLP through a disposable exporter VM | [Isolated exporter](recipes/otlp-isolated-transport.md) |
| OTLP through an application-owned Collector | [Collector route](recipes/otlp-collector-transport.md) |

## For LLMs and coding agents

Point coding agents (Codex, Claude Code, Cursor) directly at these
high-density, machine-oriented pages or sync them via `mix usage_rules.sync`:

| Resource | Purpose |
|---|---|
| [Coding-agent integration notes](agents.md) | API map, exact return shapes, invariants and reading route |
| [Tools & models contracts](llm/tools-and-models-contracts.md) | Exact tool/output schemas, validation vocabularies, provider profiles, compaction and limits |
| [Runtime & ops contracts](llm/runtime-and-ops-contracts.md) | Exact Server/Store/C7 continuation state machines, MCP, testing cassettes and observability specs |
| `llms.txt` & `llms-full.txt` | Generated HexDocs index and single-fetch full Markdown corpus (linked in the footer) |
| `usage-rules.md` & `usage-rules/skills/*/SKILL.md` | Bundled package rules and 11 task skills synced by `mix usage_rules.sync` |

## Reference and boundaries

- [Supported features and limits](support.md) — verified provider profiles, runtimes and deployment requirements.
- [Known limits](known-limits.md) — explicit production boundaries and guarantees.
- [Migration](migration.md) — upgrading from ExAgent 1.x or 2.x to 3.0 and from 3.0 to 3.1.
- Browse the **Modules** tab or press **/** for the complete generated API documentation.
