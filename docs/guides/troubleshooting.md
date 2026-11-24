# Diagnose an integration

Start with the boundary that failed: construction, model admission, tool
validation, effect execution, persistence or export. Retain the known progress
without turning uncertainty into permission to repeat work.

## Common symptoms

| Symptom | Inspect | Next action |
|---|---|---|
| A provider resolves but tools/streaming are rejected | Model protocol, capabilities and explicit profile. | Configure the [qualified profile](models-and-limits.md); catalogue membership is insufficient. |
| `invalid_tool_arguments` before invocation | Final arguments envelope, strict JSON and stock diagnostics. | Fix the producer/profile. Preserve the argument gate; do not strip evidence or repair JSON. Schema errors inside a valid envelope are retried, not reported here. |
| A run fails with `:tool_execution_failed` and the history only says "The tool failed." | `RunError.reason`, which holds the tool's `{:error, reason}`. | Return `{:tool_error, message}` for outcomes the model should see; keep `{:error, reason}` for host failures. |
| Output validation fails | Ecto changeset, output mode and remaining request budget. | Fix the output contract or input. Deliver only the successful terminal output. |
| Server returns `:busy` / `:queue_full` | Active run, pending count and byte bounds via `Server.health/1`. | Apply application backpressure; queue admission is volatile. |
| An event appears on the wrong screen | `namespace`, `agent_id` and `request_id` in `ExAgent.Event`. | Subscribe to the authenticated conversation's topic and match all three fields. [Receive example](runtime-and-events.md#subscribe-before-asynchronous-admission) |
| A checkpoint fails or calls return `:checkpoint_pending` | The `CheckpointError` and `health(...).persistence` with `status: :unconfirmed`. | Call `checkpoint/2` to retry the exact storage transition, not the prompt or effect. |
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
