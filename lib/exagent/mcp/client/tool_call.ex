defmodule ExAgent.MCP.Client.ToolCall do
  @moduledoc false

  alias ExAgent.{ServerCall, Tool}
  alias ExAgent.MCP.{Binding, Input, Modern, Protocol, Routing, Trace}

  alias ExAgent.MCP.Client.{Catalogue, HTTPRequests, Stdio, Tasks}

  def dispatch_tool(client, name, arguments) do
    reply =
      case request_tool(client, {:call_tool, name, arguments}) do
        {:discover_routing, owner} ->
          case call_routed_tool(owner, name, arguments, :route) do
            :catalogue_stale -> call_routed_tool(owner, name, arguments, :refresh_route)
            reply -> reply
          end

        reply ->
          reply
      end

    tool_receipt(reply)
  end

  defp call_routed_tool(client, name, arguments, mode) do
    with {:ok, schemas, revision, _} <- Catalogue.tool_catalogue(client, &routing_schema/2, mode),
         {:ok, routing} <- call_routing(schemas, name) do
      request_tool(client, {:call_known_tool, name, arguments, routing, nil, revision, true})
    end
  end

  defp routing_schema(spec, _discovery), do: {:ok, spec["inputSchema"]}

  defp call_routing(schemas, name) do
    {^name, schema} = List.keyfind(schemas, name, 0, {name, nil})

    case Routing.declarations(schema) do
      {:ok, routing} -> {:ok, routing}
      {:error, _} -> {:error, :invalid_request}
    end
  end

  defp request_tool(client, request, trace \\ Trace.capture()) do
    client
    |> ServerCall.call({request, trace}, :infinity, :result_unconfirmed)
    |> Protocol.validate_tool_result()
  end

  defp tool_receipt({:error, {:jsonrpc_error, code}} = reply) do
    if code == Protocol.unconfirmed_effect_code(), do: {:error, :result_unconfirmed}, else: reply
  end

  defp tool_receipt(:catalogue_stale), do: {:error, :session_invalidated}

  defp tool_receipt(reply), do: reply

  def dispatch_request(state, request, trace, from) do
    case Catalogue.pin_allows(state, elem(request, 1)) do
      :ok -> dispatch_call(request, trace, from, state)
      error -> {:reply, error, state}
    end
  end

  defp dispatch_call(_request, _trace, _from, %{ready: false} = state),
    do: {:reply, {:error, :not_ready}, state}

  defp dispatch_call({:call_tool, name, args}, trace, from, %{http: nil} = state) do
    call_stdio(state, from, trace, name, args, nil)
  end

  defp dispatch_call({:call_tool, name, args}, trace, from, state) do
    cond do
      not http_tool_args?(name, args) -> {:reply, {:error, :invalid_request}, state}
      state.protocol_version == Modern.version() -> {:reply, {:discover_routing, self()}, state}
      true -> call_http(state, from, trace, name, args, %{}, nil, nil)
    end
  end

  defp dispatch_call(
         {:call_known_tool, name, args, _, validator, nil, _},
         trace,
         from,
         %{http: nil} = state
       ) do
    call_stdio(state, from, trace, name, args, validator)
  end

  defp dispatch_call(
         {:call_known_tool, name, args, routing, validator, scope, tasks?},
         trace,
         from,
         %{http: http} = state
       )
       when not is_nil(http) do
    if http_tool_args?(name, args) do
      call_http(state, from, trace, name, args, routing, validator, scope, tasks?)
    else
      {:reply, {:error, :invalid_request}, state}
    end
  end

  defp dispatch_call(
         {:call_input_tool, name, args, routing, validator, tasks?, input, deadline},
         trace,
         from,
         %{protocol_version: "2026-07-28", http: http} = state
       )
       when not is_nil(http) do
    if http_tool_args?(name, args) do
      params = Map.merge(%{"name" => name, "arguments" => args}, input)

      wire_id =
        if map_size(input) > 0,
          do: "input-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)

      {:noreply,
       HTTPRequests.http_request(state, "tools/call", params, from, trace,
         routing: routing,
         validator: validator,
         tasks: tasks?,
         input: true,
         deadline: deadline,
         wire_id: wire_id
       )}
    else
      {:reply, {:error, :invalid_request}, state}
    end
  end

  defp call_stdio(state, from, trace, name, arguments, validator) do
    params = %{"name" => name, "arguments" => arguments || %{}}

    {:noreply,
     Stdio.stdio_request(state, "tools/call", params, from, trace, validator: validator)}
  end

  defp call_http(state, from, trace, name, arguments, routing, validator, scope, tasks? \\ false) do
    params = %{"name" => name, "arguments" => arguments}

    {:noreply,
     HTTPRequests.http_request(state, "tools/call", params, from, trace,
       routing: routing,
       validator: validator,
       route_scope: scope,
       tasks: tasks?
     )}
  end

  defp http_tool_args?(name, args), do: is_binary(name) and name != "" and is_non_struct_map(args)

  def image_request?(state, "tools/call", %{"name" => name}),
    do: MapSet.member?(state.image_tools, name)

  def image_request?(_, _, _), do: false

  def tools_call_reply(
        {:ok, %{"resultType" => "task"} = result},
        %{tasks?: true} = request,
        true
      ) do
    with {:ok, task} <- Protocol.created_task(result) do
      projection = {request.image?, request.result_validator}
      {:remote_task, self(), task, request.deadline, projection}
    end
  end

  def tools_call_reply({:ok, %{"resultType" => "input_required"} = result}, _, true) do
    case Input.parse_round(result) do
      {:ok, round} -> {:error, {:input_required, round}}
      {:error, :invalid_mcp_input} -> {:error, {:result_unconfirmed, :invalid_mcp_input}}
      {:error, reason} -> {:error, reason}
    end
  end

  def tools_call_reply({:ok, result}, request, modern?),
    do: Protocol.project_tool_result(result, request.image?, modern?, request.result_validator)

  def tools_call_reply({:error, _} = e, _, _), do: e

  def discovered_tool(%{"name" => name} = spec, discovery) do
    case if(discovery.modern?, do: Routing.declarations(spec["inputSchema"]), else: {:ok, %{}}) do
      {:ok, routing} ->
        with {:ok, validator} <- result_validator(spec, discovery.modern?) do
          image? = MapSet.member?(discovery.image_tools, name)
          tool = build_tool(spec, discovery, routing, validator, image?)
          {:ok, with_input(%{tool | mcp_pinned: discovery.pinned?}, discovery, routing)}
        end

      {:error, _} ->
        {:ok, nil}
    end
  end

  defp with_input(tool, %{modern?: true} = discovery, routing) do
    %{client: client, trace: trace, tasks?: tasks?} = discovery
    name = tool.name

    input = fn ctx, args, {params, number}, validator ->
      mode = if tasks?, do: task_mode(ctx, :input), else: :sync

      call_discovered_tool(
        client,
        name,
        args,
        routing,
        validator,
        trace,
        mode,
        {params, number, ctx.deadline}
      )
    end

    %{tool | mcp_input: {tool.call, input}}
  end

  defp with_input(tool, _discovery, _routing), do: tool

  defp result_validator(%{"outputSchema" => %{"type" => "object"} = schema}, _) do
    case Tool.Validator.prepare(schema) do
      {:ok, validator} -> {:ok, validator}
      {:error, _} -> {:error, :invalid_tools}
    end
  end

  # July accepts other schema roots on the wire. Only the object contract is
  # imported in this client.
  defp result_validator(%{"outputSchema" => schema}, true) when is_map(schema), do: {:ok, nil}

  defp result_validator(%{"outputSchema" => _}, _), do: {:error, :invalid_tools}

  defp result_validator(_, _), do: {:ok, nil}

  defp build_tool(spec, %{tasks?: true} = discovery, routing, validator, image?) do
    %{client: client, trace: trace, binding: binding} = discovery
    spec = if validator, do: spec, else: Map.delete(spec, "outputSchema")

    call = fn name, ctx, args ->
      call_discovered_tool(client, name, args, routing, validator, trace, task_mode(ctx, :call))
    end

    reconcile = fn _key, %{"task_id" => id} ->
      Tasks.reconcile_result(client, id, {image?, validator})
    end

    tool = Protocol.to_tool(spec, call, binding, reconcile)

    cond do
      validator ->
        schema = tool.result_schema

        %{
          tool
          | execution_binding: Binding.with_output_schema(binding, schema),
            prepared_result_validator: {schema, validator}
        }

      image? ->
        %{tool | result_mode: :multimodal}

      true ->
        tool
    end
  end

  defp build_tool(spec, discovery, routing, validator, image?) do
    %{client: client, trace: trace} = discovery
    legacy_spec = Map.delete(spec, "outputSchema")
    legacy_call = &call_discovered_tool(client, &1, &2, routing, nil, trace)

    legacy = Protocol.to_tool(legacy_spec, legacy_call, discovery.binding)
    legacy = if image?, do: %{legacy | result_mode: :multimodal}, else: legacy

    if validator do
      call = &call_discovered_tool(client, &1, &2, routing, validator, trace)
      tool = Protocol.to_tool(spec, call, discovery.binding)
      schema = tool.result_schema

      %{
        tool
        | execution_binding: Binding.with_output_schema(tool.execution_binding, schema),
          prepared_result_validator: {schema, validator},
          mcp_legacy_result: {schema, tool.call, legacy.call, legacy.result_mode}
      }
    else
      legacy
    end
  end

  defp task_mode(%{continuation: nil}, _), do: :wait

  # ToolExecution uses the input callback on durable Frame3 runs only.
  defp task_mode(_, :input), do: :defer
  defp task_mode(%{parent_run_id: nil}, :call), do: :defer
  defp task_mode(_, :call), do: :sync

  defp call_discovered_tool(
         client,
         name,
         args,
         routing,
         validator,
         trace,
         mode \\ :sync,
         input \\ nil
       ) do
    request =
      case input do
        {params, _, deadline} ->
          {:call_input_tool, name, args, routing, validator, mode != :sync, params, deadline}

        nil ->
          {:call_known_tool, name, args, routing, validator, nil, mode != :sync}
      end

    Trace.tool_call(trace, name, fn span ->
      client
      |> request_tool(request, span)
      |> Tasks.complete(mode)
    end)
    |> tool_receipt()
    |> case do
      {:tool_result_schema_error, _} ->
        {:tool_error, Tool.Result.schema_error()}

      {:error, {:input_required, round}} when not is_nil(input) ->
        Input.defer(round, elem(input, 1))

      {:error, {:input_required, _}} ->
        {:tool_error, "The MCP peer requires a durable input continuation."}

      {:error, :unsupported_mcp_input} ->
        {:tool_error, "The MCP peer requested unsupported input."}

      {:error, {:result_unconfirmed, cause}} ->
        {:unknown, cause}

      {:error, :result_unconfirmed} ->
        {:unknown, :result_unconfirmed}

      reply ->
        reply
    end
  end
end
