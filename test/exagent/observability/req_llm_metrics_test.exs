defmodule ExAgent.Observability.ReqLLMMetricsTest do
  use ExUnit.Case, async: false
  import ExAgent.Test.Synchronization, only: [await_message: 1]
  require Record

  Record.defrecordp(
    :metric,
    Record.extract(:metric,
      from_lib: "opentelemetry_experimental/include/otel_metrics.hrl"
    )
  )

  Record.defrecordp(
    :histogram,
    Record.extract(:histogram,
      from_lib: "opentelemetry_experimental/include/otel_metrics.hrl"
    )
  )

  Record.defrecordp(
    :point,
    :histogram_datapoint,
    Record.extract(:histogram_datapoint,
      from_lib: "opentelemetry_experimental/include/otel_metrics.hrl"
    )
  )

  alias ExAgent.Observability.ReqLLM, as: Integration
  alias ExAgent.Observability.ReqLLM.Metrics
  alias ReqLLM.OpenTelemetry.Metrics, as: Mapper

  defmodule Exporter do
    @behaviour :otel_exporter_metrics
    def init(owner) do
      send(owner, {:reader, self()})
      {:ok, owner}
    end

    def export(metrics, _resource, owner) do
      send(owner, {:metrics, self(), metrics})
      :ok
    end

    def shutdown(_), do: :ok
  end

  defmodule SpanProcessor do
    def on_start(_, span, _), do: span

    def on_end(span, %{owner: owner}) do
      send(owner, {:restart_span, span})
      true
    end

    def force_flush(_), do: :ok
  end

  setup do
    old = Application.get_env(:opentelemetry_experimental, :readers)
    processors = Application.get_env(:opentelemetry, :processors)
    Application.put_env(:opentelemetry, :processors, [])

    Application.put_env(:opentelemetry_experimental, :readers, [
      %{module: :otel_metric_reader, config: %{exporter: {Exporter, self()}}}
    ])

    {:ok, started} = Application.ensure_all_started(:opentelemetry_experimental)
    assert :opentelemetry_experimental in started

    on_exit(fn ->
      Integration.detach()
      Application.stop(:opentelemetry_experimental)
      for app <- Enum.reverse(started), do: Application.stop(app)

      if old,
        do: Application.put_env(:opentelemetry_experimental, :readers, old),
        else: Application.delete_env(:opentelemetry_experimental, :readers)

      if processors,
        do: Application.put_env(:opentelemetry, :processors, processors),
        else: Application.delete_env(:opentelemetry, :processors)
    end)

    %{reader: await_reader()}
  end

  defp await_reader do
    await_message({:reader, reader})
    # The exporter initializes before the reader registers with the SDK.
    # A synchronous collection runs after that registration.
    assert collect(reader) == []
    reader
  end

  defp collect(reader) do
    :ok = :otel_metric_reader.call_collect(reader)

    # The SDK skips the exporter when collection is empty.
    receive do
      {:metrics, ^reader, metrics} -> metrics
    after
      0 -> []
    end
  end

  defp points(metrics, name) do
    for m <- metrics,
        metric(m, :name) == name,
        p <- histogram(metric(m, :data), :datapoints),
        do: p
  end

  test "public reader exports split token histograms and bounded timing series",
       %{reader: reader} do
    assert Metrics.metrics_available?()

    metadata = %{
      operation: :chat,
      provider: :openai,
      model: %{id: "fixture"},
      mode: :stream,
      usage: %{input_tokens: 3, output_tokens: 2},
      streaming: %{time_to_first_chunk: System.convert_time_unit(250, :millisecond, :native)}
    }

    duration = System.convert_time_unit(1000, :millisecond, :native)

    for record <- Mapper.stop(metadata, duration),
        do: Integration.record_histogram(record, metrics: [models: ["fixture"]])

    metrics = collect(reader)
    assert length(metrics) == 5
    [operation] = points(metrics, :"gen_ai.client.inference.duration")
    assert point(operation, :count) == 1
    assert point(operation, :sum) == 1.0
    [ttfc] = points(metrics, :"gen_ai.client.inference.time_to_first_chunk")
    assert point(ttfc, :sum) == 0.25
    [tpoc] = points(metrics, :"exagent.req_llm.stream.estimated_seconds_per_output_token")
    assert point(tpoc, :sum) == 0.375
    [input] = points(metrics, :"gen_ai.client.inference.operation.input_tokens")
    [output] = points(metrics, :"gen_ai.client.inference.operation.output_tokens")
    assert point(input, :sum) == 3
    assert point(output, :sum) == 2

    for p <- [input, output] do
      assert point(p, :count) == 1
      assert point(p, :attributes)["exagent.accounting.quality"] == "normalized"
      assert point(p, :attributes)["gen_ai.request.model"] == "fixture"
      assert point(p, :attributes)["gen_ai.operation.name"] == "chat"
      refute Map.has_key?(point(p, :attributes), "gen_ai.token.type")
    end

    assert Enum.find(
             metrics,
             &(metric(&1, :name) == :"gen_ai.client.inference.operation.input_tokens")
           )
           |> metric(:unit) == "{token}"
  end

  test "default off, malformed and unknown records do not produce instruments", %{reader: reader} do
    [record | _] = Mapper.stop(%{model: "fixture"}, 1)
    :ok = Metrics.record_histogram(record, [])

    for bad <- [
          %{record | name: "user-supplied-name"},
          %{record | value: -1},
          %{record | value: "secret"},
          %{},
          %{record | attributes: []}
        ] do
      assert :ok == Metrics.record_histogram(bad, metrics: [models: ["fixture"]])
    end

    assert collect(reader) == []
    assert_raise ArgumentError, fn -> Integration.attach(metrics: true) end

    assert_raise ArgumentError, fn ->
      Integration.attach(metrics: [models: List.duplicate("a", 33)])
    end
  end

  test "embedding histograms keep an evidenced zero and avoid duplicating stock bridges", %{
    reader: reader
  } do
    owner = self()
    model = "text-embedding-3-small"

    server =
      start_supervised!(
        {ExAgent.Test.MCPHTTPServer,
         owner: owner,
         handler: fn %{json: %{"input" => input}} ->
           usage = if input == "missing", do: %{}, else: %{prompt_tokens: 0}
           body = %{data: [%{index: 0, embedding: [0.25]}], usage: usage}
           {200, [{"content-type", "application/json"}], Jason.encode!(body)}
         end}
      )

    base_url = String.replace_suffix(ExAgent.Test.MCPHTTPServer.url(server), "/mcp", "")
    :ok = Integration.attach(metrics: [models: [model]])
    tracing = ExAgent.Observability.OpenTelemetry.new(metrics: [models: [model]])
    opts = [observability: tracing, req_llm: [api_key: "synthetic", base_url: base_url]]

    assert {:ok, %{usage: %{input_tokens: 0}}} =
             ExAgent.Embeddings.embed("openai:" <> model, "zero", opts)

    assert {:ok, %{usage: %{input_tokens: nil}}} =
             ExAgent.Embeddings.embed("openai:" <> model, "missing", opts)

    metrics = collect(reader)
    assert [duration] = points(metrics, :"gen_ai.client.embeddings.duration")
    assert point(duration, :count) == 2
    assert [tokens] = points(metrics, :"gen_ai.client.embeddings.operation.input_tokens")
    assert point(tokens, :count) == 1
    assert point(tokens, :sum) == 0
    assert point(tokens, :attributes)["gen_ai.operation.name"] == "embeddings"
    assert points(metrics, :"gen_ai.client.inference.operation.output_tokens") == []
  end

  test "untrusted attributes collapse to two finite model labels and a fixed error label",
       %{reader: reader} do
    for index <- 1..100 do
      [record] =
        Mapper.exception(%{model: "private-model-#{index}", exception: "private-error"}, 1)

      record = put_in(record.attributes["request_id"], "private-id-#{index}")
      Metrics.record_histogram(record, metrics: [models: ["fixture"]])
    end

    metrics = collect(reader)
    [p] = points(metrics, :"gen_ai.client.inference.duration")
    assert point(p, :count) == 100

    assert point(p, :attributes) == %{
             "gen_ai.request.model" => "other",
             "gen_ai.operation.name" => "chat",
             "gen_ai.provider.name" => "_OTHER",
             "error.type" => "_OTHER"
           }

    refute inspect(metrics) =~ "private-"
  end

  test "SDK restart recreates public instruments and stopped SDK calls are harmless", %{
    reader: reader
  } do
    [record | _] = Mapper.stop(%{model: "fixture"}, 1)
    Metrics.record_histogram(record, metrics: [models: ["fixture"]])
    assert [_] = collect(reader)
    :ok = Application.stop(:opentelemetry_experimental)
    assert :ok == Metrics.record_histogram(record, metrics: [models: ["fixture"]])
    {:ok, _} = Application.ensure_all_started(:opentelemetry_experimental)
    new_reader = await_reader()
    Metrics.record_histogram(record, metrics: [models: ["fixture"]])
    assert [metric] = collect(new_reader)
    assert [p] = histogram(metric(metric, :data), :datapoints)
    assert point(p, :count) == 1
  end

  test "the bridge keeps embeddings separate and leaves unqualified zero absent", %{
    reader: reader
  } do
    fixture = %{
      provider: :openai,
      model: %{id: "fixture"},
      usage: %{input_tokens: 3, output_tokens: 0}
    }

    duration = System.convert_time_unit(1, :millisecond, :native)

    records =
      Mapper.stop(Map.put(fixture, :operation, :embedding), duration) ++
        Mapper.stop(%{fixture | usage: %{input_tokens: 0, output_tokens: 0}}, duration)

    for record <- records,
        do: Integration.record_histogram(record, metrics: [models: ["fixture"]])

    metrics = collect(reader)
    assert [_] = points(metrics, :"gen_ai.client.embeddings.duration")
    assert [input] = points(metrics, :"gen_ai.client.embeddings.operation.input_tokens")
    assert point(input, :sum) == 3
    assert [_] = points(metrics, :"gen_ai.client.inference.duration")
    assert [] = points(metrics, :"gen_ai.client.inference.operation.input_tokens")
    assert [] = points(metrics, :"gen_ai.client.inference.operation.output_tokens")
  end

  test "native Fallback histograms count dispatches and distinguish evidenced zero from unknown",
       %{reader: reader} do
    tracing =
      ExAgent.Observability.OpenTelemetry.new(metrics: [models: ["test"], agents: ["planner"]])

    alias ExAgent.Message.Usage
    alias ExAgent.Models.{Fallback, Test}

    failure = %ExAgent.RequestError{provider: :test, status: 429, reason: :busy}

    group =
      Fallback.new(
        max_retries: 0,
        models: [
          %Test{script: [Test.stream([], {:error, failure})]},
          %Test{script: ["done"], usage: %Usage{input_tokens: 0, output_tokens: 2}}
        ]
      )

    agent = ExAgent.new(name: "planner", model: group, observability: tracing)
    assert {:ok, %{output: "done", request_count: 1}} = ExAgent.run(agent, "private prompt")

    metrics = collect(reader)
    durations = points(metrics, :"gen_ai.client.inference.duration")
    assert length(durations) == 2 and Enum.all?(durations, &(point(&1, :count) == 1))
    assert Enum.any?(durations, &(point(&1, :attributes)["error.type"] == "request_error"))
    assert [input] = points(metrics, :"gen_ai.client.inference.operation.input_tokens")
    assert point(input, :sum) == 0 and point(input, :count) == 1
    assert [output] = points(metrics, :"gen_ai.client.inference.operation.output_tokens")
    assert point(output, :sum) == 2 and point(output, :count) == 1
    refute Map.has_key?(point(input, :attributes), "error.type")
    assert [run] = points(metrics, :"gen_ai.invoke_agent.duration")

    assert point(run, :attributes) == %{
             "gen_ai.operation.name" => "invoke_agent",
             "gen_ai.agent.name" => "planner"
           }

    refute inspect(metrics) =~ "private prompt"
  end

  def record_attempt(event, measurements, metadata, owner),
    do: send(owner, {:attempt, event, measurements, metadata})

  for native? <- [false, true] do
    @tag native?: native?
    test "a ReqLLM dispatch contributes to one GenAI metric source (native: #{native?})",
         %{reader: reader, native?: native?} do
      assert :ok == Integration.attach(metrics: [models: ["fixture"]])
      owner = self()
      attempt_stop = [:exagent, :model, :attempt, :stop]
      handler = make_ref()
      :ok = :telemetry.attach(handler, attempt_stop, &__MODULE__.record_attempt/4, owner)
      on_exit(fn -> :telemetry.detach(handler) end)

      transport = fn request ->
        send(owner, :request)

        body =
          Jason.encode!(%{
            "id" => "fixture",
            "model" => "fixture",
            "choices" => [
              %{
                "index" => 0,
                "message" => %{"role" => "assistant", "content" => "done"},
                "finish_reason" => "stop"
              }
            ],
            "usage" => %{"prompt_tokens" => 3, "completion_tokens" => 2, "total_tokens" => 5}
          })

        {request,
         Req.Response.new(
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: body
         )}
      end

      model =
        ExAgent.Models.ReqLLM.new(
          model: %{
            provider: :openai,
            id: "fixture",
            capabilities: %{reasoning: %{enabled: false}, tools: %{enabled: true}},
            extra: %{wire: %{protocol: "openai_chat"}}
          },
          api_key: "synthetic",
          profile: :chat_tools_v1,
          base_url: "https://fixture.invalid/v1",
          http_options: [adapter: ExAgent.Test.ReqTransport.bind(transport)]
        )

      assert {:ok, %{request_count: 1} = result} =
               ExAgent.run(
                 ExAgent.new(
                   model: model,
                   observability:
                     ExAgent.Observability.OpenTelemetry.new(
                       metrics: if(native?, do: [models: ["fixture"]], else: false)
                     )
                 ),
                 "PRIVATE_PROMPT"
               )

      assert result.output == "done"
      assert result.usage.input_tokens == 3
      assert_receive :request
      refute_receive :request, 0

      assert_received {:attempt, ^attempt_stop, %{duration: _, input_tokens: 3, output_tokens: 2},
                       %{
                         model: "fixture",
                         provider: "openai",
                         source: :adapter,
                         outcome: :succeeded,
                         usage_quality: "normalized"
                       }}

      refute_received {:attempt, ^attempt_stop, _, _}
      metrics = collect(reader)
      [duration] = points(metrics, :"gen_ai.client.inference.duration")
      assert point(duration, :count) == 1

      [input] = points(metrics, :"gen_ai.client.inference.operation.input_tokens")
      [output] = points(metrics, :"gen_ai.client.inference.operation.output_tokens")
      assert point(input, :sum) == 3 and point(output, :sum) == 2

      names = MapSet.new(metrics, &Atom.to_string(metric(&1, :name)))
      reporter_names = MapSet.new(ExAgent.Telemetry.metrics(), &Enum.join(&1.name, "."))
      assert MapSet.disjoint?(names, reporter_names)
      refute inspect(metrics) =~ "PRIVATE_PROMPT"

      assert length(
               :telemetry.list_handlers([:req_llm, :request, :start])
               |> Enum.filter(&(&1.id == Integration))
             ) == 1
    end
  end

  test "default ExAgent tracing follows a restarted application-owned SDK" do
    agent = ExAgent.new(model: "test", observability: ExAgent.Observability.OpenTelemetry.new())
    assert {:ok, _} = ExAgent.run(agent, "before")
    :ok = Application.stop(:opentelemetry_experimental)
    :ok = Application.stop(:opentelemetry)
    Application.put_env(:opentelemetry, :processors, [{SpanProcessor, %{owner: self()}}])
    {:ok, _} = Application.ensure_all_started(:opentelemetry)
    assert {:ok, _} = ExAgent.run(agent, "after")
    assert_receive {:restart_span, _}
    assert_receive {:restart_span, _}
    refute_receive {:restart_span, _}, 0
  end
end
