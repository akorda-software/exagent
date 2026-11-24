defmodule ExAgent.Telemetry do
  @moduledoc """
  Telemetry event helpers.

  The framework emits the standard Elixir `:telemetry` events so any host app
  can observe agent runs through the usual OTel / `Telemetry.Metrics` /
  LiveDashboard pipeline.

  ## Events

  `:system_time` is the VM's Unix time in native units. `:duration` is
  monotonic elapsed time in native units.

  The three run events also carry `:telemetry_span_context` in their metadata.
  Match this opaque string by equality to pair a start with its stop or
  exception. Resuming a paused run creates a fresh context.

    * `[:exagent, :run, :start]` — measurements: `%{system_time}`, metadata: `%{agent, prompt}`
    * `[:exagent, :run, :stop]` — measurements: `%{duration}`, metadata: `%{agent, status, usage, steps}`.
      A confirmed approval pause reports `:paused` and success reports `:succeeded`.
      Duration covers this attempt. Usage and steps include earlier attempts of the run.
    * `[:exagent, :run, :exception]` — measurements: `%{duration}`, metadata: `%{agent, reason}`
    * `[:exagent, :tool, :stop]` — `:duration` is in native time units.
      Metadata includes `:agent`, `:tool_name`, the tool return's `:status`,
      `:success` (`status == :succeeded`) and `:duration_measured`.
      When the worker returns its elapsed time, `:duration_measured` is true.
      If it exits without reporting a duration, the value covers the whole tool
      batch, including other calls, and `:duration_measured` is false.
    * `[:exagent, :model, :retry]` — emitted by `ExAgent.Models.Fallback` before a retry or
      fallback; measurements: `%{attempt, delay}`, metadata: `%{model, status, fallback}`
    * `[:exagent, :job, :start]` and `[:exagent, :job, :stop]` — `ExAgent.Jobs`;
      measurements: `%{system_time}` / `%{duration}`, metadata: `%{job_id, name}` (and
      `status` on stop)
    * `[:exagent, :judge, :verdict]` — `ExAgent.Judge`; measurements: `%{count: 1}`,
      metadata: `%{kind, verdict}`
    * `[:exagent, :memory, :command]` — `ExAgent.Memory.tool/2`; measurements:
      `%{count: 1}`, metadata: `%{command, status}` (no scope or content)
    * `[:exagent, :compaction, :stop]` — `ExAgent.Compaction.capability/2`, once per
      model request; measurements: `%{duration, input_messages, output_messages}`,
      metadata: `%{run_id, step, compactor, status, error}`. `status` is `:compacted`,
      `:no_change` or `:error`; on `:error` the request keeps its incoming projection and
      `error` is a bounded diagnostic (no content).
  """
  @spec execute([atom()], map(), map()) :: :ok
  def execute(event, measurements, metadata \\ %{}) when is_list(event) do
    :telemetry.execute([:exagent | event], measurements, metadata)
  end
end
