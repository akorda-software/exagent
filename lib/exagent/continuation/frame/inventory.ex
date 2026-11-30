defmodule ExAgent.Continuation.Frame.Inventory do
  @moduledoc false

  alias ExAgent.Tool
  alias ExAgent.Continuation.{Record, ToolEvidence}
  alias ExAgent.Continuation.Frame.Tree
  alias ExAgent.Tool.JSON

  # Check the declarations before claiming the run. A request hook can filter
  # the inventory that reaches the writer.
  def check_volatile_tools(tools) do
    if Enum.any?(tools, &match?(%Tool{execution_binding: :volatile_delegation}, &1)),
      do: execution_binding(:volatile_delegation),
      else: :ok
  end

  def inventory(tools, previous \\ %{}) do
    Enum.reduce_while(tools, {:ok, %{}}, fn tool, {:ok, acc} ->
      case fingerprint(tool, previous[tool.name]) do
        {:ok, hash} -> {:cont, {:ok, Map.put(acc, tool.name, hash)}}
        error -> {:halt, error}
      end
    end)
  end

  def output_fingerprint(params) do
    with {:ok, descriptor} <- output_descriptor(params), do: Record.digest(descriptor)
  end

  def output_descriptor(params) do
    with {:ok, descriptor} <- describe_output(params) do
      case Map.get(params, :output_policy) do
        nil -> {:ok, descriptor}
        policy -> {:ok, Map.put(descriptor, "policy", policy)}
      end
    end
  end

  # Legacy single-output fingerprints are part of published checkpoints.
  # Unions persist ordered branch identities without persisting Elixir modules.
  # Unions, text and output functions use the named descriptor; an output
  # function's branch is "function", so swapping it for a plain output of the
  # same schema changes the fingerprint.
  defp describe_output(
         %{output_mode: :tool, output_tools: [_ | _] = tools, allow_text_output: text} = params
       ) do
    functions = Map.get(params, :output_functions, [])
    maps = Map.get(params, :json_output_tools, [])

    if length(tools) > 1 or text == true or functions != [] or maps != [] do
      with {:ok, hashes} <- inventory(tools) do
        {:ok,
         %{
           "version" => 2,
           "mode" => "tool",
           "allow_text" => text,
           "outputs" =>
             Enum.map(tools, fn tool ->
               %{
                 "kind" => output_kind(tool.name in maps, tool.name in functions),
                 "name" => tool.name,
                 "fingerprint" => Map.fetch!(hashes, tool.name)
               }
             end)
         }}
      end
    else
      legacy_output_descriptor(params)
    end
  end

  defp describe_output(%{output_mode: :prompted, output_object: %{branches: branches}}) do
    Enum.reduce_while(branches, {:ok, []}, fn branch, {:ok, outputs} ->
      case Record.digest(branch.json_schema) do
        {:ok, hash} ->
          kind = if branch.module, do: "ecto", else: "json_schema"

          {:cont,
           {:ok, [%{"kind" => kind, "name" => branch.name, "fingerprint" => hash} | outputs]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, outputs} ->
        {:ok,
         %{
           "version" => 2,
           "mode" => "prompted",
           "allow_text" => false,
           "outputs" => Enum.reverse(outputs)
         }}

      error ->
        error
    end
  end

  defp describe_output(%{output_object: %{module: nil}} = params) do
    with {:ok, descriptor} <- legacy_output_descriptor(params),
         do: {:ok, Map.put(descriptor, "representation", "json_schema")}
  end

  defp describe_output(params), do: legacy_output_descriptor(params)

  defp output_kind(true, true), do: "json_function"
  defp output_kind(true, false), do: "json_tool"
  defp output_kind(false, true), do: "function"
  defp output_kind(false, false), do: "tool"

  defp legacy_output_descriptor(params),
    do:
      JSON.normalize(%{
        "mode" => Atom.to_string(params.output_mode),
        "allow_text" => params.allow_text_output,
        "object" =>
          if(is_map(params.output_object),
            do: Map.drop(params.output_object, [:module, "module", :aliases]),
            else: params.output_object
          ),
        "tools" => Enum.map(params.output_tools, &Tool.definition/1)
      })

  def validate_output(nil, _), do: :ok

  def validate_output(%{"output_fingerprint" => nil, "run_step" => 0} = frame, _) do
    case Tree.position_scope(frame) do
      {:ok, %{requests: 0}} -> :ok
      _ -> {:error, :continuation_output_changed}
    end
  end

  def validate_output(frame, params) do
    if output_fingerprint(params) == {:ok, frame["output_fingerprint"]},
      do: :ok,
      else: {:error, :continuation_output_changed}
  end

  def fingerprint(tool, previous \\ nil) do
    with {:ok, data} <- fingerprint_data(tool, previous), do: Record.digest(data)
  end

  def fingerprint_matches?(tool, hash), do: fingerprint(tool, hash) == {:ok, hash}

  def fingerprint_data(tool, previous \\ nil) do
    with {:ok, _tool, data} <- fingerprint_contract(tool, previous), do: {:ok, data}
  end

  defp fingerprint_contract(tool, previous) do
    # A discovery written before MCP imported outputSchema bound the old
    # text/image projection. Restore that callable only for an exact match to
    # its descriptor, including the host identity, remote name and arguments.
    with true <- is_binary(previous),
         %Tool{} = legacy <- ExAgent.MCP.Protocol.legacy_result_tool(tool),
         {:ok, legacy, data} <- tool_contract(legacy, previous),
         {:ok, ^previous} <- Record.digest(data) do
      {:ok, legacy, data}
    else
      _ -> tool_contract(tool, previous)
    end
  end

  defp tool_contract(tool, previous) do
    with {:ok, delegation} <- ExAgent.Continuation.Delegation.descriptor_data(tool.delegation),
         {:ok, binding} <- execution_binding(tool.execution_binding) do
      data = %{
        "definition" => Tool.definition(tool),
        "kind" => Atom.to_string(tool.kind),
        "takes_ctx" => tool.takes_ctx,
        "max_retries" => tool.max_retries
      }

      data = if delegation, do: Map.put(data, "delegation", delegation), else: data
      data = if tool.requires_approval, do: Map.put(data, "requires_approval", true), else: data
      data = if tool.requires_deferral, do: Map.put(data, "requires_deferral", true), else: data
      data = if binding, do: Map.put(data, "execution_binding", binding), else: data

      data =
        if tool.result_mode == :multimodal,
          do: Map.put(data, "result_mode", "multimodal"),
          else: data

      with {:ok, base} <- JSON.normalize(data),
           {:ok, schema} <- JSON.normalize(tool.result_schema) do
        data = Map.put(base, "result_schema", schema)

        # A saved descriptor without effect controls retains write semantics,
        # even if the live inventory now classifies that tool as a read.
        cond do
          is_binary(previous) and Record.digest(base) == {:ok, previous} ->
            {:ok, %{tool | effect: :write, reconcile: nil}, base}

          is_binary(previous) and Record.digest(data) == {:ok, previous} ->
            {:ok, %{tool | effect: :write, reconcile: nil}, data}

          true ->
            {:ok, tool, Map.merge(data, ToolEvidence.controls(tool))}
        end
      end
    end
  end

  defp execution_binding(nil), do: {:ok, nil}

  defp execution_binding(binding) when binding in [:unbound, :volatile_delegation],
    do: {:error, :tool_continuation_binding_required}

  defp execution_binding(data) do
    if Tool.valid_execution_binding?(data),
      do: {:ok, data},
      else: {:error, :invalid_tool_continuation_binding}
  end

  def delegation_tool(tools, call, config) do
    with {:ok, restored} <-
           restore_tools(tools, %{call["tool_name"] => call["schema_hash"]}, config),
         do: {:ok, restored[call["tool_name"]]}
  end

  def restore_tools(tools, selected, config) do
    with {:ok, tools} <- index_tool_names(tools),
         {:ok, available} <- rehydrate_tool_inventory(tools, selected, config[:rehydrate_tools]) do
      Enum.reduce_while(selected, {:ok, %{}}, fn {name, hash}, {:ok, acc} ->
        with %Tool{} = tool <- available[name],
             {:ok, tool, data} <- fingerprint_contract(tool, hash),
             {:ok, ^hash} <- Record.digest(data),
             {:ok, tool} <- Tool.prepare(tool),
             {:invocation, :ok} <- {:invocation, Tool.validate_invocation(tool)} do
          {:cont, {:ok, Map.put(acc, name, tool)}}
        else
          {:invocation, {:error, _} = error} -> {:halt, error}
          _ -> {:halt, {:error, :continuation_tools_changed}}
        end
      end)
    end
  end

  defp rehydrate_tool_inventory(tools, _, nil), do: {:ok, tools}

  defp rehydrate_tool_inventory(_, selected, fun) when is_function(fun, 1),
    do: index_tool_names(fun.(selected))

  defp index_tool_names(tools) do
    Enum.reduce_while(tools, {:ok, %{}}, fn %{name: name} = tool, {:ok, index} ->
      if Map.has_key?(index, name) do
        {:halt, {:error, {:duplicate_tool_name, name}}}
      else
        {:cont, {:ok, Map.put(index, name, tool)}}
      end
    end)
  end
end
