defmodule ExAgent.Toolset do
  @moduledoc stability: :stable
  @moduledoc """
  Compose ordered tool inventories at agent construction time.

  **Stability — Stable.**

  Selections and mappings use the current names at that point in the pipeline. Permission
  globs apply to the final names. Use `require_approval/2` for a requirement
  that travels with a tool through subsequent transformations.
  """
  alias ExAgent.{Output, Tool}
  alias ExAgent.MCP.Binding

  @type selection :: [String.t()] | {:except, [String.t()]} | (Tool.t() -> boolean())

  @doc "Prepend the literal prefix to each name, including any desired separator."
  @spec prefix([Tool.t()], String.t()) :: [Tool.t()]
  def prefix(tools, prefix) do
    validate_name!(prefix)

    tools
    |> inventory!()
    |> Enum.map(&rename_tool(&1, prefix <> &1.name))
    |> unique!()
    |> Enum.map(&Tool.mark_managed/1)
  end

  @doc "Simultaneously rename current names using an old-name to new-name map."
  @spec rename([Tool.t()], %{String.t() => String.t()}) :: [Tool.t()]
  def rename(tools, mapping) when is_map(mapping) and not is_struct(mapping) do
    tools = inventory!(tools)
    check_names!(tools, Map.keys(mapping))

    tools
    |> Enum.map(fn tool ->
      case Map.fetch(mapping, tool.name) do
        {:ok, name} -> rename_tool(tool, name)
        :error -> tool
      end
    end)
    |> unique!()
    |> Enum.map(&Tool.mark_managed/1)
  end

  def rename(_, _), do: raise(ArgumentError, "expected a tool name mapping")

  @doc "Keep named tools, exclude names with {:except, names}, or keep predicate matches."
  @spec filter([Tool.t()], selection()) :: [Tool.t()]
  def filter(tools, selection) do
    tools = inventory!(tools)
    tools |> Enum.filter(selector!(tools, selection)) |> Enum.map(&Tool.mark_managed/1)
  end

  @doc "Require review of the selected tools even when permission rules allow them."
  @spec require_approval([Tool.t()], :all | selection()) :: [Tool.t()]
  def require_approval(tools, selection \\ :all) do
    tools = inventory!(tools)
    selected? = if selection == :all, do: fn _ -> true end, else: selector!(tools, selection)

    Enum.map(tools, fn tool ->
      tool = if selected?.(tool), do: %{tool | requires_approval: true}, else: tool
      Tool.mark_managed(tool)
    end)
  end

  defp inventory!(tools) when is_list(tools) do
    Enum.each(tools, fn
      %Tool{kind: :output, name: name} -> raise ArgumentError, "output tool #{inspect(name)}"
      %Tool{name: name} when is_binary(name) -> reserved!(name)
      _ -> raise ArgumentError, "expected a named tool"
    end)

    unique!(tools)
  end

  defp inventory!(_), do: raise(ArgumentError, "expected a tool list")

  defp unique!(tools) do
    Enum.reduce(tools, MapSet.new(), fn tool, seen ->
      if MapSet.member?(seen, tool.name),
        do: raise(ArgumentError, "duplicate tool #{inspect(tool.name)}")

      MapSet.put(seen, tool.name)
    end)

    tools
  end

  defp selector!(_, fun) when is_function(fun, 1), do: fun

  defp selector!(tools, {:except, names}) when is_list(names) do
    keep? = selector!(tools, names)
    fn tool -> not keep?.(tool) end
  end

  defp selector!(tools, names) when is_list(names) do
    check_names!(tools, names)
    selected = MapSet.new(names)
    &MapSet.member?(selected, &1.name)
  end

  defp selector!(_, _), do: raise(ArgumentError, "invalid tool selection")

  defp check_names!(tools, names) do
    known = MapSet.new(tools, & &1.name)

    Enum.each(names, fn name ->
      unless is_binary(name), do: raise(ArgumentError, "expected a tool name string")

      unless MapSet.member?(known, name),
        do: raise(ArgumentError, "unknown tool #{inspect(name)}")
    end)
  end

  defp validate_name!(name) when is_binary(name) do
    unless Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_-]{0,63}\z/, name),
      do: raise(ArgumentError, "invalid tool name #{inspect(name)}")
  end

  defp validate_name!(_), do: raise(ArgumentError, "expected a tool name string")

  defp reserved!(name) do
    if Output.reserved?(name),
      do: raise(ArgumentError, "reserved tool name prefix final_result: #{inspect(name)}")
  end

  defp rename_tool(tool, name) do
    validate_name!(name)
    reserved!(name)
    %{tool | name: name, execution_binding: rename_binding(tool, name)}
  end

  defp rename_binding(%{execution_binding: binding}, _)
       when binding in [nil, :unbound, :volatile_delegation],
       do: binding

  defp rename_binding(%{execution_binding: %{"adapter" => "sandbox"} = binding}, _) do
    if Tool.valid_execution_binding?(binding),
      do: binding,
      else: raise(ArgumentError, "invalid Sandbox binding")
  end

  defp rename_binding(%{execution_binding: %{"adapter" => "mcp"} = binding, name: old}, name) do
    remote = Map.get(binding, "remote_name", old)

    updated =
      if remote == name,
        do: Map.delete(binding, "remote_name"),
        else: Map.put(binding, "remote_name", remote)

    unless Binding.valid?(updated),
      do: raise(ArgumentError, "invalid MCP binding for #{inspect(old)}")

    updated
  end

  defp rename_binding(tool, _),
    do: raise(ArgumentError, "unsupported execution binding for #{inspect(tool.name)}")
end
