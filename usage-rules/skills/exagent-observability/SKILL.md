---
name: exagent-observability
description: >
  Use this skill when instrumenting ExAgent 3, correlating Telemetry and
  OpenTelemetry traces, bounding exporters, combining ReqLLM traces, or
  evaluating confirmed production terminals.
---

# Observe and evaluate confirmed execution

## When to use

| Need | Entry |
|---|---|
| Local operational measurements | `Telemetry` event catalogue and `:telemetry.attach/4` |
| Traces and context propagation | `Observability.OpenTelemetry` plus host-owned SDK |
| Bounded export and loss counters | `Observability.BoundedProcessor` |
| Shared tracing with standalone ReqLLM | `Observability.ReqLLM` (candidate) |
| Sample a confirmed terminal | `Eval.Online` |
| Durable grading Jobs | `Eval.Online.Durable` (candidate) |

## Exact APIs

- Subscribe to `[:exagent, :run, :stop]` for successful or paused attempts,
  and `[:exagent, :run, :exception]` for failures. Correlate run/root/parent
  IDs and attempt ID. Timings from Telemetry use native time units.
- Subscribe to `[:exagent, :output, :checks]` (candidate) for verdict counts.
  Metadata `failed_checks` and `error_checks` carries declared names in order.
  `[:exagent, :output, :repaired]` (candidate) includes `:tool` repairs after
  envelope and schema admission.
- `Telemetry.metrics/0` counts accepted runs with output checks and sums failed
  and error verdicts by output mode. Count the accepted run and each failed or
  errored check from the same event. In 3.2.0 it also exports Jobs FIFO queue
  series (`exagent.job.enqueue.count`, `exagent.job.dequeue.duration`,
  `exagent.job.queue_depth.depth` tagged by `:store_label`),
  `exagent.tool.standalone.count` (model request/attempt counters exclude
  `standalone: true`), and candidate actor, topology (`[:exagent, :actor, :topology, :reconcile]`),
  router, Bus, Journal and webhook series; filter them out if your reporter
  should omit candidate series. The Dashboard reads cache-hit ratio for
  each active conversation when refreshed using `Message.Usage.cache_hit_ratio/1`
  (candidate). Incomplete input or cache evidence is `:unknown`.
- `Continuation.retry_effect/4` logs a fixed content-free reason at `:debug`
  level on `{:error, :invalid_effect_retry}`; enable per process with
  `Logger.put_process_level(self(), :debug)`.
- `Observability.OpenTelemetry.new/1` returns instrumentation configuration.
  Pass `observability:` (candidate) to the agent, run or Server. Use
  `Observability.OpenTelemetry.capture_context/0` and
  `Observability.OpenTelemetry.with_context/2` across owned workers.
- Configure `Observability.BoundedProcessor` as the SDK processor.
  `Observability.BoundedProcessor.stats/1` reads a snapshot or
  `{:error, :unavailable}`. `Observability.BoundedProcessor.force_flush/1`
  requests async export. `Observability.BoundedProcessor.shutdown/2` discards
  pending work and returns final stats or a boundary error.
- `Observability.ReqLLM.attach/1` (candidate) registers the integrated
  handler. Run it once after SDK setup. Use
  `Observability.ReqLLM.Maintenance` (candidate) or
  `Observability.ReqLLM.prune_stale_spans/1` (candidate) for tracking cleanup.
- `Eval.Online.handle/1` returns the queue handle. `Eval.Online.offer/3`
  returns `{:ok, :enqueued | :not_sampled | :duplicate}` or `{:error, reason}`.
  Use `:grading_backend` (candidate) and `Eval.Online.Durable.resolve/5`
  (candidate) with matching evaluator version, policy and grading limits.

## Canonical complete snippet

The host can start its SDK separately. This fixture asserts the local run
event without a network exporter.

**Candidate API.** The example uses the agent's instrumentation option.

```elixir
alias ExAgent.{Models.Test, Observability.OpenTelemetry, Result}

defmodule Example.RunObserver do
  def handle(_event, measurements, metadata, owner) do
    send(owner, {:observed_run, measurements, metadata})
  end
end

handler = "example-exagent-run-stop"
event = [:exagent, :run, :stop]

:ok = :telemetry.attach(handler, event, &Example.RunObserver.handle/4, self())

try do
  agent = ExAgent.new(
    model: %Test{script: ["Ready."]},
    observability: OpenTelemetry.new()
  )

  {:ok, %Result{run_id: run_id, status: :succeeded, output: "Ready."}} =
    ExAgent.run(agent, "Check readiness.")

  receive do
    {:observed_run, %{duration: duration}, %{run_id: ^run_id, status: :succeeded}}
    when is_integer(duration) -> :ok
  after
    1_000 -> raise "run stop event missing"
  end
after
  :ok = :telemetry.detach(handler)
end
```

## Hard invariants & pitfalls

- Metadata is the default. Enable trace content only with explicit bounds and
  a redactor. Own ReqLLM logs, sampling and exporter settings in the host.
- Run, logical model request and dispatched attempt have different scopes.
  Preserve usage quality and omit unknown measurements. The `:metrics` option
  (candidate) requires experimental OTel API/SDK 0.6, bounded allowlists and a
  host-owned reader.
- For mixed ReqLLM calls, use one bridge. It enriches existing model spans.
  Use a maintenance TTL longer than every permitted live request. A default
  tracer resolves the active SDK; rebind any explicit tracer on replacement.
- The processor bounds slots, batches and workers and sheds on saturation.
  Flush, enqueue and successful callback are distinct from durable transport
  acceptance. A finite restart budget applies per instance.
- Offer confirmed terminals to online grading. For C7, bind the authorized
  source Store and an exact revision. Unconfirmed cancellations and pauses
  are not grading inputs.

## Verify

Run `mix exagent.doctor` for host checks. Test metadata and privacy with a
local sink. Check exporter saturation and loss separately from event emission.
Read `docs/guides/observability.md` and `docs/guides/testing.md`.
