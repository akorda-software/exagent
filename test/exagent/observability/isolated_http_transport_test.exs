Code.require_file("../../../examples/otlp_transport/isolated_exporter.ex", __DIR__)

defmodule ExAgent.Observability.IsolatedHTTPTransportTest do
  use ExUnit.Case, async: false
  import ExAgent.Test.Synchronization, only: [await_message: 1]
  require Record
  @fields Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
  @scope_keypos Enum.find_index(@fields, &(elem(&1, 0) == :instrumentation_scope)) + 2
  @launch_budget 5_000
  alias OTLPTransportProbe.IsolatedExporter
  alias ExAgent.Test.NativeOTLPReceiver, as: Receiver

  defmodule Processor do
    def on_start(_, span, _), do: span

    def on_end(span, _) do
      send(Process.whereis(:isolated_http_owner), {:native_span, span})
      true
    end

    def force_flush(_), do: :ok
  end

  setup do
    Process.register(self(), :isolated_http_owner)
    old = Application.get_env(:opentelemetry, :processors)
    Application.put_env(:opentelemetry, :processors, [{Processor, %{}}])
    {:ok, started} = Application.ensure_all_started(:opentelemetry)
    assert :opentelemetry in started
    {:ok, receiver} = Receiver.start_link()
    port = Receiver.port(receiver)
    gate = :atomics.new(1, signed: false)

    Application.put_env(:otlp_isolated_probe, :transport, %{
      port: port,
      observer: self(),
      protocol: :http_protobuf,
      http_options: %{
        otlp_traces_endpoint: "http://127.0.0.1:#{port}/v1/traces",
        otlp_traces_headers: [{"x-synthetic", "fixture"}]
      },
      python: System.find_executable("python3"),
      elixir: System.find_executable("elixir"),
      beam_path: Path.expand("_build/test/lib/*/ebin"),
      launcher: Path.expand("examples/otlp_transport/vm_launcher.py"),
      worker: Path.expand("examples/otlp_transport/vm_http_worker.exs"),
      gate: gate
    })

    tracer = :otel_tracer_provider.get_tracer(:exagent, "isolated-http", :undefined)

    {:ok, _} =
      ExAgent.run(
        ExAgent.new(
          model: "test",
          observability: ExAgent.Observability.OpenTelemetry.new(tracer: tracer)
        ),
        "PRIVATE_PROMPT"
      )

    table = :ets.new(__MODULE__, [:duplicate_bag, :public, {:keypos, @scope_keypos}])

    for _ <- 1..2 do
      await_message({:native_span, span})
      :ets.insert(table, span)
    end

    resource = :otel_resource.create(%{"service.name" => "isolated-http"})

    on_exit(fn ->
      Application.stop(:opentelemetry)

      if old,
        do: Application.put_env(:opentelemetry, :processors, old),
        else: Application.delete_env(:opentelemetry, :processors)

      Application.delete_env(:otlp_isolated_probe, :transport)
    end)

    %{receiver: receiver, gate: gate, table: table, resource: resource}
  end

  defp export(ctx) do
    {:ok, config} = IsolatedExporter.init(%{deadline_ms: @launch_budget})
    Task.async(fn -> IsolatedExporter.export(ctx.table, ctx.resource, config) end)
  end

  defp identities do
    receive do
      {:isolated_port, _, _, port, {:os_pid, launcher}} ->
        receive do
          {:isolated_group, vm} -> {vm, launcher, port}
          {:isolated_receipt, receipt} -> flunk("VM did not start: #{inspect(receipt)}")
        end

      {:isolated_receipt, receipt} ->
        flunk("launcher did not start: #{inspect(receipt)}")
    end
  end

  defp request(receiver) do
    receive do
      {:native_otlp_request, ^receiver, handler, request} -> {handler, request}
      {:isolated_receipt, receipt} -> flunk("export ended before POST: #{inspect(receipt)}")
    end
  end

  defp closed({vm, launcher, _port}, gate) do
    receipt = receive do: ({:isolated_receipt, receipt} -> receipt)
    assert receipt["group_closed"] == true
    refute File.exists?("/proc/#{vm}")
    refute File.exists?("/proc/#{launcher}")
    assert :atomics.get(gate, 1) == 0
    receipt
  end

  test "stock HTTP callback exports exact native spans and every successful VM is reaped", ctx do
    for _ <- 1..3 do
      task = export(ctx)
      pids = identities()
      {handler, request} = request(ctx.receiver)
      assert request.path == "/v1/traces"
      assert request.headers["x-synthetic"] == "fixture"
      # Decode only in the synthetic receiver oracle, using generated stock PB.
      decoded =
        :opentelemetry_exporter_trace_service_pb.decode_msg(
          request.body,
          :export_trace_service_request
        )

      spans = for r <- decoded.resource_spans, s <- r.scope_spans, span <- s.spans, do: span
      assert length(spans) == 2
      assert length(Enum.uniq(Enum.map(spans, & &1.trace_id))) == 1
      refute inspect(decoded) =~ "PRIVATE_PROMPT"
      Receiver.reply(handler, 200)
      assert Task.await(task, :infinity) == :ok
      receipt = closed(pids, ctx.gate)
      assert receipt["http_status_success"] == true
      assert receipt["reported_accepted"] == 0 and receipt["unknown"] == 2
    end
  end

  test "HTTP error and response partial_success retain qualified acceptance semantics", ctx do
    for status <- [503, 200] do
      task = export(ctx)
      pids = identities()
      {handler, _request} = request(ctx.receiver)
      # Stock HTTP ignores even a partial-success response body. Preserve unknown.
      body =
        :opentelemetry_exporter_trace_service_pb.encode_msg(
          %{partial_success: %{rejected_spans: 1, error_message: "fixture"}},
          :export_trace_service_response
        )

      Receiver.reply(handler, status, body)

      assert Task.await(task, :infinity) ==
               if(status == 200, do: :ok, else: :failed_not_retryable)

      receipt = closed(pids, ctx.gate)
      assert receipt["reported_accepted"] == 0 and receipt["unknown"] == 2
    end
  end

  test "deadline and owner death close an actual held POST, VM and launcher", ctx do
    for mode <- [:deadline, :owner_death] do
      {:ok, config} = IsolatedExporter.init(%{deadline_ms: @launch_budget})

      config =
        if mode == :deadline,
          do: %{
            config
            | launcher: Path.expand("test/support/otlp_transport/controlled_launcher.py")
          },
          else: config

      {owner, ref} =
        spawn_monitor(fn -> IsolatedExporter.export(ctx.table, ctx.resource, config) end)

      {_vm, launcher, port} = pids = identities()
      {handler, _request} = request(ctx.receiver)

      case mode do
        :deadline ->
          assert {:os_pid, ^launcher} = Port.info(port, :os_pid)
          assert {"", 0} = System.cmd("kill", ["-USR1", Integer.to_string(launcher)])

        :owner_death ->
          Process.exit(owner, :kill)
      end

      receipt = closed(pids, ctx.gate)
      assert receipt["reason"] == if(mode == :deadline, do: "deadline", else: "owner_closed")
      assert receipt["unknown"] == 2

      receive do
        {:native_otlp_peer_closed, ^handler} ->
          :ok

        {:native_otlp_peer_closed, ^handler, error} ->
          flunk("peer close failed: #{inspect(error)}")
      end

      receive do
        {:DOWN, ^ref, :process, ^owner, _} -> :ok
      end
    end
  end
end
