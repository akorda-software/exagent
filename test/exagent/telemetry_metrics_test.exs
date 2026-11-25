defmodule ExAgent.TelemetryMetricsTest do
  use ExUnit.Case, async: true
  alias ExAgent.Telemetry, as: Events
  alias ExAgent.Message.{Part, Response, Usage}

  def record(_event, measurements, %{agent: "metric-values"} = metadata, pid),
    do: send(pid, {:measurement, measurements, metadata})

  def record(_, _, _, _), do: :ok

  test "every reporter definition references a real ExAgent telemetry emission" do
    sources = Path.wildcard(Path.expand("../../lib/exagent/**/*.ex", __DIR__))

    inventory =
      Enum.reduce(sources, MapSet.new(), fn file, events ->
        {_, events} =
          file
          |> File.read!()
          |> Code.string_to_quoted!()
          |> Macro.prewalk(events, fn
            {{:., _, [{:__aliases__, _, [:ExAgent, :Telemetry]}, :execute]}, _, [name | _]} = node,
            set
            when is_list(name) ->
              {node, MapSet.put(set, [:exagent | name])}

            node, set ->
              {node, set}
          end)

        events
      end)

    metrics = Events.metrics()
    assert metrics != []

    for metric <- metrics do
      assert metric.event_name in inventory, "no emitter for #{inspect(metric.name)}"

      assert metric.tags --
               [
                 :stream,
                 :status,
                 :duration_measured,
                 :fallback,
                 :stage,
                 :mode,
                 :reason,
                 :kind,
                 :verdict,
                 :command,
                 :usage_quality,
                 :usage_status,
                 :key
               ] == []
    end

    assert length(Enum.uniq_by(metrics, & &1.name)) == length(metrics)
  end

  test "request measurements preserve missing token dimensions and cap error categories" do
    sums =
      for %Telemetry.Metrics.Sum{event_name: [:exagent, :model, :request, :stop]} = m <-
            Events.metrics(),
          do: m

    id = make_ref()
    :ok = :telemetry.attach(id, [:exagent, :model, :request, :stop], &__MODULE__.record/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    response = %Response{
      finish_reason: :stop,
      parts: [%Part.Text{content: "done"}],
      usage: %Usage{input_tokens: 7, output_tokens: nil}
    }

    agent = ExAgent.new(name: "metric-values", model: %ExAgent.Models.Test{script: [response]})
    assert {:ok, _} = ExAgent.run(agent, "private")
    assert_received {:measurement, measurements, metadata}

    assert Enum.sort(Enum.map(sums, & &1.measurement)) ==
             Enum.sort([
               :input_tokens,
               :output_tokens,
               :cache_read_tokens,
               :cache_write_tokens,
               :reasoning_tokens
             ])

    for metric <- sums do
      assert metric.tags == [:usage_quality, :usage_status]
      assert metric.event_name == [:exagent, :model, :request, :stop]

      assert Map.take(metric.tag_values.(metadata), metric.tags) == %{
               usage_quality: "reported",
               usage_status: metadata.usage_status
             }

      if metric.measurement == :input_tokens,
        do: assert(measurements.input_tokens == 7),
        else: refute(Map.has_key?(measurements, metric.measurement))
    end

    metric = Enum.find(Events.metrics(), &(&1.name == [:exagent, :run, :exception, :count]))

    assert metric.tag_values.(%{reason: %{type: "request_error", provider: "secret"}}) == %{
             reason: "request_error"
           }

    for reason <- [
          {:tool_requires_deferral, "private tool"},
          {:deferral_unsupported, "private tool"},
          {:tool_admission_timeout, "private tool"},
          {:workflow_failed, %{"error" => "private"}},
          {:accounting_unavailable, :output_tokens, :missing},
          {:invalid_tool_result, "private tool", :invalid_image},
          :omitted_payload_history
        ] do
      diagnostic = ExAgent.ErrorProjection.diagnostic(reason)
      assert metric.tag_values.(%{reason: diagnostic}) == %{reason: diagnostic.type}
    end

    assert metric.tag_values.(%{reason: %{type: "custom identity"}}) == %{reason: "other"}
  end
end
