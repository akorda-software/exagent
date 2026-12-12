Code.require_file("../../../examples/flow_pipeline.exs", __DIR__)

defmodule ExAgent.Observability.OpenTelemetryTest do
  use ExUnit.Case, async: false
  import ExAgent.TestSupport.Read, only: [read_ok!: 1]
  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))
  Record.defrecordp(:link, Record.extract(:link, from_lib: "opentelemetry/include/otel_span.hrl"))

  alias ExAgent.Observability.{OpenTelemetry, BoundedProcessor}
  alias ExAgent.Coordination.{Composition, Flow}
  alias ExAgent.{Run, RunError, Server, Session, Store, Tool}
  alias ExAgent.Test.ContinuationTraceFixture, as: TraceFixture
  alias ExAgent.Test.NamedModel
  alias ExAgent.Models.Fallback
  alias ExAgent.Models.Test, as: TestModel
  alias ExAgent.Message.{Response, Usage, Part}

  @provider :exagent_instrumentation_test
  @processor :exagent_instrumentation_export
  @secret "synthetic_C6_SECRET_94e7"
  @legacy_content_keys ~w(gen_ai.system_instructions gen_ai.input.messages gen_ai.output.messages
                          gen_ai.tool.call.arguments gen_ai.tool.call.result)
  @content_keys ~w(exagent.content.system_instructions exagent.content.input_messages exagent.content.output_messages
                   exagent.content.tool_arguments exagent.content.tool_result)

  defmodule Exporter do
    def init(pid), do: {:ok, pid}

    def export(table, resource, pid) do
      send(pid, {:otel_batch, :ets.tab2list(table), resource})
      :ok
    end

    def shutdown(_), do: :ok
  end

  defmodule FailingModel do
    @behaviour ExAgent.Model
    defstruct [:secret]

    def request(model, _, _, _),
      do:
        {:error,
         %ExAgent.RequestError{
           provider: :openai,
           status: 503,
           reason: {:http_error, model.secret},
           model: model
         }}

    def model_name(_), do: "failing"
    def system(_), do: "openai"
  end

  defmodule UnfinishedStream do
    @behaviour ExAgent.Model
    defstruct [:owner]

    def model_name(_), do: "unfinished"
    def system(_), do: "test"
    def request(_, _, _, _), do: {:error, {:unsupported, :buffered}}

    def request_stream(model, _, _, _) do
      report = %Usage{input_tokens: 2, output_tokens: 1}

      Stream.resource(
        fn -> [{:usage, report}, {:text_delta, "draft"}] end,
        fn
          [event | rest] -> {[event], rest}
          [] -> {:halt, []}
        end,
        fn _ ->
          current = OpenTelemetry.current_model_span()
          send(model.owner, {:provider_close, :otel_span.span_id(current)})
        end
      )
    end
  end

  defmodule FlakyStore do
    def load_agent_snapshot(_, _), do: {:error, :not_found}

    def save_agent_snapshot(agent, snapshot) do
      Agent.get_and_update(agent, fn {count, pid} ->
        send(pid, {:saved, snapshot})
        result = if count == 0, do: {:error, "synthetic_C6_SECRET_94e7"}, else: :ok
        {result, {count + 1, pid}}
      end)
    end
  end

  defmodule Output do
    use Ecto.Schema
    @primary_key false
    embedded_schema do
      field(:answer, :string)
    end

    def changeset(value, attrs),
      do:
        value
        |> Ecto.Changeset.cast(attrs, [:answer])
        |> Ecto.Changeset.validate_required([:answer])
  end

  setup_all do
    old = Application.get_env(:opentelemetry, :processors)
    Application.put_env(:opentelemetry, :processors, [])
    {:ok, started} = Application.ensure_all_started(:opentelemetry)

    on_exit(fn ->
      if :opentelemetry in started, do: Application.stop(:opentelemetry)

      if old == nil,
        do: Application.delete_env(:opentelemetry, :processors),
        else: Application.put_env(:opentelemetry, :processors, old)
    end)

    :ok
  end

  setup do
    :otel_ctx.clear()
    resource = :otel_resource.create(%{"service.name" => "application-owned"})

    config = %{
      sampler: :always_on,
      id_generator: :otel_id_generator,
      deny_list: [],
      processors: [
        {BoundedProcessor,
         %{
           name: @processor,
           resource: resource,
           exporter: {Exporter, self()},
           max_queue_size: 256,
           max_export_batch_size: 64,
           scheduled_delay_ms: 10,
           exporting_timeout_ms: 1000
         }}
      ]
    }

    {:ok, provider} = :otel_tracer_provider_sup.start(@provider, resource, config)
    wait_ready()
    tracer = :otel_tracer_provider.get_tracer(@provider, :exagent, "1", :undefined)
    global = :opentelemetry.get_tracer()

    on_exit(fn ->
      :supervisor.terminate_child(:otel_tracer_provider_sup, provider)
    end)

    %{
      tracing: OpenTelemetry.new(tracer: tracer),
      tracer: tracer,
      global: global,
      resource: resource
    }
  end

  test "stock embeddings and rerank emit one content-free client span per dispatch", %{
    tracing: tracing,
    tracer: tracer
  } do
    owner = self()
    model = "text-embedding-3-small"

    fixture = %{
      data: [%{index: 0, embedding: [0.125, 0.25]}],
      usage: %{prompt_tokens: 200},
      model: model
    }

    server =
      start_supervised!(
        {ExAgent.Test.MCPHTTPServer,
         owner: owner,
         handler: fn
           %{path: "/embeddings"} ->
             {200, [{"content-type", "application/json"}], Jason.encode!(fixture)}

           %{path: "/v2/rerank"} ->
             {503, [{"content-type", "application/json"}], Jason.encode!(%{error: @secret})}
         end}
      )

    url = String.replace_suffix(ExAgent.Test.MCPHTTPServer.url(server), "/mcp", "")
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler,
        [[:exagent, :embeddings, :request, :start], [:exagent, :embeddings, :request, :stop]],
        &__MODULE__.embedding_event/4,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    :ok = ExAgent.Observability.ReqLLM.attach()
    on_exit(fn -> ExAgent.Observability.ReqLLM.detach() end)
    rd = [api_key: "offline-key", base_url: url]

    {{:error, %{status: 503}}, parent} =
      in_app_span(tracer, fn _ ->
        assert {:ok, _} =
                 ExAgent.Embeddings.embed("openai:" <> model, @secret,
                   observability: tracing,
                   req_llm: [dimensions: 2, encoding_format: "float"] ++ rd
                 )

        ExAgent.Embeddings.rerank("cohere:rerank-v3.5", @secret, [@secret],
          observability: tracing,
          req_llm: rd
        )
      end)

    assert_received {:embedding_event, :start, %{system_time: _},
                     %{operation: "embeddings", telemetry_span_context: first}}

    assert_received {:embedding_event, :stop, %{input_tokens: 200, duration: _} = measurements,
                     %{
                       telemetry_span_context: ^first,
                       usage_status: :partial,
                       cost_status: :known
                     }}

    refute Map.has_key?(measurements, :output_tokens)

    assert_received {:embedding_event, :start, _,
                     %{operation: "rerank", telemetry_span_context: second}}

    assert_received {:embedding_event, :stop, stopped,
                     %{
                       telemetry_span_context: ^second,
                       outcome: :failed,
                       http_status: 503,
                       usage_status: :unknown
                     } = failure}

    assert Map.keys(stopped) == [:duration]
    refute :erlang.term_to_binary(failure) =~ @secret

    spans = collect(3)
    assert [embed] = kind(spans, :embeddings)
    assert [rerank] = kind(spans, :rerank)
    assert embed.name == "embeddings " <> model
    assert rerank.name == "exagent.rerank rerank-v3.5"
    assert embed.kind == :client and rerank.kind == :client
    assert embed.parent_id == :otel_span.span_id(parent)
    assert rerank.parent_id == embed.parent_id
    assert embed.attrs["exagent.request_id"] == first
    assert rerank.attrs["exagent.request_id"] == second
    assert embed.attrs["gen_ai.embeddings.dimension.count"] == 2
    assert embed.attrs["gen_ai.request.encoding_formats"] == ["float"]
    assert embed.attrs["gen_ai.usage.input_tokens"] == 200
    assert embed.attrs["gen_ai.provider.name"] == "openai"
    assert embed.attrs["server.address"] == "127.0.0.1"
    refute Map.has_key?(embed.attrs, "gen_ai.usage.output_tokens")
    refute Map.has_key?(rerank.attrs, "gen_ai.retrieval.documents")
    assert rerank.attrs["error.type"] == "result_unconfirmed"
    refute :erlang.term_to_binary(spans) =~ @secret
    refute_receive {:otel_batch, _, _}, 50
  end

  def embedding_event([:exagent, :embeddings, :request, stage], measurements, metadata, owner),
    do: send(owner, {:embedding_event, stage, measurements, metadata})

  test "media inherits tracing in tools and reports qualified usage without content", %{
    tracing: tracing
  } do
    alias ExAgent.{Media, Test.MCPHTTPServer, Tool.ResultStore}

    server =
      start_supervised!(
        {MCPHTTPServer,
         owner: self(),
         handler: fn
           %{path: "/audio/speech"} ->
             {200, [{"content-type", "audio/wav"}], @secret}

           %{path: "/audio/transcriptions"} ->
             {503, [{"content-type", "application/json"}], Jason.encode!(%{error: @secret})}
         end}
      )

    url = String.replace_suffix(MCPHTTPServer.url(server), "/mcp", "")
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach_many(
        handler,
        [[:exagent, :media, :request, :start], [:exagent, :media, :request, :stop]],
        &__MODULE__.media_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok = ExAgent.Observability.ReqLLM.attach()
    on_exit(fn -> ExAgent.Observability.ReqLLM.detach() end)

    store = {ResultStore.ETS, start_supervised!({ResultStore.ETS, []})}
    opts = [req_llm: [api_key: @secret, base_url: url]]

    tools =
      Media.tools(
        result_store: store,
        speak: [model: "openai:tts-1", price_per_unit_cents: 0.125] ++ opts
      )

    agent =
      ExAgent.new(
        observability: tracing,
        model: %TestModel{
          script: [{:tool_calls, [call("media_speak", "speak", %{"text" => @secret})]}, "done"]
        },
        tools: tools
      )

    assert {:ok, %{run_id: run_id}} = ExAgent.run(agent, @secret)

    assert {:error, %{reason: :result_unconfirmed, status: 503}} =
             Media.transcribe(
               "openai:whisper-1",
               {:binary, @secret, "audio/wav"},
               [observability: tracing] ++ opts
             )

    assert_received {:media_event, :start, %{system_time: _},
                     %{
                       operation: "speak",
                       run_id: ^run_id,
                       call_ref: "call_v2_" <> _,
                       telemetry_span_context: speech_id
                     }}

    chars = String.length(@secret)

    assert_received {:media_event, :stop, %{duration: _, input_characters: ^chars} = measured,
                     %{
                       telemetry_span_context: ^speech_id,
                       outcome: :succeeded,
                       usage_status: :partial,
                       cost_status: :known,
                       cost_quality: "estimated",
                       cost_cents: cents,
                       usage_units: %{
                         "input_characters" => %{"quality" => "measured", "value" => ^chars}
                       }
                     } = accounted}

    assert cents == chars * 0.125
    assert Map.keys(measured) |> Enum.sort() == [:duration, :input_characters]
    refute :erlang.term_to_binary(accounted) =~ @secret

    assert_received {:media_event, :start, _,
                     %{operation: "transcribe", telemetry_span_context: transcription_id}}

    assert_received {:media_event, :stop, %{duration: _} = measurements,
                     %{
                       telemetry_span_context: ^transcription_id,
                       outcome: :failed,
                       reason: :result_unconfirmed,
                       http_status: 503,
                       usage_status: :unknown,
                       cost_status: :unknown,
                       usage_units: %{
                         "audio_input_milliseconds" => %{
                           "availability" => "unavailable",
                           "value" => nil
                         }
                       }
                     } = failed}

    assert Map.keys(measurements) == [:duration]
    refute Map.has_key?(failed, :cost_cents)
    refute :erlang.term_to_binary(failed) =~ @secret

    spans = collect(6)
    assert [tool] = kind(spans, :tool)
    assert [speech, transcription] = Enum.sort_by(kind(spans, :media), & &1.name)
    assert speech.kind == :client and transcription.kind == :client
    assert speech.name == "exagent.media.speak tts-1"
    assert speech.parent_id == tool.id
    assert speech.attrs["exagent.request_id"] == speech_id
    assert speech.attrs["exagent.usage.input_characters"] == chars
    assert speech.attrs["exagent.usage.input_characters.quality"] == "measured"
    assert speech.attrs["exagent.cost.cents"] == cents
    assert transcription.attrs["exagent.request_id"] == transcription_id
    assert transcription.attrs["http.response.status_code"] == 503
    assert transcription.attrs["error.type"] == "result_unconfirmed"

    assert transcription.attrs["exagent.usage.audio_input_milliseconds.availability"] ==
             "unavailable"

    refute Map.has_key?(transcription.attrs, "exagent.usage.audio_input_milliseconds")
    refute Map.has_key?(transcription.attrs, "exagent.cost.cents")
    refute :erlang.term_to_binary(spans) =~ @secret
    refute_receive {:otel_batch, _, _}, 50
  end

  def media_event([:exagent, :media, :request, stage], measurements, metadata, owner),
    do: send(owner, {:media_event, stage, measurements, metadata})

  test "exports a returned service tier only on the opt-in model span", %{tracer: tracer} do
    assert_raise ArgumentError, ~r/service_tier/, fn ->
      OpenTelemetry.new(service_tier: "true")
    end

    for {opts, tier, expected} <- [
          {[], "priority", nil},
          {[service_tier: true], nil, nil},
          {[service_tier: true], "priority", "priority"}
        ] do
      tracing = OpenTelemetry.new([tracer: tracer] ++ opts)
      usage = Usage.with_service_tier(%Usage{input_tokens: 1, output_tokens: 1}, tier)
      agent = ExAgent.new(model: %TestModel{script: ["ok"], usage: usage}, observability: tracing)

      assert {:ok, %{output: "ok"}} = ExAgent.run(agent, "go")

      spans = collect(2)
      assert [model] = kind(spans, :model)
      assert model.attrs["gen_ai.response.service_tier"] == expected

      for %{attrs: attrs} <- spans -- [model] do
        refute Map.has_key?(attrs, "gen_ai.response.service_tier")
      end
    end
  end

  test "a C7 resume links to the paused span under the new worker's parent", %{tracer: tracer} do
    assert_linked_resume(trace_config(), tracer)
  end

  test "Fallback attempts remain descendants of each linked C7 run", %{tracer: tracer} do
    assert_linked_resume(trace_config(), tracer, true)
  end

  for segments <- [false, true] do
    @tag :postgres
    test "PostgreSQL persists the pause link and consumes it on claim (segments=#{segments})", %{
      tracer: tracer
    } do
      namespace = Run.new_id("c7-trace")
      repo = ExAgent.TestRepo

      descriptor =
        if unquote(segments) do
          table = String.replace(namespace, "-", "_")
          :ok = Store.Postgres.migrate(repo, table)

          for stmt <- Store.Postgres.migration_sql(:up, version: 3, table: table),
              do: repo.query!(stmt, [], log: false)

          on_exit(fn ->
            for version <- [4, 2, 1],
                stmt <- Store.Postgres.migration_sql(:down, version: version, table: table),
                do: repo.query!(stmt, [], log: false)
          end)

          {Store.Postgres, {repo, table: table, segments: true}}
        else
          {Store.Postgres, repo}
        end

      assert_linked_resume(
        TraceFixture.config(Store.scoped(descriptor, namespace), :durable),
        tracer
      )
    end
  end

  test "a pause with default tracing uses the prior record format and resumes with linked tracing enabled",
       %{tracer: tracer, tracing: tracing} do
    c = trace_config()
    {agent, tool} = TraceFixture.agent(self())
    opts = [continuation: c, observability: tracing, permissions: TraceFixture.ask()]

    assert tracing.link_continuations == false

    assert_raise ArgumentError, ~r/link_continuations/, fn ->
      OpenTelemetry.new(link_continuations: "true")
    end

    assert {:ok, %{status: :paused}} = ExAgent.run(agent, "review request", opts)
    assert {:ok, pending} = Store.load_record(c.store, :agent, c.id)
    refute Map.has_key?(pending["execution"], "pause_trace")
    reference = TraceFixture.approve(c, tool)

    opts =
      Keyword.put(
        opts,
        :observability,
        OpenTelemetry.new(tracer: tracer, link_continuations: true)
      )

    assert {:ok, %{status: :succeeded}} = ExAgent.resume(agent, reference, opts)
    assert_received :trace_fixture_effect
    assert [first, second] = trace_runs()
    assert first.links == [] and second.links == []
  end

  test "successive stream pauses link to the immediately preceding attempt", %{tracer: tracer} do
    c = trace_config()
    {agent, tool} = TraceFixture.agent(self(), 2)
    tracing = OpenTelemetry.new(tracer: tracer, link_continuations: true)
    opts = [continuation: c, observability: tracing, permissions: TraceFixture.ask()]

    assert {:result, %{status: :paused, run_id: run_id}} =
             agent |> ExAgent.run_stream("review request", opts) |> Enum.at(-1)

    refute_received :trace_fixture_effect
    reference = TraceFixture.approve(c, tool)

    assert {:result, %{status: :paused, run_id: ^run_id}} =
             agent |> ExAgent.resume_stream(reference, opts) |> Enum.at(-1)

    assert {:ok, pending} = Store.load_record(c.store, :agent, c.id)
    assert_received :trace_fixture_effect
    refute_received :trace_fixture_effect
    reference = TraceFixture.approve(c, tool)

    assert {:result, %{status: :succeeded, run_id: ^run_id}} =
             agent |> ExAgent.resume_stream(reference, opts) |> Enum.at(-1)

    assert_received :trace_fixture_effect
    refute_received :trace_fixture_effect
    assert [first, second, third] = trace_runs()
    assert first.links == []
    assert_link(second, first)
    assert_link(third, second)
    assert pending["execution"]["pause_trace"] == span_ids(second)
  end

  test "resuming with linking disabled consumes the saved IDs without creating a link", %{
    tracer: tracer,
    tracing: tracing
  } do
    c = trace_config()
    {agent, tool} = TraceFixture.agent(self())
    linked = OpenTelemetry.new(tracer: tracer, link_continuations: true)
    opts = [continuation: c, permissions: TraceFixture.ask()]

    assert {:ok, %{status: :paused}} =
             ExAgent.run(agent, "review", [observability: linked] ++ opts)

    reference = TraceFixture.approve(c, tool)
    assert {:ok, ready} = Store.load_record(c.store, :agent, c.id)
    assert map_size(ready["execution"]["pause_trace"]) == 2

    assert {:ok, %{status: :succeeded}} =
             ExAgent.resume(agent, reference, [observability: tracing] ++ opts)

    assert {:ok, terminal} = Store.load_record(c.store, :agent, c.id)
    refute Map.has_key?(terminal["execution"], "pause_trace")
    assert [first, second] = trace_runs()
    assert first.links == [] and second.links == []
  end

  for {workflow, kind_opts} <- [{Composition, []}, {Flow, [kind: :parallel]}] do
    test "#{inspect(workflow)} links only its structural attempt span", %{tracer: tracer} do
      c = trace_config()
      {agent, tool} = TraceFixture.agent(self())
      tracing = OpenTelemetry.new(tracer: tracer, link_continuations: true)
      module = unquote(workflow)

      step =
        Map.take(c, [:definition, :policy, :model_ref, :model_codec])
        |> Map.merge(%{id: "step", agent: agent, output_ref: TraceFixture.ref("text")})

      definition = module.new([id: "workflow", version: "1", steps: [step]] ++ unquote(kind_opts))

      opts = [
        continuation: Map.drop(c, [:definition, :model_ref, :model_codec]),
        observability: tracing,
        step_options: %{"step" => [permissions: TraceFixture.ask()]}
      ]

      assert {:ok, %{status: :paused, run_id: run_id}} =
               module.run(definition, "review request", opts)

      assert {:ok, pending} = Store.load_record(c.store, :agent, c.id)
      reference = TraceFixture.approve(c, tool)

      assert {:ok, %{status: :succeeded, run_id: ^run_id}} =
               module.resume(definition, reference, opts)

      assert_received :trace_fixture_effect
      refute_received :trace_fixture_effect

      [first, leaf, second, resumed_leaf] = trace_runs()

      for root <- [first, second] do
        assert root.name == "invoke_workflow workflow"
        assert root.attrs["gen_ai.operation.name"] == "invoke_workflow"
        assert root.attrs["gen_ai.agent.name"] == "workflow"
      end

      assert leaf.attrs["gen_ai.operation.name"] == "invoke_agent"
      assert resumed_leaf.attrs["gen_ai.operation.name"] == "invoke_agent"
      assert pending["execution"]["pause_trace"] == span_ids(first)
      assert_link(second, first)
      assert leaf.parent_id == first.id
      assert resumed_leaf.parent_id == second.id
      assert Enum.all?([first, leaf, resumed_leaf], &(&1.links == []))
    end
  end

  test "program step spans carry the enclosing tool reference and declared effect", %{
    tracing: tracing
  } do
    lookup = Tool.new(name: "lookup", effect: :read, call: fn _, _ -> %{"id" => 7} end)
    update = Tool.new(name: "update", call: fn _, %{"id" => 7} -> "updated" end)

    program =
      call("run_tool_program", "program", %{
        "calls" => [
          %{"tool" => "lookup", "args" => %{"query" => @secret}},
          %{"tool" => "update", "args" => %{}, "bindings" => %{"id" => [0, "id"]}}
        ]
      })

    agent =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [program]}, "done"]},
        tools: [lookup, update],
        capabilities: [Tool.CodeMode.new(tools: ["lookup", "update"])],
        observability: tracing
      )

    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "go")
    spans = collect(6)
    tools = Map.new(kind(spans, :tool), &{&1.attrs["gen_ai.tool.name"], &1})
    parent = Map.fetch!(tools, "run_tool_program")
    ref = parent.attrs["exagent.call_ref"]
    assert is_binary(ref)
    refute Map.has_key?(parent.attrs, "exagent.tool.program_step")

    for {name, step, effect} <- [{"lookup", 1, "read"}, {"update", 2, "write"}] do
      assert %{parent_id: parent_id, attrs: attrs} = Map.fetch!(tools, name)
      assert parent_id == parent.id
      assert attrs["exagent.tool.program_call_ref"] == ref
      assert attrs["exagent.tool.program_step"] == step
      assert attrs["exagent.tool.effect"] == effect
      assert is_binary(attrs["exagent.call_ref"]) and attrs["exagent.call_ref"] != ref
    end

    refute inspect(spans) =~ @secret
  end

  test "native hierarchy spans parallel tools, a delegated run and explicit retry without duplicate accounting",
       %{tracing: tracing, tracer: tracer, global: global, resource: resource} do
    parent = self()
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    echo =
      Tool.new(
        name: "echo",
        parameters_json_schema: %{"type" => "object"},
        call: fn _ctx, _args ->
          number = Agent.get_and_update(calls, &{&1, &1 + 1})

          if number == 0 do
            send(parent, {:parallel, :tool, self()})

            receive do
              :continue -> :ok
            end

            raise ExAgent.ModelRetry, "correct the input"
          end

          "echoed"
        end
      )

    child =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn _, _ ->
              send(parent, {:parallel, :child, self()})

              receive do
                :continue -> :ok
              end

              response("child", 10, 2, %{cached_tokens: 4, reasoning_tokens: 1})
            end
          ]
        }
      )

    agent =
      ExAgent.new(
        observability: tracing,
        tools: [echo, ExAgent.Coordination.delegation_tool(child)],
        model: %TestModel{
          usage: %Usage{input_tokens: 1, output_tokens: 1},
          script: [
            ExAgent.Message.new_response(
              [call("echo", "echo-1"), call("delegate", "delegate-1", %{"prompt" => "subtask"})],
              finish_reason: :tool_calls,
              usage: %Usage{input_tokens: 1, output_tokens: 2}
            ),
            {:tool_calls, [call("echo", "echo-2")]},
            response("done", 20, 3, %{cached_tokens: 8})
          ]
        }
      )

    estimator_calls = :atomics.new(1, [])

    estimate = fn usage ->
      :atomics.add(estimator_calls, 1, 1)
      (usage.input_tokens + usage.output_tokens) / 100
    end

    {result, application_span} =
      in_app_span(tracer, fn _ ->
        context = OpenTelemetry.capture_context()

        task =
          Task.async(fn ->
            ExAgent.run(agent, @secret,
              trace_context: context,
              estimate_cost: estimate,
              deps: %{secret: @secret}
            )
          end)

        assert_receive {:parallel, :tool, tool}, 2000
        assert_receive {:parallel, :child, child}, 2000
        send(tool, :continue)
        send(child, :continue)
        Task.await(task)
      end)

    assert {:ok, %{output: "done", request_count: 4, tool_calls: 3} = result} = result
    # Only actual reports are priced; preflight no longer probes synthetic zero usage.
    assert :atomics.get(estimator_calls, 1) == 5
    assert Agent.get(calls, & &1) == 2
    spans = collect(11)
    assert length(Enum.uniq_by(spans, & &1.id)) == 11
    assert Enum.all?(spans, &(&1.trace_id == :otel_span.trace_id(application_span)))
    runs = kind(spans, :run)
    models = kind(spans, :model)
    tools = kind(spans, :tool)
    assert length(runs) == 2
    assert length(models) == 4
    assert length(tools) == 3
    assert length(kind(spans, :delegation)) == 1
    root = Enum.find(runs, &(&1.attrs["exagent.run_id"] == result.run_id))
    child = Enum.find(runs, &(&1.id != root.id))
    [delegation] = kind(spans, :delegation)
    delegate_tool = Enum.find(tools, &(&1.attrs["gen_ai.tool.name"] == "delegate"))
    assert root.parent_id == :otel_span.span_id(application_span)
    assert delegation.parent_id == delegate_tool.id
    assert child.parent_id == delegation.id
    assert child.attrs["exagent.parent_run_id"] == result.run_id
    assert Enum.all?(tools, &(&1.parent_id == root.id))
    assert Enum.all?(models, &(&1.parent_id in Enum.map(runs, fn run -> run.id end)))

    assert Enum.all?(runs ++ tools, fn span ->
             not Map.has_key?(span.attrs, "gen_ai.usage.input_tokens")
           end)

    assert Enum.sum(Enum.map(models, & &1.attrs["gen_ai.usage.input_tokens"])) ==
             result.usage.input_tokens

    assert_in_delta Enum.sum(Enum.map(models, & &1.attrs["exagent.cost.cents"])),
                    result.cost_cents,
                    0.00001

    assert Enum.any?(models, &(&1.attrs["gen_ai.usage.cache_read.input_tokens"] == 8))
    assert Enum.any?(tools, &(&1.attrs["exagent.status"] == "validation_error"))
    # Each generation ends before any subsequent tool can start.
    first =
      Enum.find(
        models,
        &(&1.attrs["exagent.run_id"] == result.run_id and &1.attrs["exagent.run_step"] == 1)
      )

    assert Enum.all?(tools, &(&1.start_time >= first.end_time))
    refute inspect(spans) =~ @secret
    assert :opentelemetry.get_tracer() == global
    assert :otel_tracer_provider.resource(@provider) == resource
  end

  for stream? <- [false, true] do
    @tag stream?: stream?
    test "Fallback observes each physical attempt and keeps its logical total (stream: #{stream?})",
         %{tracing: tracing, stream?: stream?} do
      handler = make_ref()

      :ok =
        :telemetry.attach(
          handler,
          [:exagent, :model, :attempt, :stop],
          &__MODULE__.capture_attempt/4,
          self()
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      failed_usage =
        Usage.normalized(%{
          input_tokens: 2,
          output_tokens: 1,
          input_includes_cached: false,
          cached_tokens: 3,
          cache_creation_tokens: 4
        })

      failure = %ExAgent.RequestError{
        provider: :anthropic,
        status: 429,
        reason: :rejected,
        partial_response: %Response{parts: [], usage: failed_usage}
      }

      primary = %NamedModel{
        provider: "anthropic",
        name: "primary",
        script: [TestModel.stream([], {:error, failure})]
      }

      answer = %{response("complete", 4, 3) | model_name: "effective-backup"}
      backup = %NamedModel{provider: "openai", name: "backup", script: [answer]}
      nested = Fallback.new(models: [primary], max_retries: 0)
      group = Fallback.new(models: [nested, backup], max_retries: 0)
      agent = ExAgent.new(model: group, observability: tracing)
      pricing = :atomics.new(1, [])

      assert {:ok, %{output: "complete", request_count: 1, usage: usage}} =
               ExAgent.run(agent, "request",
                 stream_text: stream?,
                 estimate_cost: fn _usage ->
                   :atomics.add(pricing, 1, 1)
                   0.25
                 end
               )

      assert {usage.input_tokens, usage.output_tokens} == {6, 4}
      assert :atomics.get(pricing, 1) == 1
      spans = collect(4)
      [run] = kind(spans, :run)
      [logical] = kind(spans, :model_request)
      [first, second] = Enum.sort_by(kind(spans, :model), & &1.start_time)

      assert logical.name == "exagent.model_request"
      assert logical.kind == :internal
      assert logical.parent_id == run.id
      assert logical.attrs["exagent.usage.input_tokens"] == 6
      assert logical.attrs["exagent.usage.output_tokens"] == 4
      assert logical.attrs["exagent.usage.quality"] == "mixed"
      refute Enum.any?(Map.keys(logical.attrs), &String.starts_with?(&1, "gen_ai."))

      assert first.name == "chat primary" and second.name == "chat backup"
      assert first.end_time <= second.start_time
      assert second.end_time <= logical.end_time

      for attempt <- [first, second] do
        assert attempt.kind == :client
        assert attempt.parent_id == logical.id and attempt.trace_id == run.trace_id
        assert attempt.attrs["gen_ai.operation.name"] == "chat"
        assert attempt.attrs["exagent.attempt.dispatched"] == true

        assert attempt.attrs["exagent.model_request_id"] ==
                 logical.attrs["exagent.model_request_id"]

        assert attempt.attrs["gen_ai.request.stream"] == if(stream?, do: true)
        refute Map.has_key?(attempt.attrs, "exagent.cost.cents")

        id = attempt.attrs["exagent.attempt.id"]
        assert is_binary(id)
        assert_received {:attempt, %{telemetry_span_context: ^id} = event}
        assert event.operation == attempt.attrs["gen_ai.operation.name"]
        assert event.model == attempt.attrs["gen_ai.request.model"]
        assert event.provider == attempt.attrs["gen_ai.provider.name"]
        assert event.conversation_compacted == nil
      end

      assert first.attrs["gen_ai.provider.name"] == "anthropic"
      assert first.attrs["gen_ai.request.model"] == "primary"
      assert first.attrs["gen_ai.usage.input_tokens"] == 9
      assert first.attrs["gen_ai.usage.output_tokens"] == 1
      assert first.attrs["exagent.usage.quality"] == "normalized"
      assert first.attrs["exagent.status"] == "failed"
      assert first.attrs["error.status"] == 429

      assert second.attrs["gen_ai.provider.name"] == "openai"
      assert second.attrs["gen_ai.request.model"] == "backup"
      assert second.attrs["gen_ai.response.model"] == "effective-backup"
      assert second.attrs["gen_ai.usage.output_tokens"] == 3
      assert second.attrs["exagent.usage.quality"] == "reported"
      assert second.attrs["exagent.usage.reported_input_tokens"] == 4
      assert second.attrs["exagent.status"] == "succeeded"
      refute Map.has_key?(second.attrs, "gen_ai.usage.cache_read.input_tokens")
      assert OpenTelemetry.current_model_span() == nil
    end

    @tag stream?: stream?
    test "Fallback marks the leaf span when input redaction exhausts its deadline (stream: #{stream?})",
         %{tracing: tracing, stream?: stream?} do
      owner = self()
      handler = make_ref()

      :ok =
        :telemetry.attach_many(
          handler,
          [[:exagent, :model, :attempt, :start], [:exagent, :model, :attempt, :stop]],
          fn _, _, _, _ -> send(owner, :attempt_telemetry) end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      leaf = %TestModel{
        script: [
          fn _, _ ->
            send(owner, :adapter_invoked)
            "unexpected reply"
          end
        ]
      }

      deadline = System.monotonic_time(:millisecond) + 750

      redact = fn field, _ ->
        if field == :input_messages and OpenTelemetry.current_model_span() do
          send(owner, :redacting_leaf)
          Process.sleep(max(0, deadline - System.monotonic_time(:millisecond)) + 1)
        end

        :drop
      end

      tracing = %{tracing | content: true, redact: redact}
      agent = ExAgent.new(model: Fallback.new(models: [leaf]), observability: tracing)

      assert {:error, %RunError{reason: :deadline_exceeded}} =
               ExAgent.run(agent, "request", stream_text: stream?, deadline: deadline)

      assert_received :redacting_leaf
      refute_received :adapter_invoked
      refute_received :attempt_telemetry
      spans = collect(3)
      [logical] = kind(spans, :model_request)
      [leaf_span] = kind(spans, :model)
      assert leaf_span.parent_id == logical.id
      assert leaf_span.name == "chat test"
      assert leaf_span.attrs["exagent.attempt.dispatched"] == false
      refute Enum.any?(Map.keys(leaf_span.attrs), &String.starts_with?(&1, "gen_ai.usage."))
    end
  end

  def capture_attempt(_event, _measurements, metadata, owner),
    do: send(owner, {:attempt, metadata})

  test "quota refusal creates no model attempt span and unknown usage has no counts",
       %{tracing: tracing} do
    limiter =
      start_supervised!(
        {ExAgent.RateLimiter, name: __MODULE__.Quota, limits: %{{"test", "primary"} => [tpm: 1]}}
      )

    primary = %NamedModel{name: "primary", script: ["should not dispatch"]}
    failure = %ExAgent.RequestError{provider: :test, status: 503, reason: :busy}

    backup = %NamedModel{
      name: "backup",
      script: [TestModel.stream([], {:error, failure})]
    }

    group =
      Fallback.new(models: [primary, backup], max_retries: 0, fallback_on_quota_denial: true)

    agent = ExAgent.new(model: group, observability: tracing, rate_limiter: limiter)

    assert {:error,
            %RunError{reason: {:model_request_failed, %ExAgent.RequestError{status: 503}}}} =
             ExAgent.run(agent, "request")

    spans = collect(3)
    [attempt] = kind(spans, :model)
    assert attempt.name == "chat backup"
    assert attempt.attrs["exagent.usage.quality"] == "unknown"
    assert attempt.attrs["exagent.usage.output_availability"] == "unavailable"
    refute Enum.any?(Map.keys(attempt.attrs), &String.starts_with?(&1, "gen_ai.usage."))
    refute_receive {:otel_batch, _, _}, 0
  end

  test "an unfinished committed stream closes its attempt and preserves partial usage",
       %{tracing: tracing} do
    backup = %NamedModel{name: "backup", script: ["should not dispatch"]}
    group = Fallback.new(models: [%UnfinishedStream{owner: self()}, backup])
    agent = ExAgent.new(model: group, observability: tracing)

    assert {:error,
            %RunError{reason: {:model_request_failed, %ExAgent.RequestError{reason: reason}}}} =
             ExAgent.run(agent, "stream", stream_text: true)

    assert reason == :incomplete_stream
    [attempt] = kind(collect(3), :model)
    assert attempt.name == "chat unfinished"
    assert attempt.attrs["exagent.status"] == "failed"
    assert attempt.attrs["exagent.usage.status"] == "partial"
    assert attempt.attrs["exagent.usage.output_availability"] == "partial"
    assert attempt.attrs["gen_ai.usage.output_tokens"] == 1
    assert_received {:provider_close, id}
    assert attempt.id == id
    refute_received {:provider_close, _}
  end

  for fallback? <- [true, false] do
    @tag fallback?: fallback?
    @tag :tmp_dir
    test "fixture replay emits one logical request with no client span (fallback: #{fallback?})",
         %{tmp_dir: dir, tracing: tracing, fallback?: fallback?} do
      assert_replay_trace(dir, tracing, fallback?)
    end
  end

  defp assert_replay_trace(dir, tracing, fallback?) do
    path = Path.join(dir, "fixture.json")
    leaf = %TestModel{script: ["recorded"], usage: %Usage{input_tokens: 1, output_tokens: 1}}
    model = if fallback?, do: Fallback.new(models: [leaf]), else: leaf

    agent = ExAgent.new(model: model)
    assert {:ok, record} = ExAgent.Fixture.open(path, mode: :record)
    assert {:ok, %{output: "recorded"}} = ExAgent.run(agent, "fixture", fixture: record)
    assert {:ok, _} = ExAgent.Fixture.close(record)

    assert {:ok, replay} = ExAgent.Fixture.open(path, mode: :replay)

    assert {:ok, %{output: "recorded", request_count: 1}} =
             ExAgent.run(agent, "fixture", fixture: replay, observability: tracing)

    assert {:ok, %{hits: 1}} = ExAgent.Fixture.close(replay)
    spans = collect(2)
    [run] = kind(spans, :run)
    [logical] = kind(spans, :model_request)
    assert logical.parent_id == run.id
    assert logical.attrs["exagent.fixture.mode"] == "replay"
    assert logical.attrs["exagent.usage.output_tokens"] == 1
    assert kind(spans, :model) == []
  end

  test "lazy enumeration captures its caller, halting closes one model and one run", %{
    tracing: tracing,
    tracer: tracer
  } do
    agent = ExAgent.new(model: %TestModel{label: "one two three"}, observability: tracing)
    stream = ExAgent.run_stream(agent, @secret)
    refute_receive {:otel_batch, _, _}, 30
    first_delta = Stream.drop_while(stream, &(not match?({:text_delta, _}, &1)))
    {events, app} = in_app_span(tracer, fn _ -> Enum.take(first_delta, 1) end)
    assert [{:text_delta, %{text: "one "}}] = events
    spans = collect(3)
    [run] = kind(spans, :run)
    [model] = kind(spans, :model)
    assert run.parent_id == :otel_span.span_id(app)
    assert model.parent_id == run.id
    assert run.attrs["exagent.status"] == "cancelled"
    assert model.attrs["exagent.status"] == "cancelled"
    refute_receive {:otel_batch, _, _}, 30
  end

  test "normal stream and errors have one terminal and safe diagnostics", %{tracing: tracing} do
    success =
      ExAgent.run_stream(ExAgent.new(model: %TestModel{}, observability: tracing), @secret)
      |> Enum.to_list()

    assert Enum.count(success, &match?({:result, _}, &1)) == 1
    assert Enum.count(success, &match?({:error, _}, &1)) == 0
    assert length(collect(2)) == 2
    agent = ExAgent.new(model: %FailingModel{secret: @secret}, observability: tracing)
    assert {:error, %RunError{}} = ExAgent.run(agent, @secret)
    spans = collect(2)
    assert Enum.all?(spans, &(&1.attrs["exagent.status"] == "failed"))
    assert Enum.all?(spans, &(&1.attrs["error.status"] == 503))
    assert Enum.all?(spans, &(&1.attrs["error.type"] == "request_error"))
    refute inspect(spans) =~ @secret
  end

  test "provider cancellation and a missing finish both fail the model span", %{tracing: tracing} do
    for finish <- [:cancelled, nil], stream? <- [false, true] do
      response = %Response{
        parts: [%Part.Text{content: @secret}],
        finish_reason: finish,
        usage: %Usage{input_tokens: 7, output_tokens: nil}
      }

      agent = ExAgent.new(model: %TestModel{script: [response]}, observability: tracing)

      assert {:error, %RunError{reason: {:incomplete_response, ^finish}}} =
               ExAgent.run(agent, @secret, stream_text: stream?)

      spans = collect(2)
      [model] = kind(spans, :model)
      assert model.attrs["exagent.status"] == "failed"
      assert model.attrs["error.type"] == "incomplete_response"
      assert model.attrs["exagent.usage.reported_input_tokens"] == 7
      refute Map.has_key?(model.attrs, "gen_ai.usage.output_tokens")
      refute inspect(spans) =~ @secret
    end
  end

  test "failed compaction reports its span outcome and zero estimated savings", %{
    tracing: tracing
  } do
    summary =
      ExAgent.Compaction.capability(ExAgent.Compaction.Summary,
        threshold_tokens: 0,
        keep_recent: 0,
        summarize: fn _ -> {:error, :invalid_summary} end
      )

    agent = ExAgent.new(model: %TestModel{}, observability: tracing, capabilities: [summary])

    history = [
      ExAgent.Message.new_request([%Part.User{content: "old turn"}]),
      ExAgent.Message.new_response([%Part.Text{content: "old response"}])
    ]

    assert {:ok, _} = ExAgent.run(agent, "active", message_history: history)
    spans = collect(3)
    [compaction] = kind(spans, :compaction)
    [model] = kind(spans, :model)
    refute Map.has_key?(model.attrs, "gen_ai.conversation.compacted")
    assert compaction.attrs["exagent.compaction.estimated_tokens_saved"] == 0
    assert compaction.attrs["exagent.status"] == "failed"
    assert compaction.attrs["error.type"] == "invalid_summary"
  end

  test "configuration defaults omit content; opt-in redacts before attributes and fails closed",
       %{tracer: tracer} do
    for redactor <- [
          fn _, value -> {:ok, scrub(value)} end,
          fn _, _ -> raise @secret end,
          fn _, value -> {:ok, scrub(value, String.duplicate("x", 128))} end,
          fn _, value -> {:ok, scrub(value, <<255>>)} end
        ] do
      config =
        OpenTelemetry.new(tracer: tracer, content: true, redact: redactor, max_content_bytes: 96)

      agent = ExAgent.new(model: %TestModel{label: @secret}, observability: config)
      assert {:ok, %{output: @secret}} = ExAgent.run(agent, @secret)
      spans = collect(2)
      refute inspect(spans) =~ @secret

      assert Enum.all?(spans, fn span ->
               Enum.all?(span.attrs, fn {key, value} ->
                 key not in @content_keys or (byte_size(value) <= 96 and String.valid?(value))
               end)
             end)
    end

    assert_raise ArgumentError, fn -> OpenTelemetry.new(content: true) end

    config =
      OpenTelemetry.new(
        tracer: tracer,
        content: true,
        max_content_input_bytes: 8,
        redact: fn _, _ ->
          send(self(), :redactor_called)
          {:ok, "safe"}
        end
      )

    assert {:ok, _} =
             ExAgent.run(
               ExAgent.new(model: %TestModel{label: @secret}, observability: config),
               @secret
             )

    spans = collect(2)
    refute_receive :redactor_called

    assert Enum.all?(spans, fn span ->
             Enum.all?(Map.keys(span.attrs), &(&1 not in @content_keys))
           end)
  end

  test "context and logger are restored on success, throw and failure, with no baggage export", %{
    tracing: tracing,
    tracer: tracer
  } do
    Logger.metadata(tenant: "original")
    logger = :logger.get_process_metadata()
    empty = :otel_ctx.get_current()

    for exit_kind <- [:ok, :throw, :error] do
      parent = :otel_tracer.start_span(%{}, tracer, "application", %{})

      native =
        :otel_tracer.set_current_span(%{}, parent)
        |> :otel_ctx.set_value(:baggage, %{"secret" => @secret})

      context = %OpenTelemetry.Context{native: native, config: tracing}

      try do
        OpenTelemetry.with_context(context, fn ->
          assert {:ok, _} = ExAgent.run(ExAgent.new(model: %TestModel{}), @secret)

          case exit_kind do
            :ok -> :ok
            :throw -> throw(:test_throw)
            :error -> raise @secret
          end
        end)
      catch
        :throw, :test_throw -> :ok
        :error, %RuntimeError{message: @secret} -> :ok
      end

      :otel_span.end_span(parent)
      assert :otel_ctx.get_current() == empty
      assert :logger.get_process_metadata() == logger
      refute inspect(collect(3)) =~ @secret
    end
  end

  test "Server queues retain each admitting caller and checkpoint is inside the unique run", %{
    tracing: tracing,
    tracer: tracer
  } do
    parent = self()

    model = %TestModel{
      script: [
        fn _, _ ->
          send(parent, {:working, self()})

          receive do
            :continue -> :ok
          end

          "first"
        end,
        "second"
      ]
    }

    id = "otel_queue_#{System.unique_integer([:positive])}"

    server =
      start_supervised!(
        {Server,
         agent_id: id, agent: ExAgent.new(model: model), observability: tracing, store: :ets}
      )

    {_, app_a} = in_app_span(tracer, fn _ -> Server.send_message(server, "first") end)
    assert_receive {:working, worker}, 2000

    {{:ok, %{request_id: queued}}, app_b} =
      in_app_span(tracer, fn _ -> Server.send_message(server, "second") end)

    send(worker, :continue)
    spans = collect(8)
    runs = kind(spans, :run)
    assert length(runs) == 2
    first = Enum.find(runs, &(&1.attrs["exagent.request_id"] != queued))
    second = Enum.find(runs, &(&1.attrs["exagent.request_id"] == queued))
    assert first.parent_id == :otel_span.span_id(app_a)
    assert second.parent_id == :otel_span.span_id(app_b)

    for checkpoint <- kind(spans, :checkpoint) do
      run = Enum.find(runs, &(&1.id == checkpoint.parent_id))
      assert run
      assert checkpoint.end_time <= run.end_time
    end

    assert read_ok!(Server.health(server)).status == :idle
    assert clean_process_context?(server)
    assert {:ok, snapshot} = ExAgent.Store.load_agent_snapshot(ExAgent.Store.normalize(:ets), id)
    refute inspect(snapshot) =~ "OpenTelemetry"
    # Restore produces a new execution/trace, never a stale persisted span.
    stop_supervised({:exagent_server, id})

    restored =
      start_supervised!(
        {Server,
         agent_id: id,
         agent: ExAgent.new(model: %TestModel{}),
         observability: tracing,
         store: :ets}
      )

    assert {:ok, _} = Server.chat(restored, "restored")
    [run] = collect(3) |> kind(:run)
    assert run.parent_id in [0, :undefined]
  end

  test "restoring OTel Logger keys preserves application metadata changes", %{tracer: tracer} do
    Logger.metadata(tenant: "before", otel_trace_id: "old-trace")

    {_, _} =
      in_app_span(tracer, fn _ ->
        Logger.metadata(tenant: "after", application_key: "new")
      end)

    metadata = Logger.metadata()
    assert metadata[:tenant] == "after"
    assert metadata[:application_key] == "new"
    assert metadata[:otel_trace_id] == "old-trace"
    refute Keyword.has_key?(metadata, :otel_span_id)
    assert length(collect(1)) == 1
  end

  test "tool exceptions and timeouts close spans without replay or raw error attributes", %{
    tracing: tracing
  } do
    for {name, callback} <- [
          {"failure", fn _, _ -> {:error, @secret} end},
          {"timeout", fn _, _ -> Process.sleep(:infinity) end}
        ] do
      tool = Tool.new(name: name, parameters_json_schema: %{"type" => "object"}, call: callback)

      agent =
        ExAgent.new(
          model: %TestModel{script: [{:tool_calls, [call(name, name <> "-1")]}]},
          tools: [tool],
          observability: tracing,
          tool_timeout: 20
        )

      assert {:error, %RunError{partial: partial}} = ExAgent.run(agent, @secret)
      assert partial.request_count == 1
      spans = collect(3)
      [run] = kind(spans, :run)
      [tool] = kind(spans, :tool)
      assert run.attrs["exagent.status"] == "failed"
      assert tool.attrs["exagent.status"] in ["failed", "cancelled"]
      refute inspect(spans) =~ @secret
    end
  end

  test "checkpoint failure and retry-save are observable without replay or raw errors", %{
    tracing: tracing,
    tracer: tracer
  } do
    parent = self()
    {:ok, store} = Agent.start_link(fn -> {0, parent} end)

    model = %TestModel{
      script: [
        fn _, _ ->
          send(parent, :checkpoint_model_called)
          "checkpointed result"
        end
      ]
    }

    server =
      start_supervised!(
        {Server,
         agent: ExAgent.new(model: model), observability: tracing, store: {FlakyStore, store}}
      )

    assert {:error, %ExAgent.CheckpointError{revision: 1, result: {:ok, result}}} =
             Server.chat(server, "hello")

    assert result.output == "checkpointed result"
    assert_receive :checkpoint_model_called, 2000
    assert_receive {:saved, first}, 2000
    spans = collect(3)
    [checkpoint] = kind(spans, :checkpoint)
    [run] = kind(spans, :run)
    assert checkpoint.attrs["exagent.status"] == "failed"
    assert run.attrs["exagent.status"] == "failed"
    refute inspect(spans) =~ @secret
    {:ok, app} = in_app_span(tracer, fn _ -> Server.checkpoint(server) end)
    assert_receive {:saved, second}, 2000
    # Each save attempt gets a fresh saved_at; the logical revision and every
    # persisted data field must be identical, and retry must not replay the model.
    assert first.revision == 1
    assert Map.delete(first, :saved_at) == Map.delete(second, :saved_at)
    assert %DateTime{} = first.saved_at
    assert %DateTime{} = second.saved_at
    assert Server.history(server) == {:ok, result.messages}
    assert Server.usage(server) == {:ok, result.usage}
    refute_receive :checkpoint_model_called
    spans = collect(2)
    [retry] = kind(spans, :checkpoint)
    assert retry.parent_id == :otel_span.span_id(app)
    assert retry.attrs["exagent.checkpoint.retry"]
    assert kind(spans, :model) == []
    assert clean_process_context?(server)
  end

  test "Server abort and killed one-shot owner close active native spans", %{tracing: tracing} do
    parent = self()

    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            fn _, _ ->
              send(parent, {:blocked, self()})

              receive do
                :never -> "done"
              end
            end
          ]
        },
        observability: tracing
      )

    server = start_supervised!({Server, agent: agent})
    assert {:ok, _} = Server.send_message(server, @secret)
    assert_receive {:blocked, _}, 2000
    assert :ok = Server.abort(server)
    spans = collect(2)
    assert Enum.all?(spans, &(&1.attrs["exagent.status"] == "cancelled"))
    {pid, monitor} = spawn_monitor(fn -> ExAgent.run(agent, @secret) end)
    assert_receive {:blocked, ^pid}, 2000
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, _, _, :killed}, 2000
    spans = collect(2)
    assert Enum.all?(spans, &(&1.attrs["exagent.status"] == "cancelled"))
    refute_receive {:otel_batch, _, _}, 30
  end

  @tag :c6_review
  test "abort during first request projects incomplete usage without a known total cost", %{
    tracing: tracing
  } do
    assert_synthetic_terminal(tracing, 0, :abort)
  end

  @tag :c6_review
  test "worker crash during first request projects incomplete usage without a known total cost",
       %{tracing: tracing} do
    assert_synthetic_terminal(tracing, 0, :crash)
  end

  @tag :c6_review
  test "abort during later request retains the confirmed subtotal without asserting a total", %{
    tracing: tracing
  } do
    assert_synthetic_terminal(tracing, 1, :abort)
  end

  @tag :c6_review
  test "worker crash during later request retains the confirmed subtotal without asserting a total",
       %{tracing: tracing} do
    assert_synthetic_terminal(tracing, 1, :crash)
  end

  @tag :c6_review
  test "a normal core failure preserves its confirmed usage and known cost projection", %{
    tracing: tracing
  } do
    tool =
      Tool.new(
        name: "fail",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ -> {:error, :expected_failure} end
      )

    response = %Response{
      finish_reason: :tool_calls,
      parts: [call("fail", "fail-1")],
      usage: %Usage{input_tokens: 10, output_tokens: 2}
    }

    server =
      start_supervised!(
        {Server,
         agent:
           ExAgent.new(
             model: %TestModel{script: [response]},
             tools: [tool],
             observability: tracing
           )}
      )

    assert {:error, %RunError{partial: partial}} =
             Server.chat(server, "request",
               estimate_cost: fn usage -> (usage.input_tokens + usage.output_tokens) / 100 end
             )

    [run] = collect(3) |> kind(:run)
    assert partial.usage_status == :complete
    assert run.attrs["exagent.usage.status"] == "complete"
    assert run.attrs["exagent.cost.status"] == "known"
    assert_in_delta run.attrs["exagent.cost.cents"], 0.12, 0.00001
    refute Map.has_key?(run.attrs, "exagent.cost.known_subtotal_cents")
    refute Map.has_key?(run.attrs, "exagent.usage.source")
  end

  test "normalized cache semantics and estimated cents are qualified without duplicate generation or metadata",
       %{tracing: tracing} do
    for {input, includes_cache} <- [{100, true}, {60, false}] do
      usage =
        Usage.normalized(%{
          input_tokens: input,
          output_tokens: 20,
          cached_tokens: 40,
          cache_creation_tokens: 0,
          reasoning_tokens: 5,
          input_includes_cached: includes_cache,
          add_reasoning_to_cost: false,
          total_cost: 0.001,
          cost: %{total: 42},
          secret: @secret
        })

      response = %Response{
        finish_reason: :stop,
        parts: [%Part.Text{content: "done"}],
        usage: usage
      }

      assert {:ok, result} =
               ExAgent.run(
                 ExAgent.new(model: %TestModel{script: [response]}, observability: tracing),
                 "go"
               )

      spans = collect(2)
      [model] = kind(spans, :model)
      [run] = kind(spans, :run)
      assert model.attrs["gen_ai.usage.input_tokens"] == 100
      assert model.attrs["gen_ai.usage.output_tokens"] == 20
      assert model.attrs["gen_ai.usage.cache_read.input_tokens"] == 40
      assert model.attrs["gen_ai.usage.reasoning.output_tokens"] == 5
      assert model.attrs["exagent.usage.quality"] == "normalized"
      assert model.attrs["exagent.usage.provider_presence"] == "unknown"
      assert model.attrs["exagent.cost.quality"] == "estimated"
      assert model.attrs["exagent.cost.cents"] == 0.1
      assert result.cost_cents == 0.1
      refute Map.has_key?(model.attrs, "exagent.usage.reported_input_tokens")
      refute Map.has_key?(run.attrs, "gen_ai.usage.input_tokens")
      refute inspect(spans) =~ @secret
    end
  end

  @tag :c6_review
  test "empty context clears owned Logger keys inside attachment and restores enclosing span", %{
    tracer: tracer
  } do
    empty = OpenTelemetry.capture_context()
    Logger.metadata(tenant: "before")

    {_, _} =
      in_app_span(tracer, fn _ ->
        keys = [:otel_span_id, :otel_trace_id, :otel_trace_flags]
        prior_ids = Logger.metadata() |> Keyword.take(keys) |> Map.new()
        assert map_size(prior_ids) == 3
        prior_span = :otel_tracer.current_span_ctx()

        OpenTelemetry.with_context(empty, fn ->
          assert :otel_tracer.current_span_ctx() == :undefined
          for key <- keys, do: refute(Keyword.has_key?(Logger.metadata(), key))
          assert Logger.metadata()[:tenant] == "before"
          Logger.metadata(tenant: "inside", app_key: "new")
        end)

        assert :otel_tracer.current_span_ctx() == prior_span
        assert Logger.metadata() |> Keyword.take(keys) |> Map.new() == prior_ids
        assert Logger.metadata()[:tenant] == "inside"
        assert Logger.metadata()[:app_key] == "new"
      end)

    assert Logger.metadata()[:tenant] == "inside"
    refute Keyword.has_key?(Logger.metadata(), :otel_span_id)
    assert length(collect(1)) == 1
  end

  @tag :c6_review
  test "oversized integers, including nested values, never reach the content redactor", %{
    tracer: tracer
  } do
    parent = self()

    tracing =
      OpenTelemetry.new(
        tracer: tracer,
        content: true,
        max_content_input_bytes: 64,
        redact: fn field, _value ->
          send(parent, {:content_redactor_called, field})
          {:ok, "safe"}
        end
      )

    huge = Integer.pow(10, 1000)

    for value <- [huge, -huge, %{"n" => huge}] do
      OpenTelemetry.around(tracing, :tool, %{}, nil, fn operation ->
        OpenTelemetry.content(operation, :tool_arguments, value)
      end)

      refute_receive {:content_redactor_called, :tool_arguments}
      [span] = collect(1)
      refute Map.has_key?(span.attrs, "exagent.content.tool_arguments")
    end

    for value <- [42, -42, 1.25, %{"n" => 42}] do
      OpenTelemetry.around(tracing, :tool, %{}, nil, fn operation ->
        OpenTelemetry.content(operation, :tool_arguments, value)
      end)

      assert_receive {:content_redactor_called, :tool_arguments}
      [span] = collect(1)
      assert span.attrs["exagent.content.tool_arguments"] == ~s("safe")
    end
  end

  test "compaction and Session transitions produce operation spans with restored context", %{
    tracing: tracing,
    tracer: tracer
  } do
    compaction = %ExAgent.Compaction.Capability{
      compactor: ExAgent.Compaction.Summary,
      opts: [threshold_tokens: 0, keep_recent: 0, summarize: fn _ -> "short summary" end]
    }

    history = [
      %ExAgent.Message.Request{parts: [%Part.User{content: "old"}]},
      response("old response", 1, 1)
    ]

    agent = ExAgent.new(model: %TestModel{}, observability: tracing, capabilities: [compaction])
    assert {:ok, result} = ExAgent.run(agent, "active", message_history: history)
    assert Enum.take(result.messages, 2) == history
    spans = collect(3)
    [compaction] = kind(spans, :compaction)
    [run] = kind(spans, :run)
    assert compaction.parent_id == run.id
    assert compaction.attrs["exagent.compaction.changed"]
    assert [model] = kind(spans, :model)
    assert model.attrs["gen_ai.conversation.compacted"] == true

    session =
      start_supervised!(
        {Session,
         session_id: "otel_session_#{System.unique_integer([:positive])}",
         observability: tracing,
         store: :ets}
      )

    {_, app} = in_app_span(tracer, fn _ -> Session.join(session, id: "human", kind: :human) end)
    spans = collect(2)
    [checkpoint] = kind(spans, :checkpoint)
    assert checkpoint.parent_id == :otel_span.span_id(app)
    assert checkpoint.attrs["exagent.checkpoint.operation"] == "session"
    assert clean_process_context?(session)
  end

  test "Memory and Plan export operation metadata for the work actually performed", %{
    tracing: tracing
  } do
    scope = Run.new_id("private_memory")
    on_exit(fn -> ExAgent.Memory.clear(:ets, scope) end)

    capabilities = [
      ExAgent.Memory.capability(:ets, scope: scope, preload: true),
      ExAgent.Plan.capability()
    ]

    script = [
      {:tool_calls,
       [
         call("memory", "create", %{
           "command" => "create",
           "path" => "/memories/private.md",
           "file_text" => @secret
         })
       ]},
      {:tool_calls,
       [call("memory", "view", %{"command" => "view", "path" => "/memories/private.md"})]},
      {:tool_calls,
       [
         call("write_todos", "plan", %{
           "items" => [%{"id" => "item", "content" => @secret, "status" => "pending"}]
         })
       ]},
      "done"
    ]

    agent =
      ExAgent.new(
        name: "notes",
        model: %TestModel{script: script},
        observability: tracing,
        capabilities: capabilities
      )

    assert {:ok, %{output: "done"}} = ExAgent.run(agent, "start")
    spans = collect(12)

    [preload, view] =
      Enum.filter(spans, &(&1.name == "search_memory")) |> Enum.sort_by(& &1.start_time)

    assert preload.attrs["gen_ai.memory.record.count"] == 0
    assert view.attrs["gen_ai.memory.record.count"] == 1
    assert [write] = Enum.filter(spans, &(&1.name == "upsert_memory"))
    assert write.attrs["gen_ai.memory.record.count"] == 1
    assert write.kind == :client
    assert [plan] = kind(spans, :plan)
    assert plan.name == "plan notes" and plan.kind == :internal
    assert plan.attrs["gen_ai.operation.name"] == "plan"
    assert Enum.any?(kind(spans, :tool), &(&1.id == plan.parent_id))
    refute inspect(spans) =~ @secret
    refute inspect(spans) =~ scope
    refute inspect(spans) =~ "private.md"
  end

  test "qualified exclusive cache and inclusive cache map without changing normalized usage",
       %{tracing: tracing} do
    for {model, usage, expected} <- [
          {%TestModel{},
           qualified_semantics(
             %Usage{
               input_tokens: 20,
               output_tokens: 10,
               details: %{cache_read_input_tokens: 60, cache_creation_input_tokens: 20}
             },
             "exclusive_cache"
           ), 100},
          {%TestModel{},
           qualified_semantics(
             %Usage{input_tokens: 100, output_tokens: 10, details: %{cached_tokens: 60}},
             "inclusive"
           ), 100},
          {%FailingModel{}, %Usage{input_tokens: 100, output_tokens: 10}, nil}
        ] do
      OpenTelemetry.around(tracing, :model, %{}, nil, fn operation ->
        OpenTelemetry.model_result(
          operation,
          {:ok, %{usage: usage, usage_status: :complete, cost_cents: 0.3, cost_status: :known}},
          model
        )
      end)

      [span] = collect(1)
      assert span.attrs["gen_ai.usage.input_tokens"] == expected

      key =
        if usage.accounting,
          do: "exagent.usage.normalized_input_tokens",
          else: "exagent.usage.reported_input_tokens"

      assert span.attrs[key] == usage.input_tokens
      assert span.attrs["exagent.cost.cents"] == 0.3
    end
  end

  test "model spans use the ledger's counter aliases, semantics and coverage", %{tracing: tracing} do
    usage =
      Usage.qualify(%Usage{
        input_tokens: 70,
        output_tokens: 3,
        details: %{cached_input: 20, cache_creation_tokens: 10, reasoning: 2}
      })
      |> put_in([Access.key(:accounting), "input_semantics"], "exclusive_cache")

    for {coverage, expected} <- [{"available", 100}, {"unavailable", nil}] do
      report = put_in(usage.accounting["availability"]["cache_write"], coverage)

      OpenTelemetry.around(tracing, :model, %{}, nil, fn operation ->
        OpenTelemetry.model_result(
          operation,
          {:ok,
           %{usage: report, usage_status: :complete, cost_cents: nil, cost_status: :unknown}},
          %TestModel{}
        )
      end)

      [span] = collect(1)
      assert span.attrs["gen_ai.usage.input_tokens"] == expected
      assert span.attrs["exagent.usage.reported_input_tokens"] == 70
      assert span.attrs["gen_ai.usage.reasoning.output_tokens"] == 2
      assert span.attrs["gen_ai.usage.cache_read.input_tokens"] == 20
      assert span.attrs["gen_ai.usage.cache_write.input_tokens"] == if(expected, do: 10)
    end
  end

  defp qualified_semantics(usage, semantics) do
    usage = Usage.qualify(usage)

    %{
      usage
      | accounting:
          Map.merge(usage.accounting, %{
            "source" => "req_llm",
            "quality" => "normalized",
            "input_semantics" => semantics
          })
    }
  end

  test "disabled instrumentation does not replace tracer or create spans", %{
    tracing: tracing,
    global: global
  } do
    agent = ExAgent.new(model: %TestModel{}, observability: tracing)
    assert {:ok, _} = ExAgent.run(agent, @secret, observability: false)
    refute_receive {:otel_batch, _, _}, 30
    assert :opentelemetry.get_tracer() == global
  end

  test "structured output validation spans end before the correcting model request", %{
    tracing: tracing
  } do
    agent =
      ExAgent.new(
        model: %TestModel{
          script: [
            {:tool_calls, [call("final_result", "out", %{})]},
            {:tool_calls, [call("final_result", "out", %{"answer" => "done"})]}
          ]
        },
        output: Output,
        observability: tracing
      )

    assert {:ok, %{output: %Output{answer: "done"}, request_count: 2, run_id: run_id}} =
             ExAgent.run(agent, "answer")

    spans = collect(5)
    [run] = kind(spans, :run)
    tools = kind(spans, :tool)
    assert length(tools) == 2
    assert Enum.all?(tools, &(&1.parent_id == run.id))

    [first_request, second_request] =
      Enum.sort_by(kind(spans, :model), & &1.attrs["exagent.run_step"])

    [first, second] = Enum.sort_by(tools, & &1.start_time)

    for {tool, request} <- [{first, first_request}, {second, second_request}] do
      request_id = request.attrs["exagent.model_request_id"]
      reference = ExAgent.Tool.Identity.call_ref(run_id, request_id, "out")
      assert tool.attrs["exagent.call_ref"] == reference
      refute Map.has_key?(tool.attrs, "gen_ai.tool.call.id")
    end

    refute first.attrs["exagent.call_ref"] == second.attrs["exagent.call_ref"]
    assert first.attrs["exagent.status"] == "failed"
    assert first.end_time <= second_request.start_time
    assert second_request.parent_id == run.id
  end

  test "public Flow plugin keeps router and concurrent delegated branches under one native trace",
       c do
    {result, app} =
      in_app_span(c.tracer, fn _ ->
        ExAgent.Examples.FlowPipeline.execute(c.tracing, OpenTelemetry.capture_context())
      end)

    assert result.request_count == 7 and result.tool_calls == 3 and result.effects_count == 2
    spans = collect(18)
    assert Enum.all?(spans, &(&1.trace_id == :otel_span.trace_id(app)))
    runs = kind(spans, :run)
    assert length(runs) == 6
    by_run = Map.new(runs, &{&1.attrs["exagent.run_id"], &1})
    [router, parallel] = [result.router.run_id, result.parallel.run_id]
    assert by_run[router].parent_id == :otel_span.span_id(app)
    assert by_run[parallel].parent_id == :otel_span.span_id(app)

    for root <- [router, parallel],
        step <- if(root == router, do: result.router.steps, else: result.parallel.steps),
        step.run_id != nil do
      assert by_run[step.run_id].parent_id == by_run[root].id
    end

    for root <- [router, parallel] do
      workflow = by_run[root]
      assert workflow.kind == :internal
      assert "invoke_workflow " <> _ = workflow.name
      assert workflow.attrs["gen_ai.operation.name"] == "invoke_workflow"
      assert workflow.name == "invoke_workflow " <> workflow.attrs["gen_ai.agent.name"]
      refute Map.has_key?(workflow.attrs, "gen_ai.workflow.name")
    end

    assert length(kind(spans, :model)) == 7 and length(kind(spans, :tool)) == 3
    [delegation] = kind(spans, :delegation)
    delegated = Enum.find(runs, &(&1.parent_id == delegation.id))
    assert delegated && delegated.attrs["exagent.parent_run_id"] != nil
    refute_receive {:otel_batch, _, _}, 50
  end

  defp in_app_span(tracer, fun) do
    span = :otel_tracer.start_span(%{}, tracer, "application", %{})
    context = %OpenTelemetry.Context{native: :otel_tracer.set_current_span(%{}, span)}

    try do
      {OpenTelemetry.with_context(context, fn -> fun.(span) end), span}
    after
      :otel_span.end_span(span)
    end
  end

  defp trace_config do
    start_supervised!({Store.ETS, name: __MODULE__})
    TraceFixture.config(Store.scoped({Store.ETS, __MODULE__}, "trace-pause"))
  end

  defp assert_linked_resume(c, tracer, fallback? \\ false) do
    {agent, tool} = TraceFixture.agent(self())

    {agent, c} =
      if fallback? do
        codec = %{
          dump: fn %{models: [model]} -> {:ok, %{"index" => model.index}} end,
          load: fn %{models: [model]} = group, %{"index" => index} ->
            {:ok, %{group | models: [%{model | index: index}]}}
          end
        }

        {%{agent | model: Fallback.new(models: [agent.model])}, %{c | model_codec: codec}}
      else
        {agent, c}
      end

    tracing = OpenTelemetry.new(tracer: tracer, link_continuations: true)
    opts = [continuation: c, observability: tracing, permissions: TraceFixture.ask()]

    {{:ok, %{status: :paused} = paused}, first_parent} =
      in_app_span(tracer, fn _ -> ExAgent.run(agent, "review request", opts) end)

    refute_received :trace_fixture_effect
    assert {:ok, pending} = Store.load_record(c.store, :agent, c.id)
    assert pending["revision"] == paused.continuation.revision
    reference = TraceFixture.approve(c, tool)
    assert {:ok, ready} = Store.load_record(c.store, :agent, c.id)
    assert ready["execution"]["pause_trace"] == pending["execution"]["pause_trace"]

    {{:ok, %{status: :succeeded, output: "complete"} = resumed}, second_parent} =
      Task.async(fn ->
        in_app_span(tracer, fn _ -> ExAgent.resume(agent, reference, opts) end)
      end)
      |> Task.await()

    assert_received :trace_fixture_effect
    refute_received :trace_fixture_effect
    assert resumed.run_id == paused.run_id
    assert resumed.attempt_id != paused.attempt_id
    assert {:ok, terminal} = Store.load_record(c.store, :agent, c.id)
    refute Map.has_key?(terminal["execution"], "pause_trace")

    spans = collect(BoundedProcessor.stats(@processor).accepted)
    [first, second] = Enum.sort_by(kind(spans, :run), & &1.start_time)
    assert first.attrs["exagent.status"] == "paused"
    assert first.trace_id == :otel_span.trace_id(first_parent)
    assert first.parent_id == :otel_span.span_id(first_parent)
    assert second.trace_id == :otel_span.trace_id(second_parent)
    assert second.parent_id == :otel_span.span_id(second_parent)
    assert first.trace_id != second.trace_id
    assert first.links == []
    assert_link(second, first)
    assert pending["execution"]["pause_trace"] == span_ids(first)

    if fallback? do
      for run <- [first, second] do
        [logical] = Enum.filter(kind(spans, :model_request), &(&1.parent_id == run.id))
        [attempt] = Enum.filter(kind(spans, :model), &(&1.parent_id == logical.id))
        assert logical.trace_id == run.trace_id and attempt.trace_id == run.trace_id
        assert logical.links == [] and attempt.links == []
        assert attempt.attrs["exagent.attempt_id"] == run.attrs["exagent.attempt_id"]
      end
    end
  end

  defp trace_runs do
    collect(BoundedProcessor.stats(@processor).accepted)
    |> kind(:run)
    |> Enum.sort_by(& &1.start_time)
  end

  defp assert_link(current, previous) do
    assert [link] = current.links
    assert {link.trace_id, link.span_id} == {previous.trace_id, previous.id}
    assert link.attributes == %{}
    assert link.tracestate == ""
  end

  defp assert_synthetic_terminal(tracing, completed_requests, terminal) do
    parent = self()
    estimate_calls = :atomics.new(1, [])

    estimate = fn usage ->
      :atomics.add(estimate_calls, 1, 1)
      (usage.input_tokens + usage.output_tokens) / 100
    end

    blocked = fn _, _ ->
      send(parent, {:review_request_waiting, self()})

      receive do
        :continue -> "done"
      end
    end

    script =
      if completed_requests == 0 do
        [blocked]
      else
        [
          %Response{
            finish_reason: :tool_calls,
            parts: [call("advance", "advance-1")],
            usage: %Usage{input_tokens: 10, output_tokens: 2}
          },
          blocked
        ]
      end

    tool =
      Tool.new(
        name: "advance",
        parameters_json_schema: %{"type" => "object"},
        call: fn _, _ -> "ok" end
      )

    agent = ExAgent.new(model: %TestModel{script: script}, tools: [tool], observability: tracing)
    id = "review_terminal_#{System.unique_integer([:positive])}"
    :ok = ExAgent.PubSub.Local.subscribe([], ExAgent.Event.agent_topic(id))
    server = start_supervised!({Server, agent: agent, agent_id: id, pubsub: :local})
    caller = Task.async(fn -> Server.chat(server, "request", estimate_cost: estimate) end)
    assert_receive {:review_request_waiting, worker}, 2000

    # The provider is now in flight, but the last published subtotal predates its
    # admission. Keep its numbers while making uncertainty explicit in all channels.
    before = :sys.get_state(server).current.progress
    assert before.request_count == completed_requests
    assert before.usage_status == :complete
    before_estimates = :atomics.get(estimate_calls, 1)

    case terminal do
      :abort -> assert :ok = Server.abort(server)
      :crash -> Process.exit(worker, :kill)
    end

    assert {:error, %RunError{partial: partial}} = Task.await(caller)
    assert partial.usage.input_tokens == before.usage.input_tokens
    assert partial.usage.output_tokens == before.usage.output_tokens
    assert partial.usage.accounting["availability"]["input"] == "partial"
    assert partial.usage_status == :partial
    assert partial.cost_status == :unknown
    assert partial.cost_cents == nil
    assert partial.usage.accounting["cost"]["subtotal_cents"] == before.cost_cents
    assert :atomics.get(estimate_calls, 1) == before_estimates

    event_type = if terminal == :abort, do: :server_request_cancelled, else: :run_failed

    assert_receive {:exagent_event,
                    %ExAgent.Event{type: ^event_type, payload: %{partial: event_partial}}},
                   2000

    assert event_partial.usage_status == :partial
    assert event_partial.cost_status == :unknown
    assert event_partial.cost_cents == nil
    assert event_partial.usage["accounting"]["cost"]["subtotal_cents"] == before.cost_cents
    assert event_partial.usage["input_tokens"] == before.usage.input_tokens
    assert event_partial.usage["output_tokens"] == before.usage.output_tokens
    assert event_partial.request_count == before.request_count

    spans = collect(if(completed_requests == 0, do: 2, else: 4))
    [run] = kind(spans, :run)
    assert run.attrs["exagent.status"] == if(terminal == :abort, do: "cancelled", else: "failed")
    assert run.attrs["exagent.usage.status"] == "partial"
    assert run.attrs["exagent.usage.source"] == "last_progress"
    assert run.attrs["exagent.cost.status"] == "unknown"
    refute Map.has_key?(run.attrs, "exagent.cost.cents")
    assert run.attrs["exagent.cost.known_subtotal_cents"] == before.cost_cents
    assert run.attrs["exagent.usage.input_tokens"] == before.usage.input_tokens
    assert run.attrs["exagent.usage.output_tokens"] == before.usage.output_tokens
    assert run.attrs["exagent.usage.request_count"] == before.request_count
    assert Enum.count(kind(spans, :model), &(&1.attrs["exagent.usage.status"] == "partial")) == 1
  end

  @fixture "test/fixtures/otel/exagent_gen_ai_v3.json" |> File.read!() |> Jason.decode!()

  defp lookup_agent(observability, secret \\ "q", call_id \\ "c1") do
    lookup =
      Tool.new(
        name: "lookup",
        takes_ctx: false,
        parameters_json_schema: %{"type" => "object"},
        call: fn %{"q" => q} -> {:ok, %{"found" => q}} end
      )

    ExAgent.new(
      name: "planner",
      instructions: "be #{secret}",
      model: %TestModel{
        usage: %Usage{input_tokens: 1, output_tokens: 1},
        script: [{:tool_calls, [call("lookup", call_id, %{"q" => secret})]}, "answer #{secret}"]
      },
      tools: [lookup],
      observability: observability
    )
  end

  test "GenAI v0.1.0 spans match the pinned fixture without content", %{tracing: tracing} do
    revision = @fixture["semconv"]["revision"]
    private_id = "synthetic-provider-call-value"

    server =
      start_supervised!(
        {Server, agent: lookup_agent(tracing, "q", private_id), agent_id: "conv-1"}
      )

    assert {:ok, %{output: "answer q", run_id: run_id}} =
             Server.chat(server, "find q", stream_text: true)

    spans = collect(4)
    refute inspect(spans) =~ private_id

    for span <- spans do
      assert span.attrs["exagent.profile"] == @fixture["profile"]
      assert span.attrs["exagent.gen_ai.revision"] == revision
      refute Enum.any?(Map.keys(span.attrs), &(&1 in @legacy_content_keys))
      refute Enum.any?(Map.keys(span.attrs), &(&1 in @content_keys))
    end

    for {operation, expected} <- @fixture["spans"] do
      [span | _] = kind(spans, String.to_atom(operation))
      assert Atom.to_string(span.kind) == expected["kind"]
      assert span.name == interpolate(expected["name"], span.attrs)

      for {key, value} <- expected["attributes"] do
        case value do
          "{integer}" -> assert is_integer(span.attrs[key]), key
          "{" <> _ -> assert span.attrs[key] == interpolate(value, span.attrs), key
          literal -> assert span.attrs[key] == literal, key
        end
      end
    end

    assert [%{name: "invoke_agent planner"}] = kind(spans, :run)
    assert Enum.map(kind(spans, :model), & &1.name) == ["chat test", "chat test"]

    request = Enum.find(kind(spans, :model), &(&1.attrs["exagent.run_step"] == 1))

    reference =
      ExAgent.Tool.Identity.call_ref(
        run_id,
        request.attrs["exagent.model_request_id"],
        private_id
      )

    assert [
             %{
               name: "execute_tool lookup",
               attrs: %{"exagent.call_ref" => ^reference}
             }
           ] =
             kind(spans, :tool)

    assert hd(kind(spans, :run)).attrs["gen_ai.conversation.id"] == "conv-1"
    refute Enum.any?(spans, &Map.has_key?(&1.attrs, "exagent.usage.reasoning_tokens"))
  end

  @tag :tool_images
  test "opt-in tool and model spans receive image notices before redaction", %{tracer: tracer} do
    owner = self()

    tracing =
      OpenTelemetry.new(
        tracer: tracer,
        content: true,
        redact: fn field, value ->
          send(owner, {:redacting_image, field, value})
          {:ok, value}
        end
      )

    data = Base.encode64(Base.decode64!(ExAgent.Test.Image.png_base64()) <> @secret)
    parts = [%{"type" => "image", "data" => data, "media_type" => "image/png"}]

    tool =
      Tool.new(name: "camera", result_mode: :multimodal, call: fn _, _ -> {:content, parts} end)

    model = %TestModel{script: [{:tool_calls, [call("camera", "c", %{})]}, "done"]}
    agent = ExAgent.new(model: model, tools: [tool], observability: tracing)
    assert {:ok, _} = ExAgent.run(agent, "go")
    assert_received {:redacting_image, :tool_result, notice}
    assert notice =~ "1 image"

    assert_received {:redacting_image, :input_messages,
                     [_, _, %{"role" => "tool", "parts" => [%{"response" => ^notice}]}]}

    refute :erlang.term_to_binary(collect(4)) =~ data
  end

  test "lenient output tools export the same original argument bytes as strict output", %{
    tracer: tracer
  } do
    tracing =
      OpenTelemetry.new(tracer: tracer, content: true, redact: fn _field, data -> {:ok, data} end)

    schema = %{type: "object", properties: %{count: %{type: "integer"}}, required: ["count"]}
    args = ~s( {"count": "7"} \n)
    call = call("final_result", "c1", args)

    agent =
      ExAgent.new(
        model: %TestModel{script: [{:tool_calls, [call]}]},
        output: schema,
        output_retries: 0,
        observability: tracing
      )

    assert {:error, %RunError{}} = ExAgent.run(agent, "go")
    [strict] = kind(collect(3), :tool)

    assert {:ok, %{output: %{"count" => 7}, output_repair: %{kinds: [:string_to_integer]}}} =
             ExAgent.run(%{agent | output_repair: :lenient}, "go")

    [lenient] = kind(collect(3), :tool)
    key = "exagent.content.tool_arguments"
    assert lenient.attrs[key] == strict.attrs[key]
    assert lenient.attrs[key] == ~s({"count":"7"})
  end

  test "opt-in content exports redacted semconv messages and drops a field entirely", %{
    tracer: tracer
  } do
    parent = self()

    :telemetry.attach(
      "k5-content-dropped",
      [:exagent, :observability, :content_dropped],
      fn _, _, %{stage: stage}, _ -> send(parent, {:dropped, stage}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("k5-content-dropped") end)

    redact = fn
      :tool_result, _ ->
        :drop

      field, value ->
        send(parent, {:redacted, field})
        {:ok, scrub(value)}
    end

    config =
      OpenTelemetry.new(tracer: tracer, content: true, redact: redact, max_content_bytes: 2048)

    assert {:ok, _} = ExAgent.run(lookup_agent(config, @secret), "find #{@secret}")
    spans = collect(4)
    refute inspect(spans) =~ @secret
    roles = @fixture["message_roles"]

    for span <- spans,
        key <- ["exagent.content.input_messages", "exagent.content.output_messages"],
        json = span.attrs[key],
        json != nil do
      for message <- Jason.decode!(json) do
        assert message["role"] in roles

        for part <- message["parts"] do
          required = @fixture["part_types"][part["type"]]
          assert required, "unknown part #{inspect(part)}"
          assert Enum.all?(required, &Map.has_key?(part, &1))
        end
      end
    end

    [first, second] = spans |> kind(:model) |> Enum.sort_by(& &1.start_time)

    assert Jason.decode!(first.attrs["exagent.content.system_instructions"]) == [
             %{"type" => "text", "content" => "be [redacted]"}
           ]

    assert Jason.decode!(first.attrs["exagent.content.input_messages"]) == [
             %{"role" => "user", "parts" => [%{"type" => "text", "content" => "find [redacted]"}]}
           ]

    assert Jason.decode!(first.attrs["exagent.content.output_messages"]) == [
             %{
               "role" => "assistant",
               "parts" => [
                 %{
                   "type" => "tool_call",
                   "id" => "c1",
                   "name" => "lookup",
                   "arguments" => %{"q" => "[redacted]"}
                 }
               ]
             }
           ]

    assert %{
             "role" => "tool",
             "parts" => [
               %{
                 "type" => "tool_call_response",
                 "id" => "c1",
                 "response" => %{"found" => "[redacted]"}
               }
             ]
           } =
             second.attrs["exagent.content.input_messages"] |> Jason.decode!() |> List.last()

    [tool] = kind(spans, :tool)
    assert Jason.decode!(tool.attrs["exagent.content.tool_arguments"]) == %{"q" => "[redacted]"}
    refute Map.has_key?(tool.attrs, "exagent.content.tool_result")
    assert_received {:dropped, :tool_result}

    [run] = kind(spans, :run)

    assert Jason.decode!(run.attrs["exagent.content.output_messages"]) == [
             %{
               "role" => "assistant",
               "parts" => [%{"type" => "text", "content" => "answer [redacted]"}]
             }
           ]

    # A result outside the schema drops the field instead of exporting it.
    config =
      OpenTelemetry.new(tracer: tracer, content: true, redact: fn _, _ -> {:ok, "flat"} end)

    assert {:ok, _} = ExAgent.run(lookup_agent(config), "find q")
    spans = collect(4)
    [model | _] = kind(spans, :model)
    refute Map.has_key?(model.attrs, "exagent.content.input_messages")
    assert hd(kind(spans, :tool)).attrs["exagent.content.tool_arguments"] == ~s("flat")
    assert_received {:dropped, :input_messages}
  end

  test "opt-in content does not expose a withheld terminal on a Fallback attempt", %{
    tracer: tracer
  } do
    tracing =
      OpenTelemetry.new(tracer: tracer, content: true, redact: fn _, value -> {:ok, value} end)

    rule =
      ExAgent.Guardrail.stream("secret", fn
        %{text: @secret} -> {:tripwire, nil}
        _ -> :ok
      end)

    script = fn _, _ ->
      TestModel.stream([text_delta: "reviewed"], {:finish, response(@secret, 4, 2)})
    end

    model = %Fallback{models: [%TestModel{script: [script]}]}
    agent = ExAgent.new(model: model, capabilities: [rule], observability: tracing)
    events = agent |> ExAgent.run_stream("safe prompt") |> Enum.to_list()

    assert {:error, %RunError{reason: {:guardrail_tripped, "secret", :stream, nil}}} =
             List.last(events)

    refute inspect(events) =~ @secret
    spans = collect(3)
    assert [_] = kind(spans, :model)
    refute inspect(spans) =~ @secret
  end

  test "content capture receives only accepted tool returns", %{tracing: tracing} do
    owner = self()
    private = "synthetic_guarded_tool_return"

    redact = fn field, data ->
      if field == :tool_result, do: send(owner, {:tool_capture, data})
      {:ok, data}
    end

    tracing = %{tracing | content: true, redact: redact}

    tool =
      Tool.new(name: "lookup", takes_ctx: false, call: fn _ -> private end)

    call = %Part.ToolCall{tool_name: "lookup", tool_call_id: "receipt", args: %{}}

    for decision <- [:ok, {:tripwire, nil}] do
      guard = ExAgent.Guardrail.tool_output("receipt", fn _ -> decision end)

      agent =
        ExAgent.new(
          model: %TestModel{script: [{:tool_calls, [call]}, "done"]},
          tools: [tool],
          capabilities: [guard],
          observability: tracing
        )

      case decision do
        :ok ->
          assert {:ok, _} = ExAgent.run(agent, "lookup")
          assert_received {:tool_capture, ^private}
          [span] = collect(4) |> kind(:tool)
          assert Jason.decode!(span.attrs["exagent.content.tool_result"]) == private

        {:tripwire, nil} ->
          assert {:error, %RunError{reason: {:guardrail_tripped, _, :tool_output, _}}} =
                   ExAgent.run(agent, "lookup")

          refute_received {:tool_capture, _}
          spans = collect(3)
          [span] = kind(spans, :tool)
          assert span.attrs["exagent.status"] == "succeeded"
          assert span.attrs["exagent.tool.content_withheld"] == true
          refute Map.has_key?(span.attrs, "exagent.content.tool_result")
          refute :erlang.term_to_binary(spans) =~ private
      end
    end
  end

  defp interpolate(template, attrs) do
    Regex.replace(~r/\{([a-z_.]+)\}/, template, fn _, key -> to_string(attrs[key]) end)
  end

  defp collect(count, acc \\ [])
  defp collect(count, acc) when length(acc) == count, do: acc

  defp collect(count, acc) when length(acc) < count do
    receive do
      {:otel_batch, spans, _resource} -> collect(count, acc ++ Enum.map(spans, &decode/1))
    after
      3000 -> flunk("expected #{count} spans, received #{inspect(acc)}")
    end
  end

  defp collect(count, acc), do: flunk("expected #{count} spans, got #{length(acc)}")

  defp decode(record) do
    %{
      id: span(record, :span_id),
      trace_id: span(record, :trace_id),
      parent_id: span(record, :parent_span_id),
      links: Enum.map(:otel_links.list(span(record, :links)), &decode_link/1),
      name: span(record, :name),
      kind: span(record, :kind),
      attrs: :otel_attributes.map(span(record, :attributes)),
      start_time: span(record, :start_time),
      end_time: span(record, :end_time)
    }
  end

  defp decode_link(link) do
    %{
      trace_id: link(link, :trace_id),
      span_id: link(link, :span_id),
      attributes: :otel_attributes.map(link(link, :attributes)),
      tracestate: :otel_tracestate.encode_header(link(link, :tracestate))
    }
  end

  defp span_ids(span) do
    %{
      "trace_id" => Base.encode16(<<span.trace_id::128>>, case: :lower),
      "span_id" => Base.encode16(<<span.id::64>>, case: :lower)
    }
  end

  # The redactor of these tests: every string leaf without the secret.
  defp scrub(value, replacement \\ "[redacted]")
  defp scrub(value, r) when is_binary(value), do: String.replace(value, @secret, r)
  defp scrub(value, r) when is_list(value), do: Enum.map(value, &scrub(&1, r))
  defp scrub(value, r) when is_map(value), do: Map.new(value, fn {k, v} -> {k, scrub(v, r)} end)
  defp scrub(value, _), do: value

  defp kind(spans, name),
    do: Enum.filter(spans, &(&1.attrs["exagent.operation"] == Atom.to_string(name)))

  defp response(text, input, output, details \\ %{}),
    do: %Response{
      finish_reason: :stop,
      parts: [%Part.Text{content: text}],
      usage: %Usage{input_tokens: input, output_tokens: output, details: details}
    }

  defp call(name, id, args \\ %{}),
    do: %Part.ToolCall{tool_name: name, tool_call_id: id, args: args}

  defp clean_process_context?(pid) do
    caller = self()
    ref = make_ref()

    :sys.replace_state(pid, fn state ->
      send(caller, {ref, :otel_ctx.get_current(), :logger.get_process_metadata()})
      state
    end)

    receive do
      {^ref, context, metadata} ->
        :otel_tracer.current_span_ctx(context) == :undefined and
          (metadata == :undefined or not Map.has_key?(metadata, :otel_span_id))
    after
      1000 -> false
    end
  end

  defp wait_ready(attempts \\ 200)
  defp wait_ready(0), do: flunk("processor did not become ready")

  defp wait_ready(attempts) do
    case BoundedProcessor.stats(@processor) do
      %{status: :ready} ->
        :ok

      _ ->
        Process.sleep(5)
        wait_ready(attempts - 1)
    end
  end
end
