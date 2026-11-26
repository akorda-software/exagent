defmodule ExAgent.Eval.Online.Export do
  @moduledoc false

  @event_name "gen_ai.evaluation.result"
  @projection_version 1

  def project(sample, evaluator, version, id, grade) do
    %{
      event_name: @event_name,
      projection_version: @projection_version,
      id: id,
      evaluator: evaluator.name,
      evaluator_version: version,
      scope: sample["scope"],
      run_id: sample["run_id"],
      source: sample["source"],
      run_status: sample["status"],
      response_id: sample["response_id"],
      trace: sample["trace"],
      tools: sample["tools"],
      tools_complete: sample["tools_complete"],
      score: grade["score"],
      label: grade["label"],
      error: grade["error"],
      grading: grade["grading"]
    }
  end

  def result(event, duration) do
    measurements = %{count: 1, duration: duration, system_time: System.system_time()}
    ExAgent.Telemetry.execute([:eval, :online, :result], measurements, event)
  end

  def dispatch(_event, nil), do: :ok

  def dispatch(event, export) do
    export.(otlp(event))
  catch
    _, _ -> {:error, :delivery_unconfirmed}
  end

  def delivery(event, status) do
    metadata =
      event
      |> Map.take([
        :projection_version,
        :id,
        :evaluator,
        :evaluator_version,
        :scope,
        :run_id,
        :source
      ])
      |> Map.put(:status, status)

    ExAgent.Telemetry.execute([:eval, :online, :delivery], %{count: 1}, metadata)
  end

  def discard(sample, evaluator, version, reason) do
    discard(
      %{
        projection_version: @projection_version,
        scope: sample["scope"],
        run_id: sample["run_id"],
        source: sample["source"],
        evaluator: evaluator.name,
        evaluator_version: version
      },
      reason
    )
  end

  def discard(event, reason) do
    metadata =
      event
      |> Map.take([:projection_version, :scope, :run_id, :source, :evaluator, :evaluator_version])
      |> Map.put(:reason, reason)

    ExAgent.Telemetry.execute([:eval, :online, :discard], %{count: 1}, metadata)
  end

  # OTLP/HTTP JSON LogRecord. The host owns the transport and resource
  # configuration. A span event cannot be added after the source span ends.
  defp otlp(event) do
    attributes = %{
      "gen_ai.evaluation.name" => event.evaluator,
      "gen_ai.evaluation.score.value" => event.score,
      "gen_ai.evaluation.score.label" => event.label,
      "gen_ai.response.id" => event.response_id,
      "error.type" => event.error,
      "exagent.evaluation.id" => event.id,
      "exagent.evaluation.version" => event.evaluator_version,
      "exagent.evaluation.projection_version" => event.projection_version,
      "exagent.evaluation.source" => event.source,
      "exagent.run_id" => event.run_id,
      "exagent.run_status" => event.run_status,
      "exagent.scope" => event.scope,
      "exagent.evaluation.tools_complete" => event.tools_complete,
      "exagent.evaluation.tools" =>
        Enum.map(event.tools, fn row ->
          %{
            "gen_ai.tool.name" => row["tool"],
            "gen_ai.tool.call.id" => row["call_ref"],
            "exagent.tool.status" => row["status"]
          }
        end)
    }

    attributes =
      Map.merge(
        attributes,
        Map.new(event.grading || %{}, fn {key, value} ->
          {"exagent.evaluation.grading." <> key, value}
        end)
      )

    log =
      %{
        "eventName" => @event_name,
        "timeUnixNano" => Integer.to_string(System.system_time(:nanosecond)),
        "attributes" => attributes(attributes)
      }
      |> correlate(event.trace)

    %{
      "resourceLogs" => [
        %{"scopeLogs" => [%{"scope" => %{"name" => "exagent.eval"}, "logRecords" => [log]}]}
      ]
    }
  end

  defp correlate(log, %{"trace_id" => trace, "span_id" => span, "flags" => flags}),
    do: Map.merge(log, %{"traceId" => trace, "spanId" => span, "flags" => flags})

  defp correlate(log, nil), do: log

  defp attributes(map) do
    for {key, value} <- map, not is_nil(value), do: %{"key" => key, "value" => any_value(value)}
  end

  defp any_value(value) when is_binary(value), do: %{"stringValue" => value}
  defp any_value(value) when is_integer(value), do: %{"intValue" => Integer.to_string(value)}
  defp any_value(value) when is_float(value), do: %{"doubleValue" => value}
  defp any_value(value) when is_boolean(value), do: %{"boolValue" => value}

  defp any_value(value) when is_list(value),
    do: %{"arrayValue" => %{"values" => Enum.map(value, &any_value/1)}}

  defp any_value(value) when is_map(value),
    do: %{"kvlistValue" => %{"values" => attributes(value)}}
end
