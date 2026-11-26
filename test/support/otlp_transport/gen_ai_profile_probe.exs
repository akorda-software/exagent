# Opt-in, synthetic trace and metric transport through the official Collector.
Code.require_file("../../../examples/flow_pipeline.exs", __DIR__)

defmodule ExAgent.Test.GenAIProfileProbe do
  import ExUnit.Assertions
  alias ExAgent.Examples.FlowPipeline
  alias ExAgent.Message.{Part, Usage}
  alias ExAgent.Models.{Fallback, Test}
  alias ExAgent.Observability.{BoundedProcessor, OpenTelemetry}
  alias ExAgent.Test.NativeOTLPReceiver, as: Receiver

  @tool_result "WITHHELD_COLLECTOR_RESULT"
  @private_prompt "PRIVATE_COLLECTOR_PROMPT"
  @revision "d0e74ba6c48bcc4ded473b1828a8212f06b23753"

  defmodule MetricExporter do
    def init({owner, opts}) do
      {:ok, state} = :otel_exporter_metrics_otlp.init(opts)
      send(owner, {:metric_reader, self()})
      {:ok, state}
    end

    defdelegate export(metrics, resource, state), to: :otel_exporter_metrics_otlp
    defdelegate shutdown(state), to: :otel_exporter_metrics_otlp
  end

  def run(binary, work) do
    assert System.get_env("EXAGENT_OFFLINE") == "1"
    assert {:ok, receiver} = Receiver.start_link()
    endpoint = "http://127.0.0.1:#{Receiver.port(receiver)}"
    collector = start_collector(binary, work, endpoint)

    try do
      assert_receive {^collector, {:data, ready}}, 5_000

      assert %{"type" => "ready", "version" => "0.162.0", "grpc_port" => port} =
               Jason.decode!(ready)

      {tracing, reader} = start_sdk("http://127.0.0.1:#{port}")
      flow = FlowPipeline.execute(tracing, nil)
      fallback = run_fallback(tracing)
      assert_guarded_result(tracing)

      :ok = BoundedProcessor.force_flush(__MODULE__)
      traces = payload(receiver, "/v1/traces")
      assert_traces(traces, flow, fallback)

      collect = Task.async(fn -> :otel_metric_reader.call_collect(reader) end)
      metrics = payload(receiver, "/v1/metrics")
      assert :ok == Task.await(collect, 5_000)
      assert_metrics(metrics)
      IO.puts("GENAI_V010_COLLECTOR_OK: traces and histogram payloads received")
    after
      assert Port.command(collector, "STOP\n")
      assert_receive {^collector, {:data, closed}}, 4_000

      assert %{"type" => "closed", "reason" => "stop", "group_closed" => true} =
               Jason.decode!(closed)

      assert_receive {^collector, {:exit_status, 0}}, 1_000
      Receiver.stop(receiver)
    end
  end

  defp start_collector(binary, work, endpoint) do
    recipe = Path.expand("../../../examples/otlp_transport", __DIR__)
    config = Path.join(work, "gen-ai-collector.yaml")

    yaml =
      Path.join(recipe, "collector.yaml")
      |> File.read!()
      |> String.replace(
        "    encoding: proto",
        "    metrics_endpoint: #{endpoint}/v1/metrics\n    encoding: proto"
      )
      |> Kernel.<>(
        "    metrics:\n      receivers: [otlp]\n      processors: [memory_limiter]\n      exporters: [otlp_http/backend]\n"
      )

    File.write!(config, yaml)

    Port.open({:spawn_executable, System.find_executable("python3")}, [
      :binary,
      :exit_status,
      {:packet, 4},
      {:args,
       [
         Path.join(recipe, "collector.py"),
         "--run",
         "--binary",
         Path.expand(binary),
         "--config",
         config,
         "--log",
         Path.join(work, "gen-ai-collector.jsonl"),
         "--http-endpoint",
         endpoint <> "/v1/traces",
         "--lifetime-ms",
         "25000"
       ]}
    ])
  end

  defp start_sdk(endpoint) do
    Application.put_env(:opentelemetry, :processors, [])
    Application.put_env(:req_llm, :load_dotenv, false)
    opts = %{protocol: :grpc, endpoints: [endpoint]}

    Application.put_env(:opentelemetry_experimental, :readers, [
      %{module: :otel_metric_reader, config: %{exporter: {MetricExporter, {self(), opts}}}}
    ])

    for app <- [:opentelemetry_exporter, :opentelemetry_experimental, :exagent],
        do: assert(match?({:ok, _}, Application.ensure_all_started(app)))

    assert_receive {:metric_reader, reader}, 2_000
    assert :ok == :otel_metric_reader.call_collect(reader)
    resource = :otel_resource.create(%{"service.name" => "exagent-genai-v010-probe"})

    assert {:ok, _} =
             :otel_tracer_provider_sup.start(__MODULE__, resource, %{
               sampler: :always_on,
               id_generator: :otel_id_generator,
               deny_list: [],
               processors: [
                 {BoundedProcessor,
                  %{
                    name: __MODULE__,
                    resource: resource,
                    exporter: {:opentelemetry_exporter, opts},
                    max_queue_size: 64,
                    max_export_batch_size: 64,
                    scheduled_delay_ms: 60_000
                  }}
               ]
             })

    tracer =
      :otel_tracer_provider.get_tracer(__MODULE__, :exagent, "genai-profile-probe", :undefined)

    owner = self()

    tracing =
      OpenTelemetry.new(
        tracer: tracer,
        metrics: [models: ["test"], agents: ["router", "parallel"], tools: ["effect"]],
        content: true,
        redact: fn
          :input_messages, _ ->
            {:ok,
             [%{"role" => "user", "parts" => [%{"type" => "text", "content" => "redacted"}]}]}

          :tool_result, @tool_result ->
            send(owner, :withheld_reached_redactor)
            :drop

          _, _ ->
            :drop
        end
      )

    {tracing, reader}
  end

  defp run_fallback(tracing) do
    failure = %ExAgent.RequestError{provider: :test, status: 429, reason: :busy}

    group =
      Fallback.new(
        max_retries: 0,
        models: [
          %Test{script: [Test.stream([], {:error, failure})]},
          %Test{script: ["done"], usage: %Usage{input_tokens: 0, output_tokens: 2}}
        ]
      )

    compaction =
      ExAgent.Compaction.capability(ExAgent.Compaction.Summary,
        threshold_tokens: 0,
        keep_recent: 0,
        summarize: fn _ -> "synthetic summary" end
      )

    history = [
      ExAgent.Message.new_request([%Part.User{content: "old prompt"}]),
      ExAgent.Message.new_response([%Part.Text{content: "old answer"}])
    ]

    agent = ExAgent.new(model: group, observability: tracing, capabilities: [compaction])

    assert {:ok, %{request_count: 1, output: "done"} = result} =
             ExAgent.run(agent, @private_prompt, stream_text: true, message_history: history)

    result
  end

  defp assert_guarded_result(tracing) do
    tool = ExAgent.Tool.new(name: "private", takes_ctx: false, call: fn _ -> @tool_result end)
    call = %Part.ToolCall{tool_name: "private", tool_call_id: "private-call", args: %{}}
    guard = ExAgent.Guardrail.tool_output("private", fn _ -> {:tripwire, nil} end)

    agent =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}]},
        observability: tracing,
        tools: [tool],
        capabilities: [guard]
      )

    assert {:error, %ExAgent.RunError{reason: {:guardrail_tripped, _, :tool_output, _}}} =
             ExAgent.run(agent, @private_prompt)

    refute_received :withheld_reached_redactor
  end

  defp payload(receiver, path) do
    assert_receive {:native_otlp_request, ^receiver, handler, request}, 5_000
    assert request.method == :POST and request.path == path
    assert request.headers["content-type"] == "application/x-protobuf"
    Receiver.reply(handler, 200, <<>>)
    refute request.body =~ @private_prompt
    refute request.body =~ @tool_result
    request.body
  end

  defp assert_traces(bytes, flow, fallback) do
    %{resource_spans: resources} =
      :opentelemetry_exporter_trace_service_pb.decode_msg(bytes, :export_trace_service_request)

    spans =
      for resource <- resources, scope <- resource.scope_spans, span <- scope.spans, do: span

    for {run_id, name} <- [{flow.router.run_id, "router"}, {flow.parallel.run_id, "parallel"}] do
      assert [workflow] =
               Enum.filter(
                 spans,
                 &(attrs(&1)["exagent.run_id"] == run_id &&
                     attrs(&1)["gen_ai.operation.name"] == "invoke_workflow")
               )

      assert workflow.name == "invoke_workflow " <> name
      assert workflow.kind == :SPAN_KIND_INTERNAL
      assert attrs(workflow)["gen_ai.agent.name"] == name
    end

    assert [logical] =
             Enum.filter(
               spans,
               &(&1.name == "exagent.model_request" &&
                   attrs(&1)["exagent.run_id"] == fallback.run_id)
             )

    attempts = Enum.filter(spans, &(&1.parent_span_id == logical.span_id))
    assert length(attempts) == 2

    for attempt <- attempts do
      assert attempt.name == "chat test" and attempt.kind == :SPAN_KIND_CLIENT
      assert attrs(attempt)["gen_ai.conversation.compacted"] == true
      assert attrs(attempt)["exagent.attempt.dispatched"] == true
      assert is_binary(attrs(attempt)["exagent.attempt.id"])

      assert [%{"parts" => [%{"content" => "redacted"}]}] =
               Jason.decode!(attrs(attempt)["exagent.content.input_messages"])
    end

    assert [withheld] = Enum.filter(spans, &(attrs(&1)["exagent.tool.content_withheld"] == true))
    refute Map.has_key?(attrs(withheld), "exagent.content.tool_result")

    for span <- spans do
      assert attrs(span)["exagent.gen_ai.revision"] == @revision
      refute Map.has_key?(attrs(span), "gen_ai.input.messages")
      refute Map.has_key?(attrs(span), "gen_ai.tool.call.result")
    end
  end

  defp assert_metrics(bytes) do
    %{resource_metrics: resources} =
      :opentelemetry_exporter_metrics_service_pb.decode_msg(
        bytes,
        :export_metrics_service_request
      )

    metrics =
      for resource <- resources, scope <- resource.scope_metrics, m <- scope.metrics, do: m

    by_name = Map.new(metrics, &{&1.name, &1})

    assert %{
             "gen_ai.client.inference.operation.input_tokens" => %{unit: "{token}"},
             "gen_ai.client.inference.operation.output_tokens" => %{unit: "{token}"},
             "gen_ai.client.inference.duration" => %{unit: "s"},
             "gen_ai.invoke_agent.duration" => %{unit: "s"},
             "gen_ai.execute_tool.duration" => %{unit: "s"}
           } = by_name

    refute Map.has_key?(by_name, "gen_ai.client.token.usage")

    %{
      "gen_ai.client.inference.duration" => %{data: {:histogram, %{data_points: durations}}},
      "gen_ai.invoke_agent.duration" => %{data: {:histogram, %{data_points: agents}}}
    } = by_name

    assert Enum.sum(Enum.map(durations, & &1.count)) == 10
    assert Enum.any?(durations, &(attrs(&1)["error.type"] == "request_error" && &1.count == 1))

    workflows =
      for point <- agents,
          attrs(point)["gen_ai.operation.name"] == "invoke_workflow",
          do: attrs(point)["gen_ai.agent.name"]

    assert Enum.sort(workflows) == ["parallel", "router"]
  end

  defp attrs(%{attributes: attributes}) do
    Map.new(attributes, fn %{key: key, value: %{value: {_, value}}} -> {key, value} end)
  end
end

[collector, work] = System.argv()
ExAgent.Test.GenAIProfileProbe.run(collector, Path.expand(work))
