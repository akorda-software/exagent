defmodule ExAgent.Telemetry do
  @error_types ~w(
    invalid_prompt invalid_prompt_part cancelled deadline_exceeded max_steps_exceeded
    usage_limit_exceeded invalid_usage_limit accounting_unavailable cost_unknown
    cost_estimator_required estimated_accounting_requires_request_limit concurrency_limit_exceeded
    rate_limited rate_limiter_unavailable rate_limiter_migration_required
    retention_limit_exceeded omitted_payload_history
    request_error model_request_failed incomplete_response unsupported invalid_model_profile
    duplicate_tool_call_id invalid_tool_call_id invalid_model_usage invalid_model_response_transform
    invalid_tool_schema duplicate_tool_name invalid_tool_callable invalid_tool_control
    invalid_tool_definition tool_execution_failed tool_retries_exhausted tool_approval_failed
    tool_admission_timeout invalid_tool_result tool_requires_deferral deferral_unsupported
    invalid_output_schema invalid_output_configuration output_validation_failed
    output_retries_exhausted output_function_failed output_not_persistable
    capability_failed guardrail_tripped invalid_continuation_configuration
    continuation_conflict continuation_not_ready continuation_owner_lost
    continuation_lease_expired continuation_lease_unconfirmed
    continuation_checkpoint_failed continuation_abort_conflict
    store_option_required store_migration_required run_header_missing
    format_level_required unsupported_store_format
    continuation_model_binding_changed continuation_output_changed continuation_definition_changed
    definition_unavailable definition_incompatible continuation_adoption_required continuation_adoption_blocked
    continuation_tools_changed
    continuation_handoff_catalog_changed invalid_continuation_handoff
    continuation_handoff_batch_failed continuation_handoff_control_unconfirmed
    multiple_handoffs handoff_refused
    continuation_guardrail_policy_changed continuation_guardrail_control_unconfirmed
    invalid_continuation_guardrail_evidence
    continuation_child_descriptor_required continuation_delegation_definition_missing
    model_continuation_preflight_required invalid_model_continuation_preflight
    invalid_delegation_definition composition_definition_changed workflow_failed
    worker_exit execution_failed
  )
  @other_error_type "other"

  @moduledoc stability: :stable
  @moduledoc error_types: [@other_error_type | @error_types],
             candidate_variants: [
               :genai_attempt_metadata,
               :tool_program_step_metadata,
               :standalone_metadata
             ],
             candidate_errors: ~w(definition_unavailable definition_incompatible
                                  continuation_adoption_required continuation_adoption_blocked
                                  format_level_required unsupported_store_format)
  @moduledoc """
  Telemetry event helpers.

  **Stability — Stable.**

  The framework emits the standard Elixir `:telemetry` events so any host app
  can observe agent runs through the usual OTel / `Telemetry.Metrics` /
  LiveDashboard pipeline.

  ## Events

  `:system_time` is the VM's Unix time in native units. `:duration` is
  monotonic elapsed time in native units. Metadata never carries prompts,
  messages, tool arguments or results: content reaches traces only through
  the opt-in redactor of `ExAgent.Observability.OpenTelemetry`.

  The run and model-request events carry `:telemetry_span_context` in their
  metadata. Match this opaque string by equality to pair a start with its stop
  or exception. Resuming a paused run creates a fresh context.
  Run and logical model request events also carry `:namespace` from the host
  runtime or continuation Store. Absent or overlong namespaces appear as
  `nil`. Namespace strings are limited to 512 UTF-8 bytes in metadata and
  are excluded from the built-in metric tags.

  Candidate model-free tools add `standalone: true` to run, tool-stop, logical
  model request and model attempt metadata. This covers `ExAgent.Tool.execute/3`,
  each batch or chain entry and compensation, and `ExAgent.Coordination.ToolStep`
  leaves. Dashboards counting language model calls can exclude events with
  this flag. Local dispatch and finish requests report no token measurements.
  The tool receipt carries only usage contributed by the callable.
  The built-in model request and attempt counters exclude standalone calls.
  The candidate `exagent.tool.standalone.count` counter groups them by tool status.

  Every `[:exagent, :run, *]` event carries the lineage `:run_id`,
  `:root_run_id` (equal to `:run_id` for a root run), `:parent_run_id` (`nil`
  for a root run) and the `:attempt_id` of this execution attempt.

    * `[:exagent, :mcp, :catalogue, :drift]` (candidate) — a pinned client
      completed a comparison with differences. Measurements count `:added`,
      `:removed` and `:changed` declaration names. Metadata carries
      `:revision` and `:on_drift`.
    * `[:exagent, :run, :start]` — measurements: `%{system_time}`, metadata:
      `%{agent}` plus lineage
    * `[:exagent, :run, :stop]` — measurements: `%{duration}`, metadata:
      `%{agent, status, usage, steps}` plus lineage.
      A confirmed approval pause reports `:paused` and success reports `:succeeded`.
      Duration covers this attempt. Usage and steps include earlier attempts of the run.
      Usage retains qualified accounting. `usage.details` holds known numeric
      counters under string keys such as `"cached_tokens"`. A missing key is unknown.
    * `[:exagent, :run, :exception]` — measurements: `%{duration}`, metadata:
      `%{agent, reason}` plus lineage. `reason` is the bounded diagnostic
      (`%{type: ...}`, plus `provider` and `status` for a request error), never
      the run error's own strings. Both run terminal events include usage and
      cost coverage from their result.
    * `[:exagent, :model, :request, :start | :stop | :exception]` — one start and
      one stop or exception per admitted model request, output retries included.
      Metadata: `%{agent, run_id, root_run_id, model_request_id, step, model,
      provider, stream, fixture}`; stop and exception add `usage_status`, `usage_quality`,
      `cost_status` (`cost_cents` for a full estimate or `cost_subtotal_cents`
      for a known portion). Stop adds `finish_reason` and
      exception adds a bounded `reason` diagnostic. A provider's incomplete
      terminal (`{:incomplete_response, finish}`, such as `:length`) is a stop
      with that `finish_reason` and its reported tokens, whichever the model.
      Stop measurements are `%{duration}` plus `:input_tokens`, `:output_tokens`,
      `:cache_read_tokens`, `:cache_write_tokens` and `:reasoning_tokens`
      **only** for the dimensions the provider reported: an unreported dimension
      is absent, never zero. `ExAgent.Models.ReqLLM` counts a dimension only with
      evidence (see its "Usage" section).
    * `[:exagent, :model, :reasoning_prefix, :reset]` (candidate) — input reasoning retired
      when projecting a request, selecting a portable ReqLLM leaf or processing
      a reported Responses prefix mismatch. Measurements: `%{dropped_blocks}`.
      Metadata: `%{model, provider, reasons}` and, in a run, `run_id` and
      `model_request_id`. The reasons are bounded atoms. The event carries
      no history, fingerprints, signature bytes, or provider item IDs.
    * `[:exagent, :model, :attempt, :start | :stop]` emits one pair per model
      adapter dispatch in a run, including Fallback leaves and their retries.
      Start measures `system_time`. Both events carry `agent, run_id,
      root_run_id, model_request_id, step, model, provider, operation,
      conversation_compacted, stream, source, fixture, telemetry_span_context`.
      The opaque span context matches the span's `exagent.attempt.id`.
      Group by the logical request ID. The candidate GenAI fields are
      `operation` (`"chat"`) and `conversation_compacted`.
      `conversation_compacted` is `true` when the effective projection is
      known to be compacted and `nil` otherwise. Model and GenAI provider
      labels come from the selected adapter. Invalid labels map to `"other"`.
      Source is `:test` for `ExAgent.Models.Test` and `:adapter` for other
      callbacks. `fixture` is `:record` during cassette recording and `nil`
      otherwise. Replay bypasses dispatch and appears on the logical request
      with `fixture: :replay`.
      Stop measures `duration` and any known token dimensions listed above.
      It adds `outcome` (`:succeeded`, `:failed`, `:incomplete` or `:cancelled`),
      `finish_reason`, `http_status` and the same coverage and price fields
      as logical requests. The price is the adapter's estimate when supplied.
      The finish, HTTP status and usage quality are `nil` when unavailable.
    * `[:exagent, :embeddings, :request, :start | :stop]` (candidate) — one pair per
      admitted embeddings or rerank dispatch. Metadata includes `operation`
      (`"embeddings"` or `"rerank"`), `provider`, `model`, `input_items`,
      `run_id`, `call_ref` and `telemetry_span_context`. The latter matches the
      span's `exagent.request_id`. Start measures `system_time`. Stop carries
      `outcome`, `reason`, `http_status` and qualified usage and cost metadata.
      Stop measures `duration`, available token counts and any observed
      `rerank_search_units`. Unavailable measurements are omitted.
    * `[:exagent, :media, :request, :start | :stop]` (candidate) — admitted
      transcription, speech, image generation and OCR requests. Metadata
      includes `operation`, `provider`, `model`, `run_id`, `call_ref` and
      `telemetry_span_context`. On return, stop adds the outcome, HTTP status
      when available, qualified `usage_units` and cost metadata. Measurements
      include duration and available token counts or media units. Media input,
      output and provider error bodies are excluded.
    * `[:exagent, :tool, :stop]` — `:duration` is in native time units.
      Metadata includes `:agent`, `:run_id`, the declared `:tool_name` (or
      `"unknown_tool"`), the invocation's opaque `:call_ref`, the
      tool return's `:status`, `:success` (`status == :succeeded`) and
      `:duration_measured`.
      When the worker returns its elapsed time, `:duration_measured` is true.
      If it exits without reporting a duration, the value covers the whole tool
      batch, including other calls, and `:duration_measured` is false.
      For a nested candidate `Tool.CodeMode` step, metadata also includes
      `:program_call_ref`, the one-based `:program_step` and `:effect`.
    * `[:exagent, :guardrail, :tripped]` counts a policy decision with
      `%{count: 1}` and metadata `name, stage, run_id, root_run_id, attempt_id`.
    * `[:exagent, :output, :partial]` counts structured stream previews with
      `%{count: 1}` and metadata `%{mode: :tool | :native | :prompted}`.
    * `[:exagent, :output, :checks]` (candidate) reports one set of verdict counts
      for an accepted run with checks. Measurements are `total, passed, failed, error`.
      Metadata includes `agent, run_id, root_run_id, attempt_id, mode`, plus
      `failed_checks` and `error_checks`. Both lists contain only check names
      in declaration order.
    * `[:exagent, :output, :repaired]` (candidate) counts an output repair
      that passed schema validation. Measurements are `%{count: 1}`. Metadata
      includes `:agent`, `:run_id`, `:root_run_id`, `:attempt_id`, `:mode`,
      `:kinds` and `:repair_version`.
    * `[:exagent, :model, :retry]` — emitted by `ExAgent.Models.Fallback` before a retry or
      fallback; measurements: `%{attempt, delay_ms}`, metadata: `%{model, status, fallback}`
    * `[:exagent, :rate_limiter, :wait | :reject | :cooldown]` — queued attempt,
      refused attempt or received provider cooldown. Measurements include `count: 1`
      and `wait_ms` when known. Metadata contains the configured quota `:key`.
    * `[:exagent, :rate_limiter, :settlement_retry]` — background retry of a shared
      permit's terminal report. Measurements are `%{count: 1, delay_ms: delay}`
      and metadata contains the configured quota `:key`. A single late report
      uses a delay of zero.
    * `[:exagent, :usage_limits, :budget, :settlement]` (candidate) describes a terminal
      spend observation or an acknowledged host reconciliation. Measurements
      include `count: 1`, the runtime's `reservation_cents` when available, and
      either `charged_cents` for a confirmed full charge or `subtotal_cents` for
      partial evidence. Unknown amounts are absent. Metadata contains
      `reservation_id`, bounded `labels` and `source`
      (`:runtime` or `:reconciliation`). Values of `coverage` are
      `:available`, `:partial` or `:unavailable`, with `outcome`
      `:priced`, `:unused` or `:held`. A repeated reconciliation can report
      the same reservation ID. Runtime charges are based on qualified estimates.
    * `[:exagent, :usage_limits, :budget, :threshold]` (candidate) reports a reached
      spend threshold. Measurements include `count: 1`, `charged_cents` and
      `limit_cents`. Metadata contains `window_start` (Unix milliseconds),
      `threshold` (whole percent) and `account` (the local ETS account name or
      the lowercase hexadecimal PostgreSQL scope digest). Delivery is best
      effort. An account claims a threshold at most once per window.
    * `[:exagent, :usage_limits, :budget, :settlement, :unconfirmed]` (candidate) counts a settlement
      whose retry could not be confirmed. Measurements are `%{count: 1}` and
      metadata is empty.
    * `[:exagent, :conversations, :activation]` counts cold activation activity
      with `%{count: 1}`. Metadata contains only `:status`, one of `:waiting`,
      `:queue_full`, `:capacity`, `:wait_timeout`, `:factory_timeout`,
      `:start_unconfirmed` or `:reconciled`. Reconciliation releases a
      reservation when its start settles or its supervising partition exits.
    * `[:exagent, :job, :start]` and `[:exagent, :job, :stop]` — `ExAgent.Jobs`;
      measurements: `%{system_time}` / `%{duration}`, metadata: `%{job_id, name}` (and
      `status` on stop)
    * `[:exagent, :job, :enqueue]` counts admissions to the volatile FIFO.
      Measurements are `%{count: 1, depth: depth}` and metadata identifies
      `:job_id` and `:name`. `[:exagent, :job, :dequeue]` reports the elapsed
      queue time in native units and the remaining depth as `%{duration: duration,
      depth: depth}`. Its metadata also gives the reason (`:running`, `:cancelled`,
      `:timeout`, `:actor_stopped` or `:watcher_down`).
      `[:exagent, :job, :queue_depth]` measures `%{depth: depth}` after each
      change, including the return to zero. Metadata includes the store PID
      and `:store_label`, the dimension of this candidate gauge.
    * `[:exagent, :actor, :signal]` (candidate) records the disposition of a
      direct or relayed signal. Measurements are `%{count: 1}` and metadata
      contains `:actor_id`, `:partition`, and `:outcome`. A relay from a source
      its owner stopped or replaced reports `:source_retired`. A `{:parent, signal}`
      relay whose parent process was replaced reports `:parent_retired`.
    * `[:exagent, :actor, :directive_failed]` (candidate) counts rejected
      directives with `%{count: 1}` and `:actor_id`, `:partition`, and `:kind`.
      `:batch` means a whole batch exceeded a runtime budget. `:publish` covers
      the `{:publish, tag, bus, signals}` directive, including a publication
      that fails after the handler returned.
    * `[:exagent, :actor, :process_exit]` (candidate) counts observed exits of
      owned processes, including explicit removal and replacement. Measurements
      are `%{count: 1}`. Metadata contains `:actor_id`, `:partition`, and
      `:reason_class` (`:atom`, `:tuple`, or `:other`).
    * `[:exagent, :actor, :stop]` (candidate) counts accepted stop directives.
      Metadata includes `:actor_id`, `:partition` and `:reason_class`
      (`:atom`, `:tuple` or `:other`). The reason stays local.
    * `[:exagent, :actor, :terminate]` (candidate) counts cleanup callbacks,
      with `:actor_id`, `:partition` and `:outcome` (`:ok`, `:error`, `:exit`,
      `:throw`, `:timeout` or `:interrupted`). Both events measure `%{count: 1}`.
    * `[:exagent, :actor, :checkpoint]` (candidate) counts completed save attempts
      with `%{count: 1}`, `:actor_id`, `:partition`, `:trigger` (`:explicit`,
      `:idle` or `:shutdown`) and `:outcome` (`:saved` after confirmation,
      `:conflict` when a revision or writer token has been superseded, `:failed`, or
      `:capacity` when `:max_state_bytes` prevented the write).
    * `[:exagent, :actor, :job_start | :job_stop]` (candidate)
      count job admission and delivery with `%{count: 1}` and `:actor_id`,
      `:partition`, and `:job_id`. The stop event also includes `:outcome`;
      `:unconfirmed` means the job's watcher was lost and its result could not
      be confirmed.
      Choose opaque actor IDs for use in observability systems.
    * `[:exagent, :coordination, :router, :predicate_error]` (candidate) counts a
      route whose `:where` guard raised, threw or exited; the route is skipped.
      Measurements are `%{count: 1}` and metadata contains `:route_id`,
      `:pattern`, `:signal_type`, `:kind` and `:error_type` (the exception
      module or the kind). Pattern and signal type are host strings, so treat
      them as high-cardinality values; no signal data is included.
    * `[:exagent, :webhook, :deliver]` (candidate) measures one delivery in
      native `:duration` units. Metadata contains only `:host`, `:http_status`
      (nil before a final response) and `:outcome` (`:delivered`, `:http_status`,
      `:not_sent` or `:unconfirmed`). An invalid endpoint has a nil host.
    * `[:exagent, :coordination, :bus, :publish]` (candidate) closes one
      `Coordination.Bus.publish/3` call with measurements `%{duration, signals,
      deliveries}` (native monotonic units). Metadata contains only
      `:outcome`, `:published` or `:rejected` (a `before_publish` rejection,
      with zero deliveries); the rejection reason is not included.
    * `[:exagent, :coordination, :journal, :append]` (candidate) measures
      retained `:entries` and encoded `:bytes`, and the number of sequence
      positions newly `:expired` on this append. Metadata contains only
      `:outcome`, either `:recorded` or `:oversized`.
    * `[:exagent, :coordination, :bus, :delivery]` (candidate) counts one
      routed delivery with `%{count: 1}` and metadata `:subscription_id` (an
      opaque reference) and `:outcome` (`:accepted`, `:busy`, `:hibernating`,
      `:unconfirmed`, `:not_running`, `:skipped` or `:error`).
    * `[:exagent, :actor, :topology, :reconcile]` (candidate) closes one
      `Actors.Topology.reconcile/4` or `ensure_node/5` call that passed option
      validation. Measurements are the native `:duration` and the counts of
      confirmed `:started` and `:stopped` steps and of `:pending`, `:uncertain`
      and `:conflicts` nodes in the report (zero without a report). Metadata
      contains `:root_id`, `:partition`, `:mode` (`:reconcile` or `:ensure`)
      and `:outcome`: `:converged`, `:partial` (a report with pending,
      uncertain or conflicting nodes), `:conflict` (revision precondition or
      overlapping writer) or `:error`.
    * `[:exagent, :continuation, :recovery]` counts one
      `ExAgent.Continuation.Recovery` operation with `%{count: 1}` and
      metadata `:operation` and `:status`.
    * `[:exagent, :mcp, :validation_error]` counts tool arguments rejected by
      `ExAgent.MCP.Server` with `%{count: 1}` and metadata `:rewritten`. No
      argument value is included.
    * `[:exagent, :usage_limits, :wrap_up]` (candidate) reports the selection
      of a closing request by `ExAgent.UsageLimits.WrapUp` with `%{count: 1}`
      and metadata `:run_id` and `:reason`.
    * `[:exagent, :store, :postgres, :maintenance_failed]` (candidate) counts a
      failed cleanup for one table with `%{count: 1}` and metadata
      `%{repo, table, error}`. The error is a diagnostic map with a string
      `:type` and excludes SQL, row data and exception messages.
    * `[:exagent, :chat, :checkpoint_wait_expired]` (candidate) counts a
      generated chat resume job cancelled after waiting for a pending
      checkpoint. Measurements are `%{count: 1}` and metadata is `%{job_id}`.
    * `[:exagent, :judge, :verdict]` — `ExAgent.Judge`; measurements: `%{count: 1}`,
      metadata: `%{kind, verdict}`
    * `[:exagent, :eval, :online, :result]` — measurements: `%{count: 1, duration, system_time}`.
      `duration` covers grading, including the wait for a durable grade.
      Both times use native units. Metadata includes `projection_version: 1`,
      `event_name`, `id`, `scope`, `run_id`, `run_status`, `source`, `evaluator`,
      `evaluator_version`, `response_id`, `trace`, `tools`, `tools_complete`,
      `score`, `label`, `error` and `grading`. The optional trace contains IDs
      and sampling flags. Grading usage is qualified and tools use safe identities.
    * `[:exagent, :eval, :online, :delivery]` — measurements: `%{count: 1}`.
      Metadata shares the result's `projection_version`, `id`, `scope`, `run_id`,
      `source`, `evaluator` and `evaluator_version`. `status` is `:dispatched`
      when the OTLP callback returned `:ok` and any durable marker was confirmed,
      or `:delivery_unconfirmed` otherwise. Queues without an OTLP callback
      emit only the result.
    * `[:exagent, :eval, :online, :discard]` — measurements: `%{count: 1}`.
      Metadata includes `projection_version: 1`, `scope`, `run_id`, `source`,
      `evaluator`, `evaluator_version` and `reason`. It reports an admitted
      sample that yielded no published grade, for example when a C7 receipt
      could not be verified or a durable export claim was unconfirmed.
    * `[:exagent, :memory, :command]` — `ExAgent.Memory.tool/2` and the preload of
      `ExAgent.Memory.capability/2` (`command: :preload`); measurements:
      `%{count: 1}`, metadata: `%{command, status}` (no scope or content)
    * `[:exagent, :compaction, :stop]` — `ExAgent.Compaction.capability/2`, once per
      model request; measurements: `%{duration, input_messages, output_messages}`,
      metadata: `%{agent, run_id, step, compactor, status, error}`. `status` is `:compacted`,
      `:no_change` or `:error`; on `:error` the request keeps its incoming projection and
      `error` is a bounded diagnostic (no content).
  """
  @doc false
  def namespace(value) do
    if ExAgent.Continuation.Record.text?(value), do: :binary.copy(value)
  end

  if Code.ensure_loaded?(Telemetry.Metrics) do
    alias Telemetry.Metrics

    @token_fields [
      :input_tokens,
      :output_tokens,
      :cache_read_tokens,
      :cache_write_tokens,
      :reasoning_tokens
    ]
    @attempt_tags [:stream, :source, :outcome]

    @doc """
    Metric definitions for LiveDashboard and Telemetry.Metrics reporters.

    Available when compiled with the optional `:telemetry_metrics` dependency.
    Durations are milliseconds. Request and attempt token sums retain their
    usage quality and coverage tags. Attempts can include known subtotals.
    Correlation IDs, provider and model are available to event handlers.
    The built-in series use fixed tags.
    Error counters tag known diagnostic types. Custom types share `"other"`.
    Candidate output check metrics count accepted runs with checks and sum
    failed and error verdicts, tagged by output mode.
    Candidate coordination series cover the actor, topology, Bus, Journal,
    Router and webhook events by outcome, kind, trigger, reason class or mode.
    Actor, root, partition and subscription identities stay in the event
    metadata. An actor outcome or directive kind outside the documented atoms
    is tagged `:other`.
    """
    @spec metrics() :: [Metrics.t()]
    def metrics do
      durations =
        for {event, tags} <- [
              {[:run, :stop], [:status]},
              {[:run, :exception], []},
              {[:model, :request, :stop], [:stream]},
              {[:model, :request, :exception], [:stream]},
              {[:model, :attempt, :stop], @attempt_tags},
              {[:tool, :stop], [:status, :duration_measured]},
              {[:compaction, :stop], [:status]},
              {[:job, :stop], [:status]}
            ] do
          Metrics.summary([:exagent | event] ++ [:duration],
            unit: {:native, :millisecond},
            tags: tags
          )
        end

      tokens =
        for {kind, tags} <- [request: [], attempt: [:source]],
            field <- @token_fields do
          Metrics.sum([:exagent, :model, kind, :stop, field],
            tags: tags ++ [:usage_quality, :usage_status]
          )
        end

      errors =
        for event <- [[:exagent, :run, :exception], [:exagent, :model, :request, :exception]] do
          Metrics.counter(event ++ [:count],
            measurement: :duration,
            tags: [:reason],
            tag_values: &error_tags/1
          )
        end

      durations ++
        tokens ++
        errors ++
        [
          Metrics.counter("exagent.model.request.start.count",
            measurement: :system_time,
            drop: &standalone?/1,
            tags: [:stream]
          ),
          Metrics.counter("exagent.model.attempt.start.count",
            measurement: :system_time,
            drop: &standalone?/1,
            tags: [:stream, :source]
          ),
          Metrics.counter("exagent.model.attempt.stop.count",
            measurement: :duration,
            drop: &standalone?/1,
            tags: @attempt_tags
          ),
          Metrics.counter("exagent.model.retry.count", measurement: :attempt, tags: [:fallback]),
          Metrics.counter("exagent.tool.standalone.count",
            event_name: [:exagent, :tool, :stop],
            measurement: :duration,
            keep: &standalone?/1,
            tags: [:status]
          ),
          Metrics.counter("exagent.job.start.count", measurement: :system_time),
          Metrics.counter("exagent.job.enqueue.count"),
          Metrics.summary("exagent.job.dequeue.duration",
            unit: {:native, :millisecond},
            tags: [:reason]
          ),
          Metrics.last_value("exagent.job.queue_depth.depth", tags: [:store_label]),
          Metrics.counter("exagent.actor.stop.count", tags: [:reason_class]),
          Metrics.counter("exagent.actor.terminate.count", tags: [:outcome]),
          Metrics.counter("exagent.webhook.deliver.count",
            measurement: :duration,
            tags: [:outcome]
          ),
          Metrics.summary("exagent.webhook.deliver.duration",
            unit: {:native, :millisecond},
            tags: [:outcome]
          )
        ] ++
        coordination() ++
        [
          Metrics.counter("exagent.judge.verdict.count", tags: [:kind, :verdict]),
          Metrics.counter("exagent.memory.command.count", tags: [:command, :status]),
          Metrics.counter("exagent.conversations.activation.count", tags: [:status]),
          Metrics.counter("exagent.guardrail.tripped.count", tags: [:stage]),
          Metrics.counter("exagent.output.partial.count", tags: [:mode]),
          Metrics.counter("exagent.output.repaired.count", tags: [:mode]),
          Metrics.counter("exagent.output.checks.count", measurement: :total, tags: [:mode]),
          Metrics.sum("exagent.output.checks.failed", tags: [:mode]),
          Metrics.sum("exagent.output.checks.error", tags: [:mode]),
          Metrics.sum("exagent.compaction.stop.estimated_tokens_saved", tags: [:status])
        ] ++ rate_limiter()
    end

    defp standalone?(metadata), do: metadata[:standalone] == true

    # Candidate actor, topology, Bus, Journal and Router series. Actor IDs,
    # partitions, roots, routes and subscriptions stay out of the tags.
    defp coordination do
      [
        Metrics.counter("exagent.actor.signal.count", tags: [:outcome], tag_values: &bounded/1),
        Metrics.counter("exagent.actor.directive_failed.count",
          tags: [:kind],
          tag_values: &bounded/1
        ),
        Metrics.counter("exagent.actor.process_exit.count", tags: [:reason_class]),
        Metrics.counter("exagent.actor.checkpoint.count", tags: [:trigger, :outcome]),
        Metrics.counter("exagent.actor.job_start.count"),
        Metrics.counter("exagent.actor.job_stop.count", tags: [:outcome], tag_values: &bounded/1),
        Metrics.summary("exagent.actor.topology.reconcile.duration",
          unit: {:native, :millisecond},
          tags: [:mode, :outcome]
        ),
        Metrics.sum("exagent.actor.topology.reconcile.started", tags: [:mode, :outcome]),
        Metrics.sum("exagent.actor.topology.reconcile.stopped", tags: [:mode, :outcome]),
        Metrics.counter("exagent.coordination.router.predicate_error.count", tags: [:kind]),
        Metrics.summary("exagent.coordination.bus.publish.duration",
          unit: {:native, :millisecond},
          tags: [:outcome]
        ),
        Metrics.sum("exagent.coordination.bus.publish.deliveries", tags: [:outcome]),
        Metrics.counter("exagent.coordination.bus.delivery.count", tags: [:outcome]),
        Metrics.counter("exagent.coordination.journal.append.count",
          measurement: :entries,
          tags: [:outcome]
        ),
        Metrics.sum("exagent.coordination.journal.append.expired", tags: [:outcome])
      ]
    end

    # Outcome and kind atoms come from a closed vocabulary. Anything else,
    # such as a host reason, shares one series.
    defp bounded(metadata) do
      Map.new(metadata, fn
        {key, value} when key in [:outcome, :kind] and is_atom(value) -> {key, value}
        {key, _} when key in [:outcome, :kind] -> {key, :other}
        pair -> pair
      end)
    end

    # Quota keys are host-configured providers or provider/model pairs: bounded.
    defp rate_limiter do
      for {kind, duration} <- [
            wait: :wait_ms,
            reject: :wait_ms,
            cooldown: :wait_ms,
            settlement_retry: :delay_ms
          ],
          metric <- [:counter, :summary] do
        name = [:exagent, :rate_limiter, kind]

        case metric do
          :counter ->
            Metrics.counter(name ++ [:count], tags: [:key], tag_values: &key_tag/1)

          :summary ->
            Metrics.summary(name ++ [duration],
              unit: :millisecond,
              tags: [:key],
              tag_values: &key_tag/1
            )
        end
      end
    end

    defp key_tag(%{key: key}) when is_binary(key), do: %{key: key}
    defp key_tag(%{key: key}), do: %{key: inspect(key)}

    # Top-level run diagnostics form bounded metric tags.
    # Application-defined reasons and nested causes share one series.
    defp error_tags(%{reason: %{type: type}}) when type in @error_types, do: %{reason: type}
    defp error_tags(_), do: %{reason: @other_error_type}
  end

  @doc false
  @spec execute([atom()], map(), map()) :: :ok
  def execute(event, measurements, metadata \\ %{}) when is_list(event) do
    :telemetry.execute([:exagent | event], measurements, metadata)
  end
end
