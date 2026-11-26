defmodule ExAgent.Test.MCPSpans do
  @moduledoc false
  import ExUnit.Assertions
  import ExUnit.Callbacks
  require Record
  Record.defrecordp(:span, Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl"))

  defmodule Processor do
    def on_start(_, span, _), do: span

    def on_end(span, owner) do
      send(owner, {:mcp_span, span})
      true
    end

    def force_flush(_), do: :ok
  end

  def start! do
    opts = [processors: [{Processor, self()}], sampler: :always_on]

    original =
      Enum.map(opts, fn {key, _} -> {key, Application.fetch_env(:opentelemetry, key)} end)

    Enum.each(opts, fn {key, value} -> Application.put_env(:opentelemetry, key, value) end)
    {:ok, started} = Application.ensure_all_started(:opentelemetry)

    on_exit(fn ->
      if :opentelemetry in started, do: Application.stop(:opentelemetry)

      Enum.each(original, fn
        {key, {:ok, value}} -> Application.put_env(:opentelemetry, key, value)
        {key, :error} -> Application.delete_env(:opentelemetry, key)
      end)
    end)

    assert :opentelemetry in started
  end

  def with_parent(fun, carrier \\ []) do
    tracer = :otel_tracer_provider.get_tracer(:exagent, "1", :undefined)
    parent = :otel_propagator_text_map.extract_to(%{}, :otel_propagator_trace_context, carrier)
    span = :otel_tracer.start_span(parent, tracer, "fixture caller", %{})

    ctx =
      %{}
      |> :otel_tracer.set_current_span(span)
      |> :otel_baggage.set(%{"fixture" => "synthetic-private-baggage"})

    token = :otel_ctx.attach(ctx)

    try do
      fun.(:otel_span.hex_span_ctx(span))
    after
      :otel_span.end_span(span)
      :otel_ctx.detach(token)
    end
  end

  def await(kind, name) do
    assert_receive {:mcp_span, span(kind: ^kind, name: ^name) = record}, 2_000

    %{
      id: span(record, :span_id),
      trace_id: span(record, :trace_id),
      parent: span(record, :parent_span_id),
      tracestate: :otel_tracestate.encode_header(span(record, :tracestate)),
      attributes: :otel_attributes.map(span(record, :attributes)),
      links: :otel_links.list(span(record, :links)),
      status: span(record, :status)
    }
  end
end
