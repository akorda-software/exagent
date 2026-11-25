defmodule ExAgent.Telemetry do
  @moduledoc """
  Telemetry event helpers.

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

  Every `[:exagent, :run, *]` event carries the lineage `:run_id`,
  `:root_run_id` (equal to `:run_id` for a root run), `:parent_run_id` (`nil`
  for a root run) and the `:attempt_id` of this execution attempt.

    * `[:exagent, :run, :start]` — measurements: `%{system_time}`, metadata:
      `%{agent}` plus lineage
    * `[:exagent, :run, :stop]` — measurements: `%{duration}`, metadata:
      `%{agent, status, usage, steps}` plus lineage.
      A confirmed approval pause reports `:paused` and success reports `:succeeded`.
      Duration covers this attempt. Usage and steps include earlier attempts of the run.
    * `[:exagent, :run, :exception]` — measurements: `%{duration}`, metadata:
      `%{agent, reason}` plus lineage. `reason` is the bounded diagnostic
      (`%{type: ...}`, plus `provider` and `status` for a request error), never
      the run error's own strings.
    * `[:exagent, :model, :request, :start | :stop | :exception]` — one start and
      one stop or exception per admitted model request, output retries included.
      Metadata: `%{agent, run_id, root_run_id, model_request_id, step, model,
      provider, stream}`; stop and exception add `usage_status`, `usage_quality`,
      `cost_status` (and `cost_cents` when known); stop adds `finish_reason` and
      exception adds a bounded `reason` diagnostic. A provider's incomplete
      terminal (`{:incomplete_response, finish}`, such as `:length`) is a stop
      with that `finish_reason` and its reported tokens, whichever the model.
      Stop measurements are `%{duration}` plus `:input_tokens`, `:output_tokens`,
      `:cache_read_tokens`, `:cache_write_tokens` and `:reasoning_tokens`
      **only** for the dimensions the provider reported: an unreported dimension
      is absent, never zero. `ExAgent.Models.ReqLLM` counts a dimension only with
      evidence (see its "Usage" section).
    * `[:exagent, :tool, :stop]` — `:duration` is in native time units.
      Metadata includes `:agent`, `:run_id`, `:tool_name`, `:tool_call_id`, the
      tool return's `:status`, `:success` (`status == :succeeded`) and
      `:duration_measured`.
      When the worker returns its elapsed time, `:duration_measured` is true.
      If it exits without reporting a duration, the value covers the whole tool
      batch, including other calls, and `:duration_measured` is false.
    * `[:exagent, :guardrail, :tripped]` counts a policy decision with
      `%{count: 1}` and metadata `name, stage, run_id, root_run_id, attempt_id`.
    * `[:exagent, :model, :retry]` — emitted by `ExAgent.Models.Fallback` before a retry or
      fallback; measurements: `%{attempt, delay}`, metadata: `%{model, status, fallback}`
    * `[:exagent, :rate_limiter, :wait | :reject | :cooldown]` — queued attempt,
      refused attempt or received provider cooldown. Measurements include `count: 1`
      and `wait_ms` when known. Metadata contains the configured quota `:key`.
    * `[:exagent, :job, :start]` and `[:exagent, :job, :stop]` — `ExAgent.Jobs`;
      measurements: `%{system_time}` / `%{duration}`, metadata: `%{job_id, name}` (and
      `status` on stop)
    * `[:exagent, :judge, :verdict]` — `ExAgent.Judge`; measurements: `%{count: 1}`,
      metadata: `%{kind, verdict}`
    * `[:exagent, :memory, :command]` — `ExAgent.Memory.tool/2` and the preload of
      `ExAgent.Memory.capability/2` (`command: :preload`); measurements:
      `%{count: 1}`, metadata: `%{command, status}` (no scope or content)
    * `[:exagent, :compaction, :stop]` — `ExAgent.Compaction.capability/2`, once per
      model request; measurements: `%{duration, input_messages, output_messages}`,
      metadata: `%{agent, run_id, step, compactor, status, error}`. `status` is `:compacted`,
      `:no_change` or `:error`; on `:error` the request keeps its incoming projection and
      `error` is a bounded diagnostic (no content).
  """
  @spec execute([atom()], map(), map()) :: :ok
  def execute(event, measurements, metadata \\ %{}) when is_list(event) do
    :telemetry.execute([:exagent | event], measurements, metadata)
  end
end
