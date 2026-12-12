defmodule ExAgent.TelemetryMetricsTest do
  use ExUnit.Case, async: true
  alias ExAgent.Telemetry, as: Events
  alias ExAgent.Coordination.Actors
  alias ExAgent.Message.{Part, Response, Usage}

  defmodule StoppingActor do
    @behaviour ExAgent.Coordination.Actor
    def init(data), do: data
    def handle_signal(:started, _, data), do: {data, [{:stop, :done}]}
    def terminate(:done, _), do: :ok
  end

  def record(event, %{count: 1}, %{actor_id: id}, {id, pid}), do: send(pid, {id, event})

  def record(_event, measurements, %{agent: "metric-values"} = metadata, pid),
    do: send(pid, {:measurement, measurements, metadata})

  def record(_, _, _, _), do: :ok

  test "every reporter definition references a real ExAgent telemetry emission" do
    sources = Path.wildcard(Path.expand("../../lib/exagent/**/*.ex", __DIR__))

    inventory =
      Enum.reduce(sources, observed_lifecycle_events(), fn file, events ->
        {_, events} =
          file
          |> File.read!()
          |> Code.string_to_quoted!()
          |> Macro.prewalk(events, fn
            {{:., _, [{:__aliases__, _, alias}, :execute]}, _, [name | _]} = node, set
            when is_list(name) and alias in [[:ExAgent, :Telemetry], [:Telemetry]] ->
              {node, MapSet.put(set, [:exagent | name])}

            # Actor events go through its private event/3 helper.
            {:event, _, [_, name, _]} = node, set when is_atom(name) ->
              if String.ends_with?(file, "coordination/actor.ex"),
                do: {node, MapSet.put(set, [:exagent, :actor, name])},
                else: {node, set}

            node, set ->
              {node, set}
          end)

        events
      end)

    metrics = Events.metrics()
    assert Enum.any?(metrics, &(&1.name == [:exagent, :run, :stop, :duration]))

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
                 :reason_class,
                 :kind,
                 :verdict,
                 :command,
                 :usage_quality,
                 :usage_status,
                 :source,
                 :outcome,
                 :key,
                 :store_label,
                 :trigger,
                 :mode
               ] == []
    end

    assert length(Enum.uniq_by(metrics, & &1.name)) == length(metrics)
  end

  # The actor composes event names at runtime. Observe its actual emissions
  # alongside the literal Telemetry.execute/3 sites checked by the inventory.
  defp observed_lifecycle_events do
    id = make_ref()
    events = [[:exagent, :actor, :stop], [:exagent, :actor, :terminate]]
    :ok = :telemetry.attach_many(id, events, &__MODULE__.record/4, {id, self()})
    on_exit(fn -> :telemetry.detach(id) end)
    rt = %Actors{registry: __MODULE__.Registry, supervisor: __MODULE__.Supervisor}
    start_supervised!({Actors, rt})
    {:ok, _} = Actors.start(rt, id, StoppingActor, nil)

    for event <- events, into: MapSet.new() do
      assert_receive {^id, ^event}, 1000
      event
    end
  end

  test "fixed attempt series use only their own bounded event dimensions" do
    metrics = Events.metrics()
    start = [:exagent, :model, :attempt, :start]
    stop = [:exagent, :model, :attempt, :stop]

    assert [%Telemetry.Metrics.Counter{measurement: :system_time, tags: [:stream, :source]}] =
             Enum.filter(metrics, &(&1.event_name == start))

    terminals = Enum.filter(metrics, &(&1.event_name == stop))

    assert [
             %Telemetry.Metrics.Counter{
               measurement: :duration,
               tags: [:stream, :source, :outcome]
             }
           ] = Enum.filter(terminals, &is_struct(&1, Telemetry.Metrics.Counter))

    assert [
             %Telemetry.Metrics.Summary{measurement: duration, tags: [:stream, :source, :outcome]}
           ] = Enum.filter(terminals, &is_struct(&1, Telemetry.Metrics.Summary))

    assert duration.(%{duration: System.convert_time_unit(71, :millisecond, :native)}) == 71

    assert for(
             %Telemetry.Metrics.Sum{measurement: field, tags: tags} <- terminals,
             do: {field, tags}
           ) ==
             Enum.map(
               [
                 :input_tokens,
                 :output_tokens,
                 :cache_read_tokens,
                 :cache_write_tokens,
                 :reasoning_tokens
               ],
               &{&1, [:source, :usage_quality, :usage_status]}
             )
  end

  test "structured output check metrics count runs and sum verdicts by mode" do
    metrics = Enum.filter(Events.metrics(), &(&1.event_name == [:exagent, :output, :checks]))

    assert [
             %Telemetry.Metrics.Counter{
               name: [:exagent, :output, :checks, :count],
               measurement: :total,
               tags: [:mode]
             },
             %Telemetry.Metrics.Sum{
               name: [:exagent, :output, :checks, :failed],
               measurement: :failed,
               tags: [:mode]
             },
             %Telemetry.Metrics.Sum{
               name: [:exagent, :output, :checks, :error],
               measurement: :error,
               tags: [:mode]
             }
           ] = metrics
  end

  test "both error counters tag typed Store, quota and handoff diagnostics" do
    reasons = [
      {{:continuation_checkpoint_failed, {:store_migration_required, 4}},
       "store_migration_required"},
      {{:continuation_checkpoint_failed, :private_backend_error},
       "continuation_checkpoint_failed"},
      {{:store_option_required, :segments, true}, "store_option_required"},
      {:run_header_missing, "run_header_missing"},
      {{:rate_limiter_migration_required, 1}, "rate_limiter_migration_required"},
      {:continuation_abort_conflict, "continuation_abort_conflict"},
      {:continuation_handoff_catalog_changed, "continuation_handoff_catalog_changed"},
      {:invalid_continuation_handoff, "invalid_continuation_handoff"},
      {:continuation_handoff_batch_failed, "continuation_handoff_batch_failed"},
      {:continuation_handoff_control_unconfirmed, "continuation_handoff_control_unconfirmed"},
      {:multiple_handoffs, "multiple_handoffs"},
      {{:handoff_refused, "private reason"}, "handoff_refused"},
      {{:unsupported, :handoff_audio_input}, "unsupported"},
      {:custom_error, "other"},
      {%RuntimeError{message: "private reason"}, "other"}
    ]

    for name <- [
          [:exagent, :run, :exception, :count],
          [:exagent, :model, :request, :exception, :count]
        ] do
      assert %Telemetry.Metrics.Counter{tag_values: tags} =
               Enum.find(Events.metrics(), &(&1.name == name))

      for {reason, type} <- reasons do
        assert tags.(%{reason: ExAgent.ErrorProjection.diagnostic(reason)}) == %{reason: type}
      end
    end
  end

  test "the internal telemetry emitter is hidden from the documentation" do
    assert {:docs_v1, _, :elixir, _, _, _, docs} = Code.fetch_docs(Events)

    assert {{:function, :execute, 3}, _, _, :hidden, _} =
             List.keyfind(docs, {:function, :execute, 3}, 0)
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
