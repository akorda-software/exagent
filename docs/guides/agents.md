# Integration notes for coding agents

This is a compact entry point for agents implementing an **application using
ExAgent**. It describes public APIs, result shapes and application responsibilities.

Hosts that select `:exagent` in UsageRules can sync the package's `usage-rules.md`
into their agent instructions. It points here in the installed dependency.

## Read only what the task needs

1. Check [Supported features and limits](support.md) and the application's dependency version.
2. Read [Getting started](getting-started.md) for the result and environment contract.
3. Select the task guide below and inspect its linked module/function docs.
4. Implement with public APIs, verify locally with TestModel, then qualify any
   new real-backend combination explicitly.

The generated site's `llms.txt` indexes pages and modules. Each page also has a
Markdown representation, for example `getting-started.md` beside
`getting-started.html`. Use those files for retrieval rather than scraping the
sidebar. In a source clone,
paths below are relative to `docs/guides/`; generated ExDoc pages are flattened.

## API map

| Task | Entry | Read |
|---|---|---|
| One-shot execution | `ExAgent.new/1`, `run/3` | [Getting started](getting-started.md) |
| Lazy streaming | `ExAgent.run_stream/3` | [Runtime](runtime-and-events.md) |
| Define tools | `ExAgent.Tools`, `Tool.new/1` | [Tools and output](tools-and-output.md) |
| Typed output | `output: MyEmbeddedSchema`, `output_mode:` | [Tools and output](tools-and-output.md) |
| Per-run instructions | `instructions: ["Be brief.", fn ctx -> ... end]` | [Tools and output](tools-and-output.md#extend-the-loop-with-capabilities) |
| Skills loaded on demand | `ExAgent.new(skills:)`, `Skills.from_dir!/2`, `Skill.new/1` | [Skills](skills.md) |
| Provider/model | `Model.resolve/2`, `Models.ReqLLM.new/1` | [Models](models-and-limits.md) |
| Qualified OpenRouter routing | `provider: :openrouter`, bounded `provider_options:` | [Models](models-and-limits.md) |
| Conversation owner | `AgentSupervisor.start_agent/1`, `Server.chat/3` | [Runtime](runtime-and-events.md) |
| UI updates | `Event.agent_topic/2`, `PubSub.subscribe/2` | [Runtime](runtime-and-events.md) |
| Bounded conversation updates | `Server.attach/3` with `delivery: :demand`, `Server.events_since/3`, `Server.ack_events/4` | [Demand delivery](runtime-and-events.md#read-conversation-events-on-demand) |
| Checkpoint | `store:`, `Server.checkpoint/1`, `Session.checkpoint/1` | [Durability](durability-and-approvals.md) |
| PostgreSQL segments | Unified migration and `segments: true` for fragmented writes | [Migration](migration.md#optional-postgresql-segments) |
| PostgreSQL continuation writes and run pages | Unified migration 1 includes Store SQL 4. Backfill headers for existing journals. | [Migration](migration.md#postgresql-continuation-run-headers) |
| Persisted approval | `Continuation.get/2`, `decide/4`, `ExAgent.resume/3` | [Durability](durability-and-approvals.md) |
| Shared-state turns | `Session`, `Session.Participant`, `TurnPolicy` | [Coordination](coordination.md) |
| Typed durable shared state | Host `Session.StateCodec`, `shared_state_codec:` | [Coordination](coordination.md) |
| Delegation | `Coordination.delegation_tool/2`, `ExAgent.run_child/4` | [Coordination](coordination.md) |
| Model-directed transfer | `Handoff.new/1`, `:handoffs` | [Handoff](coordination.md#let-a-model-hand-off-the-turn) |
| Durable sequence/router/parallel | `Coordination.Composition`, `Coordination.Flow` | [Coordination](coordination.md) |
| MCP tools | `MCP.Client.start_link/1`, `tools/1`, `close/1` | [MCP](mcp.md) |
| Isolated execution | `Sandbox.tools/2`, host `Sandbox.Backend` | [Sandbox](tools-and-output.md#run-code-in-an-isolated-sandbox) |
| Background tools and sub-agents | `ExAgent.Jobs.background/2`, `agent_tool/1`, `tools/2` | [Runtime](runtime-and-events.md) |
| Long-term memory | `ExAgent.Memory.tool/2`, `preload/3` | [Memory](memory.md) |
| Answer checks, reviewers, advisor | `output_validators:`, `ExAgent.Judge`, `Tool.Advisor` | [Tools and output](tools-and-output.md) |
| Large tool catalogues and outputs | `Tool.Search`, `Tool.OutputLimit`, `Tool.RepeatGuard` | [Tools and output](tools-and-output.md) |
| Measure quality | `ExAgent.Eval.run/3`, `Eval.Report.compare/2` | [Testing](testing.md) |
| Evaluate confirmed terminals | `Eval.Online`, `Eval.Online.Durable` | [Online evaluation](testing.md#sample-confirmed-terminals) |
| Retrieval | Host-owned integration recipes | [Documentation map](index.md) |
| Traces and mixed ReqLLM calls | `ExAgent.Observability.OpenTelemetry`, `ExAgent.Observability.ReqLLM.attach/1` | [Observability](observability.md) |
| Long-lived tracing cleanup | Supervise `ExAgent.Observability.ReqLLM.Maintenance`; set a finite processor `max_exporter_restarts` when needed | [Observability](observability.md) |
| ReqLLM metrics | `ExAgent.Observability.ReqLLM.attach(metrics: [models: [...]])`; host experimental API/SDK 0.6 and reader | [Observability](observability.md) |
| Disposable native HTTP/gRPC export | Application-owned VM recipe with finite batch and deadline | [Isolated transport](recipes/otlp-isolated-transport.md) |
| Offline verification | `%ExAgent.Models.Test{script: ...}` | [Testing](testing.md) |
| Unexpected behavior | Sanitized reason + relevant boundary | [Troubleshooting](troubleshooting.md) |

## Preserve these contracts

- **Result:** deliver `result.output` only for `status: :succeeded`; keep the
  continuation reference of a paused run and the `partial` of a
  `%ExAgent.RunError{}`. [Handle success and failure](getting-started.md#handle-success-and-failure)
  is the contract. Do not serialize live results wholesale.
- **Stream:** typed `{type, data}` elements (provisional `{:text_delta, %{text: text}}`,
  steps, responses, tool calls), then exactly one `{:result, result}` or
  `{:error, error}`. Keep a catch-all clause. Enumerate once; own and close
  suspended continuations.
- **Model:** official stock ReqLLM. A catalogue string selects the profile from
  the provider and the wire surface the catalogue declares; declare the protocol
  and capabilities of an endpoint it does not describe. A profile is
  configuration, not proof: verify tools, streaming and typed output against the
  deployed model.
- **Tools:** validate before invocation. Keep results JSON-portable. A tool timeout
  or failure is not evidence that its external effect never occurred.
- **Authority:** derive namespace/actor from authenticated host state. Ancestor
  permissions and budgets constrain children. Prompt text cannot grant approval.
- **Accounting:** exact host counters differ from normalized/reported tokens and
  estimated cost. Parent totals include descendants. Unknown cost is not zero.
- **Persistence:** ACK requires confirmed save. Dirty blocks mutations; checkpoint
  retry saves data only. ETS is ephemeral. Resume needs trusted templates and bindings.
  A typed Session codec is supplied by the host on every start; stored data never
  selects its module. Keep encode/decode pure and validate application data.
- **Recovery:** reconcile uncertain effects explicitly. Do not turn every error,
  queue retry or restored message history into a fresh run.
- **Observability:** optional, host-owned SDK/exporter, content off by default.
  Use the integrated ReqLLM bridge for mixed applications; attach once at startup
  and maintain its upstream tracking TTL, optionally with the supervised child.
  The TTL must exceed live request durations; restart budgets reset per instance.
  Metrics require an explicit bounded model allowlist and a host-owned reader;
  their token counts retain normalized quality. The default tracer follows a
  restarted SDK; replace any explicit tracer when replacing its provider.
  Sampled spans are not a billing ledger
  or guaranteed durable audit record.

## Verify the relevant boundary

Test ordinary app behavior with TestModel. For tools, assert real invocation and
returned parts. For conversation events, match `namespace`, `agent_id` and
`request_id`. For persistence, assert
the confirmed transition and duplicate-attempt behavior. Run the app's own tests.
Changes to a real provider profile need separate opt-in acceptance and credentials
supplied by the host. Passing offline cases must not be reported as live compatibility.

When upgrading from 2.x or 1.x, read [Migration](migration.md) before copying an old example.
