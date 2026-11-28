defmodule ExAgent.Test.APIContract do
  @moduledoc false

  def stable_calls(modules) do
    for {module, metadata} <- modules,
        {kind, name, _, details} <- metadata[:api] || [],
        kind in [:function, :macro],
        details[:stability] == :stable,
        arity <- details[:arities],
        into: MapSet.new(),
        do: {module, name, arity}
  end

  def references(ast, names \\ %{}) do
    aliases =
      for {:alias, _, [target | options]} <- Macro.prewalker(ast),
          {name, path} <- exagent_aliases(target, List.first(options, [])),
          into: %{},
          do: {name, Module.concat(path)}

    names = Map.merge(names, aliases)

    imports =
      for {directive, _, [target | options]} <- Macro.prewalker(ast),
          directive in [:import, :use],
          module = exagent_module(target, names),
          directive == :import or module in [ExAgent.Tools, ExAgent.Case],
          Code.ensure_loaded?(module),
          do: {module, List.first(options, [])}

    modules = MapSet.new(aliases, fn {_, module} -> {module, nil, nil, []} end)

    {_, references} =
      Macro.prewalk(ast, modules, fn
        {:|>, _, [left, right]}, refs ->
          {Macro.pipe(left, right, 0), refs}

        {:&, _, [{:/, _, [{{:., _, [module, name]}, _, []}, arity]}]}, refs ->
          {nil, track(refs, names, module, name, arity)}

        {{:., _, [module, name]}, _, args} = node, refs when name != :{} ->
          {node, track(refs, names, module, name, length(args), keywords(args))}

        {:use, _, [module | opts]} = node, refs ->
          {node, track(refs, names, module, :__using__, 1, keywords(opts))}

        {:__aliases__, _, _} = node, refs ->
          {node, track(refs, names, node, nil, nil)}

        {name, _, args} = node, refs when is_atom(name) and is_list(args) ->
          arity = length(args)

          refs =
            Enum.reduce(imports, refs, fn {module, opts}, acc ->
              if imported?(module, opts, name, arity),
                do: MapSet.put(acc, {module, name, arity, keywords(args)}),
                else: acc
            end)

          {node, refs}

        node, refs ->
          {node, refs}
      end)

    references
  end

  defp keywords(args) do
    opts = List.last(args)
    if Keyword.keyword?(opts), do: Keyword.keys(opts), else: []
  end

  defp imported?(module, opts, name, arity) do
    fun = function_exported?(module, name, arity)
    macro = macro_exported?(module, name, arity)

    case opts[:only] do
      :functions -> fun
      :macros -> macro
      keys when is_list(keys) -> (fun or macro) and {name, arity} in keys
      nil -> (fun or macro) and {name, arity} not in Keyword.get(opts, :except, [])
    end
  end

  defp exagent_aliases({{:., _, [{:__aliases__, _, base}, :{}]}, _, members}, _) do
    for {:__aliases__, _, suffix} <- members, exagent_path?(base) do
      {List.last(suffix), base ++ suffix}
    end
  end

  defp exagent_aliases({:__aliases__, _, path}, options) do
    if exagent_path?(path) do
      name =
        case options[:as] do
          {:__aliases__, _, [name]} -> name
          nil -> List.last(path)
        end

      [{name, path}]
    else
      []
    end
  end

  defp exagent_aliases(_, _), do: []

  defp track(refs, names, target, name, arity, keywords \\ []) do
    case exagent_module(target, names) do
      nil -> refs
      module -> MapSet.put(refs, {module, name, arity, keywords})
    end
  end

  defp exagent_module({:__aliases__, _, [first | rest] = path}, names) do
    cond do
      exagent_path?(path) -> Module.concat(path)
      module = names[first] -> Module.concat([module | rest])
      true -> names[Enum.map_join(path, ".", &Atom.to_string/1)]
    end
  end

  defp exagent_module(_, _), do: nil

  defp exagent_path?([:ExAgent | _]), do: true
  defp exagent_path?([:"Elixir", :ExAgent | _]), do: true
  defp exagent_path?(_), do: false
end
