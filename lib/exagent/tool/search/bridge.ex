defmodule ExAgent.Tool.Search.Bridge do
  @moduledoc false

  alias ExAgent.Message.{Part, Request, Response}
  alias ExAgent.Tool
  alias ExAgent.Tool.Search

  @describe "describe_tool"
  @call "call_tool"
  @marker "exagent_search_bridge"
  @name_schema %{"type" => "string", "description" => "Exact catalogue tool name."}
  @unavailable "Use call_tool with an available catalogue name and an arguments object."

  def tools(deferred, search_name) do
    reserved = [@describe, @call]

    if search_name in reserved or Enum.any?(deferred, &(&1.name in reserved)) do
      raise ArgumentError, "Tool.Search bridge reserves describe_tool and call_tool"
    end

    definitions = Map.new(deferred, &{&1.name, Tool.definition(&1)})

    [
      Tool.new(
        name: @describe,
        description: "Get the argument schema of a catalogue tool by its exact name.",
        parameters_json_schema: schema(%{"name" => @name_schema}),
        takes_ctx: false,
        effect: :read,
        call:
          Tool.JSON.with_string_keys(fn %{"name" => name} ->
            Map.get(definitions, name, {:error, "No catalogue tool has that name."})
          end)
      ),
      Tool.new(
        name: @call,
        description: "Invoke a catalogue tool. Use describe_tool to read its argument schema.",
        parameters_json_schema:
          schema(%{
            "name" => @name_schema,
            "arguments" => %{"type" => "object", "description" => "Arguments for the named tool."}
          }),
        takes_ctx: false,
        effect: :read,
        call: fn _ -> {:error, @unavailable} end
      )
    ]
  end

  defp schema(properties) do
    %{
      "type" => "object",
      "properties" => properties,
      "required" => Enum.sort(Map.keys(properties)),
      "additionalProperties" => false
    }
  end

  def configuration(capabilities),
    do: Enum.find(capabilities, &match?(%Search{mode: :bridge}, &1))

  def visible_tools(tools, nil), do: tools

  def visible_tools(tools, %Search{names: names}),
    do: Enum.reject(tools, &MapSet.member?(names, &1.name))

  # Bind deferred descriptors alongside the offered tools for ordinary tool
  # admission and C7. Only the offered tools enter the provider's definitions.
  def selection(tools, inventory, bridge) do
    offered = visible_tools(tools, bridge)

    case bridge do
      %Search{names: names} ->
        if offered?(offered) do
          deferred = Enum.filter(inventory, &MapSet.member?(names, &1.name))
          {offered, offered ++ deferred}
        else
          {offered, offered}
        end

      nil ->
        {offered, offered}
    end
  end

  def resolve(%Response{} = response, tools, capabilities) do
    with %Search{names: names} <- configuration(capabilities),
         true <- offered?(tools) do
      %{response | parts: Enum.map(response.parts, &resolve_part(&1, names))}
    else
      _ -> response
    end
  end

  defp offered?(tools), do: Enum.any?(tools, &(&1.name == @call))

  defp resolve_part(%Part.ToolCall{tool_name: @call, kind: :function} = call, names) do
    with {:ok, args} <- Part.ToolCall.args_as_map(call),
         {:ok, %{"name" => name, "arguments" => arguments} = envelope} <-
           Tool.JSON.normalize(args),
         true <- map_size(envelope) == 2 and is_map(arguments) and MapSet.member?(names, name) do
      %{call | tool_name: name, args: arguments, metadata: Map.put(call.metadata, @marker, true)}
    else
      _ -> call
    end
  end

  defp resolve_part(part, _names), do: part

  def check_call(call, capabilities) do
    case configuration(capabilities) do
      %Search{names: names} ->
        cond do
          call.tool_name == @call ->
            {:deny, @unavailable}

          MapSet.member?(names, call.tool_name) and not routed?(call) ->
            {:deny, "Use call_tool to invoke a deferred catalogue tool."}

          true ->
            :ok
        end

      nil ->
        :ok
    end
  end

  # Replies pair by call ID within the preceding response. Use the broker's
  # original name and arguments on the wire, retaining the real identity in
  # history, approval and effects.
  def wire_history(messages) do
    if Enum.any?(messages, &routed_response?/1) do
      {wire, _} = Enum.map_reduce(messages, %{}, &wire_message/2)
      wire
    else
      messages
    end
  end

  defp routed_response?(%Response{parts: parts}), do: Enum.any?(parts, &routed?/1)
  defp routed_response?(_), do: false

  def routed?(%Part.ToolCall{metadata: %{@marker => true}}), do: true
  def routed?(_), do: false

  defp wire_message(%Response{parts: parts} = response, _previous) do
    {parts, pending} =
      Enum.map_reduce(parts, %{}, fn
        %Part.ToolCall{metadata: %{@marker => true} = metadata} = call, pending ->
          wire = %{
            call
            | tool_name: @call,
              args: %{"name" => call.tool_name, "arguments" => call.args},
              metadata: Map.delete(metadata, @marker)
          }

          {wire, Map.put(pending, call.tool_call_id, call.tool_name)}

        part, pending ->
          {part, pending}
      end)

    {%{response | parts: parts}, pending}
  end

  defp wire_message(%Request{parts: parts} = request, pending) when map_size(pending) > 0 do
    {parts, pending} =
      Enum.map_reduce(parts, pending, fn
        %type{tool_call_id: id, tool_name: name} = part, pending
        when type in [Part.ToolReturn, Part.Retry] and is_map_key(pending, id) ->
          case Map.pop(pending, id) do
            {^name, rest} -> {%{part | tool_name: @call}, rest}
            {_, rest} -> {part, rest}
          end

        %type{} = part, _pending when type in [Part.User, Part.JobNotice] ->
          {part, %{}}

        part, pending ->
          {part, pending}
      end)

    {%{request | parts: parts}, pending}
  end

  defp wire_message(message, pending), do: {message, pending}
end
