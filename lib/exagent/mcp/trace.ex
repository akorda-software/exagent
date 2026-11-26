defmodule ExAgent.MCP.Trace do
  @moduledoc false

  alias ExAgent.Observability.OpenTelemetry, as: OTel
  alias OTel.{Context, Operation}
  import Bitwise, only: [band: 2]

  @compile {:no_warn_undefined,
            [:otel_tracer, :otel_span, :otel_propagator_trace_context, :opentelemetry]}
  @methods ~w(initialize server/discover ping tools/list tools/call resources/list
              resources/templates/list resources/read prompts/list prompts/get
              tasks/get tasks/cancel notifications/initialized notifications/cancelled)
  @invalid_requests [-32700, -32600, -32601, -32602, -32002]

  def capture, do: OTel.capture_context()

  def start_client(nil, _, _, _, _, _), do: nil

  def start_client(parent, method, params, id, version, transport) do
    attrs = attributes(method, version, id, transport)
    name = if method == "tools/call", do: label(params["name"])
    attrs = if name, do: Map.put(attrs, "gen_ai.tool.name", name), else: attrs
    OTel.start_mcp(span_name(method, name), %{kind: :client, attributes: attrs}, parent)
  end

  # Discovered callbacks own their span in the caller so validation can run
  # after a correlated reply, without taking time from the transport owner.
  def tool_call(nil, _name, fun), do: fun.(nil)

  def tool_call({version, transport}, name, fun) do
    parent = capture()
    span = start_client(parent, "tools/call", %{"name" => name}, nil, version, transport)
    record_call(span, fn -> fun.({:client_span, span, parent}) end)
  end

  def dispatch_client({:client_span, span, _}, _method, _params, id, _version, _transport) do
    OTel.attributes(span, request_id(id))
    {span, nil}
  end

  def dispatch_client(parent, method, params, id, version, transport) do
    span = start_client(parent, method, params, id, version, transport)
    {span, span}
  end

  def parent_context({:client_span, _, parent}), do: parent
  def parent_context(parent), do: parent

  def inject(params, nil), do: params

  def inject(params, operation) do
    meta =
      safely(%{}, fn ->
        :otel_propagator_trace_context.inject(
          operation.context.native,
          %{},
          fn key, value, carrier -> Map.put(carrier, key, value) end,
          []
        )
      end)

    if map_size(meta) == 0,
      do: params,
      else: Map.update(params, "_meta", meta, &Map.merge(&1, meta))
  end

  def client(nil, _method, params, _id, _version, fun), do: fun.(params)

  def client(trace, method, params, id, version, fun) do
    {span, owned_span} = dispatch_client(trace, method, params, id, version, :http)

    OTel.within(span, fn ->
      record_call(owned_span, fn -> fun.(inject(params, span)) end)
    end)
  end

  defp record_call(nil, fun), do: fun.()

  defp record_call(span, fun) do
    try do
      result = fun.()
      record_client(span, result)
      result
    after
      OTel.finish_mcp(span)
    end
  end

  def finish_client(operation, result) do
    record_client(operation, result)
    OTel.finish_mcp(operation)
  end

  defp record_client(nil, _), do: :ok
  defp record_client(op, {:ok, result, _}), do: record_result(op, result)
  defp record_client(op, {:tool_error, _}), do: fail(op, "tool_error")
  defp record_client(op, {:error, {:jsonrpc_error, code}}), do: rpc_error(op, code, :client)

  defp record_client(op, {:tool_result_schema_error, reason}) do
    OTel.attributes(op, %{"mcp.tool.result_schema.reason" => Atom.to_string(reason)})
    fail(op, "tool_result_schema_mismatch")
  end

  defp record_client(op, {:error, {:result_unconfirmed, cause}}),
    do: record_client(op, {:error, cause})

  defp record_client(op, {:error, reason}),
    do: fail(op, ExAgent.ErrorProjection.diagnostic(reason).type)

  defp record_client(op, :no_reply), do: fail(op, "cancelled")
  defp record_client(_, _), do: :ok

  def server(policy, %{"jsonrpc" => "2.0", "method" => method} = message, actor, version, fun)
      when policy != false and is_binary(method) do
    method = if method in @methods, do: method, else: "_OTHER"
    ambient = capture()
    {parent, links} = server_parent(policy, actor, message, ambient)
    attrs = attributes(method, version, message["id"], :http)
    operation = OTel.start_mcp(method, %{kind: :server, attributes: attrs, links: links}, parent)

    OTel.within(operation, fn ->
      try do
        fun.(operation)
      after
        OTel.finish_mcp(operation)
      end
    end)
  end

  def server(_, _, _, _, fun), do: fun.(nil)

  defp server_parent(policy, actor, message, %Context{} = ambient) do
    if trusted?(policy, actor) do
      case remote_context(message) do
        nil -> {ambient, []}
        native -> {%{ambient | native: native}, safely([], fn -> links(ambient.native) end)}
      end
    else
      {ambient, []}
    end
  end

  defp server_parent(_, _, _, nil), do: {nil, []}

  defp trusted?(:trusted, _), do: true

  defp trusted?(fun, actor) when is_function(fun, 1),
    do: safely(false, fn -> fun.(actor) === true end)

  defp trusted?(_, _), do: false

  defp remote_context(%{"params" => %{"_meta" => %{"traceparent" => parent} = meta}})
       when is_binary(parent) and byte_size(parent) in 55..256 do
    # Check the wire shape before passing it to the native W3C propagator.
    if Regex.match?(~r/\A[0-9a-f]{2}-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}(?:-[!-~]+)?\z/, parent) do
      state = meta["tracestate"]
      state = if is_binary(state) and byte_size(state) <= 512 and String.valid?(state), do: state

      safely(nil, fn ->
        carrier = %{"traceparent" => sampling_flag(parent), "tracestate" => state || :undefined}

        native =
          :otel_propagator_trace_context.extract(
            %{},
            carrier,
            &Map.keys/1,
            &Map.fetch!(&2, &1),
            []
          )

        if :otel_span.is_valid(:otel_tracer.current_span_ctx(native)), do: native
      end)
    end
  end

  defp remote_context(_), do: nil

  # The native propagator currently accepts only the sampled flag. W3C
  # Trace Context allows other bits and requires receivers to ignore them.
  defp sampling_flag(<<prefix::binary-size(53), flags::binary-size(2), suffix::binary>>) do
    sampling = if band(String.to_integer(flags, 16), 1) == 1, do: "01", else: "00"
    prefix <> sampling <> suffix
  end

  defp links(context), do: :opentelemetry.links([:otel_tracer.current_span_ctx(context)])

  def target(nil, _, _), do: :ok

  def target(%Operation{span: span}, method, name) do
    if name = label(name) do
      safely(:ok, fn ->
        key = if method == "tools/call", do: "gen_ai.tool.name", else: "gen_ai.prompt.name"
        :otel_span.set_attribute(span, key, name)
        :otel_span.update_name(span, span_name(method, name))
      end)
    end
  end

  def server_reply(nil, _), do: :ok
  def server_reply(op, %{"error" => %{"code" => code}}), do: rpc_error(op, code, :server)
  def server_reply(op, %{"result" => result}), do: record_result(op, result)

  def server_reply(op, {:error, reason}) when reason in [:unavailable, :result_unconfirmed],
    do: fail(op, Atom.to_string(reason))

  def server_reply(_, _), do: :ok

  defp record_result(op, %{"isError" => true}), do: fail(op, "tool_error")
  defp record_result(_, _), do: :ok

  defp rpc_error(op, code, kind) when is_integer(code) do
    code_label = Integer.to_string(code)
    OTel.attributes(op, %{"rpc.status_code" => code_label})
    if kind == :client or code not in @invalid_requests, do: fail(op, code_label)
  end

  defp rpc_error(_, _, _), do: :ok

  defp fail(%Operation{span: span}, type) do
    safely(:ok, fn ->
      :otel_span.set_attribute(span, "error.type", type)
      :otel_span.set_status(span, :error)
    end)
  end

  defp attributes(method, version, id, transport) do
    attrs = %{
      "mcp.method.name" => method,
      "mcp.protocol.version" => version
    }

    attrs =
      if transport == :http,
        do: Map.put(attrs, "network.protocol.name", "http"),
        else: Map.put(attrs, "network.transport", "pipe")

    attrs = Map.merge(attrs, request_id(id))

    if method == "tools/call",
      do: Map.put(attrs, "gen_ai.operation.name", "execute_tool"),
      else: attrs
  end

  # A peer-chosen textual ID or session identifier can carry arbitrary data.
  defp request_id(id) when is_integer(id) and id in -9_007_199_254_740_991..9_007_199_254_740_991,
    do: %{"jsonrpc.request.id" => Integer.to_string(id)}

  defp request_id(_), do: %{}

  defp label(name) when is_binary(name) and byte_size(name) in 1..128,
    do: if(String.valid?(name), do: name)

  defp label(_), do: nil

  defp span_name(method, nil), do: method
  defp span_name(method, name), do: method <> " " <> name

  defp safely(fallback, fun) do
    fun.()
  rescue
    _ -> fallback
  catch
    _, _ -> fallback
  end
end
