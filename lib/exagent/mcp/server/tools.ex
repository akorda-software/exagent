defmodule ExAgent.MCP.Server.Tools do
  @moduledoc false
  alias ExAgent.{Options, Permissions, Retention, RunContext, Tool}
  alias ExAgent.Message.Part.ToolCall
  alias ExAgent.MCP.{Modern, Routing}
  alias ExAgent.MCP.Server.{Exchange, InputApproval}
  alias ExAgent.Run.{Capabilities, ToolExecution}

  def prepare!(tools, permissions) when is_list(tools) do
    entries = Enum.map(tools, &entry!/1)

    by_name =
      Map.new(entries, fn entry ->
        tool = entry.tool

        may_ask? =
          Permissions.possible?(permissions, tool.name, :ask) or
            (tool.requires_approval and Permissions.possible?(permissions, tool.name, :allow))

        {tool.name,
         Map.merge(entry, %{
           permissions: permissions,
           may_ask?: may_ask?,
           routing: routing!(tool.name, entry.spec["inputSchema"])
         })}
      end)

    check!(map_size(by_name) == length(entries))
    {by_name, Enum.map(entries, & &1.spec)}
  end

  def prepare!(_, _), do: invalid_tools!()

  defp entry!(%Tool{} = tool) do
    check!(is_binary(tool.name) and tool.name != "" and String.valid?(tool.name))

    check!(
      is_nil(tool.description) or
        (is_binary(tool.description) and String.valid?(tool.description))
    )

    check!(tool.kind == :function and Tool.validate_invocation(tool) == :ok)

    {input, validator} =
      object_schema!(tool.parameters_json_schema, tool.name, :parameters_json_schema)

    tool = %{tool | parameters_json_schema: input, prepared_validator: {input, validator}}
    spec = %{"name" => tool.name, "inputSchema" => input}
    spec = if tool.description, do: Map.put(spec, "description", tool.description), else: spec

    case tool.result_schema do
      nil ->
        %{tool: tool, spec: spec}

      schema ->
        {output, validator} = object_schema!(schema, tool.name, :result_schema)

        tool = %{tool | result_schema: output, prepared_result_validator: {output, validator}}
        %{tool: tool, spec: Map.put(spec, "outputSchema", output)}
    end
  end

  defp entry!(_), do: invalid_tools!()

  defp object_schema!(schema, name, field) do
    with {:ok, normalized} when is_map(normalized) <- Tool.JSON.normalize(schema),
         # MCP requires an object root. Tool arguments already have that constraint.
         normalized =
           if(field == :parameters_json_schema,
             do: Map.put_new(normalized, "type", "object"),
             else: normalized
           ),
         %{"type" => "object"} <- normalized do
      case Tool.Validator.prepare(normalized) do
        {:ok, validator} -> {normalized, validator}
        {:error, _} -> invalid_schema!(name, field, "a valid JSON Schema")
      end
    else
      _ -> invalid_schema!(name, field, ~s(an MCP object schema with type "object"))
    end
  end

  @spec invalid_schema!(String.t(), atom(), String.t()) :: no_return()
  defp invalid_schema!(name, field, expected) do
    Options.invalid!(
      "MCP.Server",
      :tools,
      "tool #{inspect(name)} to declare #{field} as #{expected}"
    )
  end

  defp routing!(name, schema) do
    case Routing.declarations(schema) do
      {:ok, routing} ->
        routing

      {:error, reason} ->
        Options.invalid!(
          "MCP.Server",
          :tools,
          "valid x-mcp-header in tool #{inspect(name)} (#{reason})"
        )
    end
  end

  defp check!(ok), do: unless(ok, do: invalid_tools!())

  @spec invalid_tools!() :: no_return()
  defp invalid_tools! do
    Options.invalid!(
      "MCP.Server",
      :tools,
      "unique named callable function tools with MCP object schemas"
    )
  end

  def call(entry, id, args, actor, config, deadline) do
    case execute(entry, id, args, actor, config, deadline) do
      {:ok, result} ->
        result = if config[:stateless?], do: Modern.result(result), else: result

        case Retention.check(result, config.max_payload_bytes, :output) do
          :ok -> {:ok, result}
          {:error, _} -> {:error, "MCP tool result exceeds the output limit."}
        end

      error ->
        error
    end
  rescue
    _ -> {:unknown, "Tool did not complete. Outcome unconfirmed."}
  catch
    _, _ -> {:unknown, "Tool did not complete. Outcome unconfirmed."}
  end

  defp execute(entry, id, args, actor, config, deadline) do
    tool = entry.tool
    call = %ToolCall{tool_name: tool.name, tool_call_id: to_string(id), args: args}

    ctx = %RunContext{
      deps: actor,
      deadline: deadline,
      events: %{sink: Exchange.sink(config.progress), attempt_id: nil}
    }

    ctx = ExAgent.Run.put_tool_info(ctx, tool.name, call.tool_call_id, 0, tool.max_retries, tool)

    limit = config.max_payload_bytes
    # Guardrails run against a run-less state: no event sink or execution scope.
    state = %ExAgent.Run{
      capabilities: config.capabilities,
      guardrails: config.guardrails,
      tool_return_bytes: limit
    }

    with :ok <- Retention.check(call, limit, :input),
         {:ok, call} <- Capabilities.before_tool_call(config.capabilities, ctx, call),
         :ok <- Retention.check(call, limit, :hook),
         {:ok, effective} <- ToolExecution.decode_args(call),
         {:ok, effective} <- validate(tool, effective, call.args !== args, config),
         :ok <- Capabilities.check_tool_input(state, %{call | args: effective}),
         :ok <- ToolExecution.check_deferral(tool, state),
         :allow <- admit(entry, config, actor, id, args, effective),
         true <- System.monotonic_time(:millisecond) < deadline do
      call = %{call | args: effective}
      Exchange.advance(config.progress)
      outcome = ToolExecution.invoke_outcome(tool, ctx, call, effective)

      case Retention.tool_outcome(outcome, limit) do
        {_, _, {:tool_execution_failed, _, {:usage_limit_exceeded, _, _}}} ->
          {:error, "Execution stopped at its usage limit."}

        {%{status: :deferred}, _, _} ->
          {:unknown, "Deferred tool result requires a host continuation. Outcome unconfirmed."}

        {%{status: :unknown}, _, _} ->
          {:unknown, "Tool did not complete. Outcome unconfirmed."}

        {%{payload_omitted: nil, status: status}, _, _} = retained
        when status in [:succeeded, :tool_error, :validation_error] ->
          retained
          |> ToolExecution.after_tool_outcome(state, ctx, call, tool, :structured)
          |> Retention.tool_outcome(limit)
          |> result(tool.result_schema)

        _ ->
          {:error, "Tool did not produce a usable result. Do not replay automatically."}
      end
    else
      {:input_required, result} ->
        {:ok, result}

      {:reject, _, _, _} = rejection ->
        rejection

      {:deny, message} ->
        {:ok, content(message, true)}

      :ask ->
        {:ok,
         content("Human approval required. This MCP server cannot authorize the call.", true)}

      :deny ->
        {:ok, content("Tool call denied.", true)}

      false ->
        {:error, "Tool deadline exceeded."}

      {:error, {:tool_requires_deferral, _}} ->
        {:ok, content("This tool requires a host continuation. The tool did not run.", true)}

      {:error, {:guardrail_tripped, name, _stage, _info}} ->
        {:ok, content("Guardrail #{name} blocked the call. The tool did not run.", true)}

      _ ->
        {:error, "Tool preparation failed."}
    end
  end

  defp validate(tool, args, rewritten?, config) do
    case Tool.validate_args(tool, args) do
      {:error, errors} ->
        ExAgent.Telemetry.execute([:mcp, :validation_error], %{count: 1}, %{rewritten: rewritten?})

        if config.on_validation_error, do: observe(config.on_validation_error, tool.name, errors)

        message =
          if rewritten?,
            do: "Tool arguments were rejected after preparation.",
            else: ToolExecution.reason_msg(errors)

        {:deny, message}

      ok ->
        ok
    end
  end

  defp observe(callback, name, errors) do
    callback.(name, errors)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp admit(entry, config, actor, id, original, effective) do
    tool = entry.tool

    decision =
      case Permissions.decide(entry.permissions, tool.name, effective) do
        :allow when not tool.requires_approval -> :allow
        :deny -> :deny
        _ -> :ask
      end

    case config[:mrtr_request] do
      request when is_map(request) ->
        InputApproval.admit(
          config.mrtr_approval,
          request,
          actor,
          id,
          tool.name,
          original,
          effective,
          decision
        )

      nil when decision == :ask ->
        ask(tool, config, original, effective)

      nil ->
        decision
    end
  end

  defp ask(tool, config, original, effective) do
    case config.approval do
      ask when is_function(ask, 3) ->
        # Hooks may add credentials or change the operation. Never send new
        # host-owned values to a client, or ask it to sign stale arguments.
        # Direct decoded-message transports must also have supplied wire keys.
        if effective === original and Tool.JSON.normalize(original) === {:ok, original},
          do: ask.(tool.name, original, config.max_payload_bytes),
          else: {:deny, "Human approval unavailable for rewritten arguments."}

      decision ->
        decision
    end
  end

  defp result(
         {%{payload_omitted: nil, status: :succeeded, content: %Tool.Content{parts: parts}}, _,
          nil},
         nil
       ) do
    blocks =
      Enum.map(parts, fn
        %{"type" => "image", "media_type" => mime, "data" => data} ->
          %{"type" => "image", "mimeType" => mime, "data" => data}

        text ->
          text
      end)

    {:ok, %{"content" => blocks, "isError" => false}}
  end

  defp result({%{payload_omitted: nil, status: :succeeded, content: value}, _, nil}, nil),
    do: {:ok, content(as_text(value), false)}

  defp result({%{payload_omitted: nil, status: :succeeded, content: value}, _, nil}, _schema) do
    json = Jason.encode!(value, maps: :strict)
    {:ok, Map.put(content(json, false), "structuredContent", value)}
  end

  defp result({_, _, {:guardrail_tripped, name, :tool_output, _}}, _),
    do: {:error, "Guardrail #{name} withheld a confirmed tool result. Do not replay."}

  # A retry carries the caller-facing diagnostic as its reason; a hook failure
  # instead carries a framework reason and must remain fatal.
  defp result({%{payload_omitted: nil, status: :tool_error, content: value}, false, nil}, _),
    do: {:ok, content(as_text(value), true)}

  defp result({%{payload_omitted: nil, status: :validation_error, content: value}, true, _}, _),
    do: {:ok, content(as_text(value), true)}

  defp result(_, _), do: {:error, "Tool result could not be retained or finalized."}

  defp as_text(text) when is_binary(text), do: text
  defp as_text(value), do: Jason.encode!(value, maps: :strict)

  defp content(text, error?),
    do: %{"content" => [%{"type" => "text", "text" => text}], "isError" => error?}
end
