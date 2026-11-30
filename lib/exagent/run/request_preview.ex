defmodule ExAgent.Run.RequestPreview do
  @moduledoc false

  alias ExAgent.{Message, Run, Tool}
  alias ExAgent.Compaction.Estimate
  alias ExAgent.Memory.Capability, as: MemoryCapability
  alias ExAgent.Message.{Part, Request}
  alias ExAgent.Run.{Capabilities, Handoff, Loop, Output, StrictOutput}
  alias ExAgent.Tool.Search.Bridge

  def build(agent, prompt, opts) do
    history = Keyword.get(opts, :message_history, [])
    Message.validate_history_option!(history)
    settings = Run.request_settings(agent, opts)

    prompt =
      case Part.User.normalize_content(prompt) do
        {:ok, content} -> content
        {:error, reason} -> raise ArgumentError, "invalid preview prompt (#{inspect(reason)})"
      end

    tools = Loop.declared_tools(agent)
    params = Loop.parameters(agent, tools)
    validate_tools!(tools, params.output_tools)

    state = %Run{
      agent: agent,
      model: agent.model,
      messages:
        Loop.seed_messages(agent, history, %Request{parts: [%Part.User{content: prompt}]}, true),
      first_new_message_index: length(history),
      deps: opts[:deps],
      prompt: prompt,
      settings: settings,
      params: params,
      inventory: params.function_tools,
      capabilities: Enum.reject(agent.capabilities, &MemoryCapability.preloads?/1),
      run_step: 1,
      max_steps: agent.max_steps,
      max_history_bytes: agent.max_history_bytes,
      max_payload_bytes: agent.max_payload_bytes
    }

    state = prepare_history!(state)

    with {:ok, instructions} <- Loop.projection_instructions(state, Run.build_context(state)),
         {:ok, wire_schema} <- StrictOutput.projection(agent.model, params) do
      request = Loop.project_request(state, instructions)

      messages =
        if Loop.final_step?(state),
          do: Loop.append_final_step(request.messages, nil),
          else: request.messages

      {:ok, describe(Bridge.wire_history(messages), state, wire_schema)}
    end
  end

  defp validate_tools!(tools, outputs) do
    case Loop.prepare_agent_tools(tools, outputs) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        raise ArgumentError, "invalid preview tool inventory (#{inspect(reason)})"
    end
  end

  defp prepare_history!(state) do
    with :ok <- Run.retention_input(state),
         {:ok, state} <- Handoff.prepare_history(state) do
      state
    else
      {:error, reason} -> raise ArgumentError, "invalid preview history (#{inspect(reason)})"
    end
  end

  defp describe(messages, %{params: params, agent: agent}, wire_schema) do
    parts = for %Request{parts: parts} <- messages, %Part.System{} = part <- parts, do: part
    wire_params = Output.model_params(params)

    wire_params = %{
      wire_params
      | function_tools:
          Bridge.visible_tools(params.function_tools, Bridge.configuration(agent.capabilities))
    }

    tools = Enum.map(wire_params.function_tools, &Tool.definition/1)

    preview = %{
      instructions: Enum.map(parts, & &1.content),
      system_parts: parts,
      messages: messages,
      tools: tools,
      output: %{
        mode: params.output_mode,
        schema_format: agent.output_schema_format,
        repair: agent.output_repair,
        strict: agent.output_strict,
        wire_schema: wire_schema,
        json_schema: params.output_object && params.output_object.json_schema,
        rendered_schema: Output.render_schema(params.output_object, agent.output_schema_format),
        tools: params.output_tools
      },
      skipped_hooks: skipped_hooks(agent.capabilities),
      projection_bytes: projection_bytes(messages, wire_params, tools),
      estimated_tokens: Estimate.messages(messages) + Estimate.request_parameters(wire_params),
      estimator: :bytes_div_4
    }

    if params.strict_tools, do: Map.put(preview, :strict_tools, true), else: preview
  end

  defp projection_bytes(messages, params, tools) do
    projection = %{
      messages: Jason.Fragment.new(Message.to_json(messages)),
      tools: tools ++ Enum.map(params.output_tools, &Tool.definition/1),
      output_schema: params.output_object && params.output_object.json_schema
    }

    projection |> Jason.encode_to_iodata!(maps: :strict) |> IO.iodata_length()
  rescue
    _ in [Jason.EncodeError, Protocol.UndefinedError] ->
      raise ArgumentError, "expected a JSON-encodable request preview"
  end

  defp skipped_hooks(capabilities) do
    for capability <- capabilities,
        module = Capabilities.impl(capability),
        MemoryCapability.preloads?(capability) or
          function_exported?(module, :before_model_request, 3),
        uniq: true,
        do: module
  end
end
