# Diagnose an integration

When something goes wrong in an agent system, start by naming the exact
boundary that failed: **construction**, **model admission**, **tool
validation**, **effect execution**, **persistence** or **export**. ExAgent is
designed so every failure tells you what already happened without tempting you
to blindly replay uncertain work.

**What ExAgent gives you for fast diagnosis:**

- **`mix exagent.doctor`** — offline health check for models, JSON/Decimal
  setup, PostgreSQL schemas, Recovery indexes, catalog locks, quotas and Jobs.
- **`mix exagent.qualify`** *(candidate)* — live protocol probe against any
  cloud or local model endpoint (tools, parallel calls, streaming, typed output,
  truncation safety and cancellation).
- **Clear symptom-to-action map** — jump straight from any error tuple or
  unexpected UI behavior to the right fix.

## Inspect an installation

Run `mix exagent.doctor` from your Mix project to inspect a model profile and
installed optional integrations without making any network requests:

```sh
mix exagent.doctor --model openai:gpt-4o --profile auto
mix exagent.doctor --model test --json
```

Doctor checks:

- **Model profile & lifecycle:** resolved wire protocol, tool/streaming/native
  support, unverified model IDs, and deprecation/retirement notices.
- **Required `json.jason_decimal`:** verifies Jason decodes `Decimal` cleanly
  (if reported `missing`, compile `decimal` then run `mix deps.compile jason --force`).
- **Host services (optional):** share your descriptors in config so Doctor can
  validate PostgreSQL migrations, run headers, recovery/timer indexes, catalog
  locks, shared quotas and durable Jobs in one pass:

```elixir
config :my_app, :exagent_doctor,
  model: "openai:gpt-4o",
  store: {ExAgent.Store.Postgres, {MyApp.Repo, table: "exagent_snapshots"}},
  conversations: MyApp.Agents.Conversations,
  mcp_finch: [name: MyApp.MCPFinch, pools: %{default: [protocols: [:http1]]}]
```

Then run the checks relevant to your deployment:

```sh
mix exagent.doctor --check-store --check-recovery --check-catalog-lock
mix exagent.doctor --check-run-headers --check-catalog --json
```

- `--check-store` verifies unified ExAgent migration 1 (snapshot schema, run
  headers, keyed admissions, recovery and timer indexes) without reading
  conversation bodies.
- `--check-recovery` *(candidate)* checks the recovery sweeper index and active
  lease projections.
- `--check-catalog-lock` verifies `priv/exagent/catalog.lock` against your
  compiled durable agent definitions ([Deployment steps](migration.md#lock-durable-agent-definitions-before-deployment)).
- `--check-quota` and `--check-jobs` verify `quota_repo:` and `jobs_repo:`
  schemas inside a running host (`Mix.Tasks.Exagent.Doctor.run(["--check-quota", "--json"])`).
- In CI, `mix exagent.doctor --json` outputs a version 1 report and exits
  nonzero on any `missing` required check (see [Runtime & ops contracts](llm/runtime-and-ops-contracts.md)
  for exact check IDs and JSON fields).

## Qualify a model endpoint

Before trusting a new cloud gateway, fine-tune or local Ollama/vLLM server in
production, run the candidate `mix exagent.qualify` probe:

```sh
# Local Ollama server on loopback (no API key sent):
mix exagent.qualify --model ollama:llama3.3

# Cloud provider (reads OPENAI_API_KEY and asks for interactive confirmation):
mix exagent.qualify --model openai:gpt-4o-mini
```

Passing `--base-url` sends that provider's configured credentials to the custom
URL (use HTTPS outside loopback), and `--yes` suppresses the interactive
confirmation prompt — only pass `--base-url` with credentials meant for that
exact destination.

After interactive confirmation (or `--yes`), Qualify runs up to 10 synthetic
model requests with local marker tools and checks:

1. Single tool round-trip with envelope validation.
2. Parallel duplicate tool calls with distinct IDs in one turn.
3. Streamed tool round-trip.
4. Typed output (`:native`, `:tool` or `:prompted` based on profile).
5. Truncated tool-argument safety (verifies zero tool execution on cut-off JSON).
6. Stream cancellation (stops on first delta with zero tool execution).
7. Optional qualified token usage reporting.

Qualify runs with zero tool/output retries so endpoint envelope issues surface
immediately (`invalid_tool_arguments` or `parallel_calls_collapsed`). Pass
`--json` for a machine-readable report including observed HTTP attempt count
and estimated cost ceiling (unknown for custom `--base-url` endpoints). Use
`mix exagent.qualify` for **wire protocol compliance** and
[Testing and evaluations](testing.md) for **application answer quality**.

## Common symptoms

| Symptom | What to inspect | Next action |
|---|---|---|
| Provider resolves, but tools or streaming are rejected | Resolved profile and capabilities via `mix exagent.doctor`. | Use a qualified profile in [Models and limits](models-and-limits.md); catalogue listing alone is not tool qualification. |
| `invalid_tool_arguments` before tool execution | Argument JSON, retry budget (`max_retries` / `output_retries`) and continuation frame. | Complete objects with wrong shape auto-retry when retry budget > 0; truncated/invalid JSON stays fatal with zero effects. See [Tool argument envelope](models-and-limits.md#tool-argument-envelope). |
| `:tool_execution_failed` where history only says `"The tool failed."` | `RunError.reason` holds the tool's `{:error, reason}`. | Return `{:tool_error, msg}` for outcomes the model should see; keep `{:error, reason}` for host outages. |
| Output validation fails | Ecto changeset errors, `output_mode:` and `output_retries:`. | Tighten the prompt/schema or increase `output_retries:`; deliver output only on `:succeeded`. |
| Server returns `:busy` or `:queue_full` | `ExAgent.Server.health/1` (`pending`, `pending_bytes`). | Apply UI/caller backpressure; the Server queue is intentionally bounded and volatile. |
| Events appear in the wrong LiveView | `namespace`, `agent_id` and `request_id` on `%ExAgent.Event{}`. | Subscribe to the authenticated conversation topic and match all three fields ([Receive example](runtime-and-events.md#subscribe-before-asynchronous-admission)). |
| Calls return `:checkpoint_pending` | `CheckpointError` and `health/1` persistence status (`:unconfirmed`). | Call `ExAgent.Server.checkpoint/2` to retry saving the exact state — never re-send the user prompt. |
| `{:rate_limiter_migration_required, 1}` | Quota Repo search path and Doctor's `quota.postgres` row. | Run [quota migration 1](migration.md#share-provider-quotas-in-postgresql). |
| `:unavailable`, `{:delivery_unconfirmed, id}`, or `:result_unconfirmed` | Whether the target process existed and current state/job ID. | `:unavailable` was never sent (safe to retry); for unconfirmed delivery/results, check state before repeating ([Vocabulary](runtime-and-events.md#start-a-conversation)). |
| `start_link` raises `ArgumentError` | The option key named in the message. | Fix the invalid option (`{:restore_failed, reason}` is reserved strictly for Store load/decode errors). |
| Restore rejects stored snapshot or record | Format version, ID, policy and model/tool bindings. | Follow [Migration](migration.md); never silently discard persisted state. |
| Resumed continuation reports `:uncertain` or active claim | Current record via `ExAgent.Continuation.get/2` and external effect evidence. | Reconcile or recover explicitly instead of starting a competing fresh run. |
| MCP tool times out | Request deadline, Finch pool size and remote state. | Treat remote effects as potentially completed; reconnecting never means replaying. |
| Parent and child trace spans show different token totals | Inclusive subtree totals, provenance and completeness. | Read totals on the root span once; never add inclusive parent spans to child spans. |

## Coordination actors, signals, Jobs queue and model refusals (3.2.0)

| Symptom | Cause | What to do |
|---|---|---|
| Actor stops with `{:shutdown, :checkpoint_conflict}`, `Actors.hibernate/2` returns `{:error, :conflict}`, or `[:exagent, :actor, :checkpoint]` reports `outcome: :conflict` | Another writer (a second replica or an earlier incarnation) advanced the same checkpoint key; the CAS fence retired this writer. | Do not retry the write blindly. Reactivate with `Actors.get_or_start/4` so the actor reloads the newest checkpoint and receives `:recovered`. Keep one live writer per key (route keys to one node or accept the fence). |
| `{:error, {:unified_migration_required, 2}}` from the PostgreSQL checkpoint store | The `exagent_actor_checkpoints` relation is missing. | Add a host migration with `ExAgent.Migration.up(version: 2)` and `ExAgent.Migration.down(version: 1)`. |
| `{:error, :nonportable_checkpoint}` | Actor data contains a PID, reference, port or function. | Keep names and IDs in `data`; re-create processes, timers and sources on `:recovered`. |
| `Journal.events_since/4` returns `{:error, :cursor_expired}` | The cursor's entries were evicted (`:max_entries`/`:max_bytes`) or the Journal restarted (new epoch). | Resume from `:oldest` and deduplicate by signal ID, or read the gap from your PostgreSQL/Oban outbox. The Journal is volatile history, not a durable log. |
| `Actors.relay/2` returns `{:error, :source_retired}`; ingress outcome `:source_retired` or `:parent_retired` | A replaced or stopped source/child, or a replaced parent, sent a late signal. | Expected after replacement; drop it. Re-read `Actors.snapshot/2` if you need the current generation. |
| Actor gets `:directive_failed` with `%{target: :batch, reason: {:capacity, :directives \| :resources, count}}`, or checkpoint save/restore returns `{:error, {:capacity, :state_bytes, bytes}}` | The actor exceeded `:max_directives_per_signal`, `:max_resources` or `:max_state_bytes` configured on the `Actors` runtime. | Trim the directive batch, stop unused sources/children, or compact persisted `data` (keep large blobs outside checkpoints), or raise the runtime budget if the higher bound is intentional. Note that on `:directives`/`:resources` capacity failure the previous data is kept and no directives in that batch run; on `:state_bytes` nothing is written and an idle root stays awake until the next signal. |
| `Webhook.deliver/3` returns `{:error, {:not_sent, reason}}` | The request was refused before bytes left (DNS, connect, TLS, endpoint or CloudEvent validation). | Safe to retry from the job once the underlying cause is fixed. |
| `Webhook.deliver/3` returns `{:error, :unconfirmed}` | Bytes may have reached the peer but no HTTP status line arrived in time. | Do not retry automatically. Reconcile with the receiver by signal ID, then decide. |
| `Webhook.deliver/3` returns `{:error, {:http_status, status}}` | The peer answered 3xx–5xx. Redirects are not followed. | Treat the status as the receiver's decision; retry only on statuses your receiver documents as transient. |
| `Jobs.start/4` returns `{:error, :busy}` (`"not_started"` in submission tools), or an actor gets `:directive_failed` with `reason: :busy` | `:max_running` is full and `max_queued: 0` (the default), the FIFO is full, or notification slots are exhausted. | For non-LLM bursts set `max_queued:`; for model bursts size `:max_running` and limit calls with `ExAgent.RateLimiter` `concurrency:`. In an actor, handle `:directive_failed` and reschedule. |
| A job snapshot shows `status: :queued` (`"queued"` in tools) | The job waits in the opt-in FIFO; its deadline already runs. | Handle `:queued` like `:running` in UIs and polling; `Jobs.wait/3` covers queue wait plus execution. |
| HTTP 400 mentioning `tool_choice` on Anthropic Messages | The model rejects forced (`any`/named) tool choice. | Since 3.2.0 the ReqLLM adapter sends automatic tool choice for the models in [Forced tool choice on Claude 5.x models](models-and-limits.md#forced-tool-choice-on-claude-5-x-models). For an inline `LLMDB.Model`, declare `capabilities: %{tools: %{forced_choice: false}}`. |
| Run fails with `%ExAgent.RunError{reason: {:incomplete_response, :content_filter}}` on Anthropic | The provider returned HTTP 200 with `stop_reason: "refusal"`; stock ReqLLM 1.32 maps it to `:content_filter` and does not expose `stop_details` ([Model terminals](models-and-limits.md#model-terminals)). | Not retryable as-is. Rephrase the task or route it to another model; do not loosen safety settings to work around it. |
| `{:error, :activation_unconfirmed}` from `Actors.get_or_start/4` or `/5` | `init/1` or the start queue exceeded the runtime `:timeout`. | Keep `init/1` pure and fast; move setup to `:started` or a `{:job, ...}`. |
| `{:error, {:conflict, :lifecycle}}` from `Actors.get_or_start/5` | The running actor was started with different lifecycle options. | Use the same `:restart`/`:idle_timeout` for a key, or stop it first. |
| `{:error, :restart_limit}` | The actor exceeded `max_restarts`/`max_seconds`. | Fix the crash; the identity stays retired for one window or until `Actors.stop/2`. |

## Langfuse or Opik shows empty input/output

With ExAgent's privacy-first default (`content: false`), **Input `null` and
Output `undefined` are expected** — they do not mean the run was empty. Inspect
the span attributes for run/root/parent IDs, request/tool counts, status, usage
completeness and estimated cents.

Historical error spans are intentionally kept even after a successful recovery
or checkpoint retry so you can audit the causal timeline. Read
[Observability](observability.md) before opting into content capture and always
configure redaction before export.

## Distinguish test results

An excluded ExUnit test never ran (provider and PostgreSQL tests require
explicit env/tags), and a passing `Models.Test` run proves your local Elixir
logic — not live provider wire compliance. See [Testing and evaluations](testing.md)
for matching each test layer to the guarantee you need.

## Report a reproducible problem

When opening an issue, include:

- ExAgent version, Elixir/OTP versions and model/profile name.
- A minimal public-API snippet (prefer `ExAgent.Models.Test` if reproducible
  offline; attach sanitized real-provider evidence separately if backend-specific).
- The sanitized error reason and relevant `partial` counters/status.

Check the [privacy guidance](observability.md#3-privacy-before-export) before
sharing logs, and **never** attach raw live results, `.env` files, API keys or
unredacted customer payloads.

API: `ExAgent.RunError`, `ExAgent.Server.health/1`, `ExAgent.Continuation`.
