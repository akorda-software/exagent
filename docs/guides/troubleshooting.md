# Diagnose an integration

Start with the boundary that failed: construction, model admission, tool
validation, effect execution, persistence or export. Retain the known progress
without turning uncertainty into permission to repeat work.

## Inspect an installation

Run `mix exagent.doctor --model provider:model --profile auto` in your Mix
project. Use a concrete profile such as `text_v1` to check an override.
The report shows the adapter's protocol, tool, streaming and native-output
support alongside stock catalogue declarations. The adapter requires a final tool
call with an `arguments` object. Only a separate qualification of your
endpoint can establish that it preserves the envelope.
An ID absent from the local catalogue gives an `unverified` model profile.
Doctor skips the stock resolver's unverified-ID fallback, whose warning can
include the supplied argument.
The optional `model.lifecycle` warning covers retired and deprecated models,
scheduled retirements and invalid retirement dates. It includes the canonical
catalogue ID and any available date and replacement. With an invalid date,
Doctor advises correcting `retires_at` in the local catalogue.

The required `json.jason_decimal` check exercises the installed Jason
decoder. If it reports `missing`, compile Decimal and then run
`mix deps.compile jason --force` in the affected Mix environment.

ExAgent accepts per-run Stores and application-chosen supervisor names. To
inspect a particular installation, share its descriptors with the task in
the consumer's configuration. `mix exagent.install` fills in the generated
Store and Conversations descriptors. A host can supply its own configuration.

```elixir
config :my_app, :exagent_doctor,
  model: "openai:gpt-4o",
  store: {ExAgent.Store.Postgres, {MyApp.Repo, table: "exagent_snapshots"}},
  conversations: MyApp.Agents.Conversations,
  mcp_finch: [name: MyApp.MCPFinch, pools: %{default: [protocols: [:http1]]}]
```

Supply only the services you use. For ETS use `store: :ets` or the same
scoped descriptor as the run. For MCP pass the actual Finch child options.
The task checks the declared HTTP protocols and looks for the local process.
The model transport also gets the stock ReqLLM Finch checks when available.

The CLI loads the compiled host modules and leaves the host stopped. Run
`mix exagent.doctor --check-store --check-recovery` after applying the
migrations. Doctor temporarily starts the configured PostgreSQL Repo if needed.
In an existing `iex -S mix` session, run
`Mix.Tasks.Exagent.Doctor.run(["--json"])` to see local Server and Jobs
owners, the Conversations registry, the ETS table owner and registered SQL
Repos. The Store check verifies the snapshot schema, the SQL 4 run headers,
the SQL 5 admission schema and the SQL 6 and 7 recovery and timer indexes.
A Store with
`segments: true` also checks the fragment columns and the cascading reference.
These checks use the supplied descriptor and read no conversation bodies.
`store.migration` reports a pending unified migration and `store.format`
reports the active write level and the binary's reader level.
[Store rollout](migration.md#upgrade-postgresql-and-roll-out-a-store-format-level)
`store.postgres` reports `store_migration_required` with `details.version` and
`details.unified_version: 1` for missing run headers, admission, recovery and
timer schema. For example, `details.version: 7` identifies a missing or invalid
timer index even if the table has no open timers. If the unified version is
already recorded, restore the missing schema objects in a host migration.
[Snapshot headers](migration.md#postgresql-snapshot-headers) ·
[Segments](migration.md#optional-postgresql-segments) ·
[Run header migration](migration.md#postgresql-continuation-run-headers)
When enabling segments across replicas, run the round-trip check in the
[migration guide](migration.md#optional-postgresql-segments).
For C7, use `"--check-run-headers"` after the header backfill. This check also
compares run headers with their journals and reports migration 4 issues in
`store.run_headers`. If that row reports `run_header_missing`, its details
locate the journal by namespace and logical ID.
[Run header migration](migration.md#postgresql-continuation-run-headers)

For the PostgreSQL recovery sweeper, use `"--check-recovery"` to verify
the index and that claims with headers have lease projections. The
`store.recovery` row reports Store SQL 6 when the index or those projections
are missing. Use `"--check-run-headers"` to detect imported journals without
headers.
[Recovery index migration](migration.md#index-postgresql-recovery-candidates)

Use `"--check-catalog"` with a configured `:catalog` and scoped `:store`
or a list of `:catalog_scopes`. The optional `store.catalog` check reports
missing or incompatible versions by definition, policy and model, including
settled unadopted records. A missing header leaves the report
`:unverified` until backfill. With a custom Store, `:unclassified` counts
summaries without saved version references.
[Versioned deployments](durability-and-approvals.md#deploy-with-open-continuations)

Use `--check-catalog-lock` to verify `priv/exagent/catalog.lock` with the
compiled host configuration and its `:exagent_catalog_lock` callback.
The required `catalog.lock` row reports missing or changed definitions
and explains how to restore an earlier definition or refresh the lock.
[Deployment steps](migration.md#lock-durable-agent-definitions-before-deployment)

When a required check is missing, the task prints the report and then
raises `Mix.Error` in the running host. Rescue that exception if the
caller needs to continue after collecting the report. The Mix CLI exits
nonzero in the same case.

For shared provider quotas, set `quota_repo: MyApp.Repo` in the same
configuration. Match the Repo and search path used by the limiter.
Run `Mix.Tasks.Exagent.Doctor.run(["--check-quota", "--json"])` in the
running host. The `quota.postgres` row checks the quota tables, columns and
indexes without reading attempts or cooldowns. If the schema is missing, its
details contain `rate_limiter_migration_required` and version 1. Follow
the quota migration and rerun the check on the same Repo.
[Quota migration](migration.md#share-provider-quotas-in-postgresql)

For durable Jobs, set `jobs_repo: MyApp.Repo` and call
`Mix.Tasks.Exagent.Doctor.run(["--check-jobs", "--json"])` in the running
host. The `jobs.durable` row distinguishes a missing `exagent_jobs` table
from an incomplete admission schema. Apply unified ExAgent migration 1
on that Repo's search path or restore its Jobs schema if already applied.
[Jobs setup](recipes/continuation-jobs.md#durable-background-agents-and-tools-with-oban)

No model requests are made. Credential checks inspect environment presence.

For CI, compile the consumer first and run `mix exagent.doctor --json`.
The version 1 JSON contains `status` for the CI verdict and a `checks`
array. Each row has `id`, `status`, `required`, `action` and `details`.
Exit 0 allows `warning`, `unverified` and missing optional packages. A
`missing` required check or bad invocation exits nonzero. For a deployment
that needs an optional feature, assert its specific row in CI.

## Qualify a model endpoint

Use the candidate `exagent.qualify` task from a compiled Mix project with
ExAgent installed. It uses the model's automatic profile and the same ReqLLM
credential configuration as `ExAgent.new(model: "provider:id")`.

```sh
mix exagent.qualify --model openai:gpt-4o-mini
mix exagent.qualify --model openai:gpt-4o-mini --base-url http://localhost:8080/v1 --json --yes
```

Confirm the prompt to allow up to ten model requests. `--yes` grants
the same consent for scripts. When you pass `--base-url`, the prompt names
the destination for any configured provider credential. Use HTTPS outside
loopback. For an unauthenticated gateway that accepts a dummy key, give
ReqLLM a placeholder for that invocation. The task starts ExAgent and its
dependencies and sends synthetic prompts with local marker tools.
For Bedrock and Vertex, configure the account and region in ReqLLM and
leave `--base-url` unset. Stock derives the transport host from those settings.

The matrix checks a tool round trip, two identical calls with distinct IDs
in the same response, a streamed tool round trip, and a typed result. Typed
output uses `:native` when the model declares support, `:tool` for the
remaining tool models, and `:prompted` for text-only models. A short output
limit tries to interrupt tool arguments. The check requires an envelope
rejection or a length terminal after tool-argument fragments that do not
form a valid envelope, with zero tool executions. A length terminal during
reasoning alone lacks that evidence.
The cancellation check stops consuming a stream at its first provisional
output and checks that one request was made without a tool execution.

Each check is `pass`, `fail` or `not_applicable`. A tool probe can fail with
`invalid_tool_arguments` if the endpoint sends a malformed or missing
arguments envelope. Qualification uses zero tool and output retries, so
it reports a rejected envelope on the first attempt.
`parallel_calls_collapsed` means the model round trip showed one call when
the probe asked for two in the same response. Any
required failure exits nonzero after printing the matrix. The usage row is
optional and fails when ExAgent cannot see qualified input and output counts.

`--json` prints a version 1 report with the model, profile, output mode,
verdict, HTTP attempt count, request limit and cost ceiling. The `cases`
array includes each check's ID, status, required flag, diagnostic code,
request and effect counts, and available usage. Logs and confirmation go
to stderr. The counter measures HTTP attempts started by Finch, including
connections that fail. Unknown measurements are `null`.

The cost ceiling covers the full request allowance at the installed
catalogue's rates and token limits when those can bound the default
endpoint's price. Custom endpoint and unavailable catalogue pricing yield
an unknown ceiling. Cancellation may still incur a provider charge.
The report stays local. Use the matrix for this model and endpoint's
protocol behavior and use [Eval](testing.md) for application response quality.

## Common symptoms

| Symptom | Inspect | Next action |
|---|---|---|
| A provider resolves but tools/streaming are rejected | Model protocol, capabilities and explicit profile. | Configure the [qualified profile](models-and-limits.md); catalogue membership is insufficient. |
| `invalid_tool_arguments` before invocation | Argument JSON and stock diagnostics, the tool or output retry budget, and the continuation frame. | Check that every call supplies `{"arguments": {...}}`. A complete object with the wrong shape can use an available retry. A retry notice appears in the history when the run sends a correction request. [Argument envelope](models-and-limits.md#tool-argument-envelope) |
| A run fails with `:tool_execution_failed` and the history only says "The tool failed." | `RunError.reason`, which holds the tool's `{:error, reason}`. | Return `{:tool_error, message}` for outcomes the model should see; keep `{:error, reason}` for host failures. |
| Output validation fails | Ecto changeset, output mode and remaining request budget. | Fix the output contract or input. Deliver only the successful terminal output. |
| Server returns `:busy` / `:queue_full` | Active run, pending count and byte bounds via `Server.health/1`. | Apply application backpressure; queue admission is volatile. |
| An event appears on the wrong screen | `namespace`, `agent_id` and `request_id` in `ExAgent.Event`. | Subscribe to the authenticated conversation's topic and match all three fields. [Receive example](runtime-and-events.md#subscribe-before-asynchronous-admission) |
| A checkpoint fails or calls return `:checkpoint_pending` | The `CheckpointError` and `health(...).persistence` with `status: :unconfirmed`. | Call `checkpoint/2` to retry the exact storage transition, not the prompt or effect. |
| A run or cooldown reset reports `{:rate_limiter_migration_required, 1}` | The quota Repo's PostgreSQL search path and Doctor's `quota.postgres` row. | Follow the install or repair steps for [quota migration 1](migration.md#share-provider-quotas-in-postgresql). |
| A call returns `:unavailable`, `{:delivery_unconfirmed, id}` or `:result_unconfirmed` | Whether the process existed and the state or job with that ID. | `:unavailable` was not sent and can be repeated; otherwise check the outcome before repeating it. [Vocabulary](runtime-and-events.md#start-a-conversation) |
| `start_link` raises `ArgumentError` | The option key named in the message. | Fix that option value; `{:restore_failed, reason}` is only a Store load, decode or snapshot failure. |
| Restore rejects stored data | Snapshot/record version, ID, policy and model/tool bindings. | Follow [migration](migration.md); do not silently replace it with an empty conversation. |
| A resumed attempt reports uncertainty or an active claim | Current continuation record and external effect evidence. | Recover/reconcile explicitly; do not start a competing fresh run. |
| MCP times out | Request deadline, pool capacity and remote outcome. | Treat the effect as potentially completed; reconnect never means replay. |
| Token/cost totals differ across parent and child spans | Inclusive totals, provenance and completeness. | Read the root once; do not add an inclusive parent to its children. |

## Langfuse or Opik shows empty input/output

With default content capture disabled, **Input `null` and Output `undefined` are
expected**. They are not evidence that a model step did nothing. Use the
observation's attributes to inspect run/root/parent IDs, request/tool counters,
status, usage completeness, provenance and estimated cents.

TestModel tokens are synthetic, and estimated cost is not an invoice. A recovery
trace can retain an earlier error followed by a valid checkpoint/resume; inspect
the operation's place in the tree and its causal outcome. Historical error spans
are not erased by later success.

Read [Observability](observability.md) before enabling content capture or choosing an
export route. Content redaction occurs before transport; the host owns credentials,
SDK and exporter lifecycle.

## Distinguish test results

An excluded test never executed. Provider and SQL tests require their external
systems and explicit configuration. An executing test that reaches its timeout
fails. A passing TestModel test establishes local behavior, not provider
compatibility. Use [Testing](testing.md) to select the relevant boundary.

## Report a reproducible problem

Include the package/source version, Elixir/OTP, model/transport profile, a minimal
public-API example, the sanitized reason and the relevant partial counters/status.
Use TestModel when the issue can be reproduced locally. Include real-backend
evidence separately when the failure depends on that backend.

Before sharing provider logs, check the [privacy guidance for streaming failures](observability.md#3-privacy-before-export).

Do not attach a whole live result, error, `.env`, credential-bearing model or
unredacted trace payload. Application data can contain secrets even when it is
valid JSON.

API: `ExAgent.RunError`,
`ExAgent.Server.health/1`,
`ExAgent.Continuation`.
