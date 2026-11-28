defmodule ExAgent.UsageRulesStabilityTest do
  use ExUnit.Case, async: true

  alias ExAgent.Test.APIContract

  @root Path.expand("../..", __DIR__)
  @elixir_block ~r/^(?:(\*\*Candidate API\.\*\*)[^\n]*\n\n)?```elixir[^\S\n]*\n(.*?)^```[^\S\n]*$/ms
  @inline ~r/`([^`]+)`(?:\s+(\(candidate\)))?/
  @module_reference ~r/(?<![\w\/.])([A-Z]\w*(?:\.[A-Z]\w*)*)(?:\.([a-z_]\w*[!?]?)(?:\/(\d+))?)?/
  @mix_task ~r/\bmix (exagent(?:\.[a-z][\w]*)+|igniter\.install exagent)\b([^\n]*)/
  @switch ~r/--(?:no-)?([a-z][a-z0-9-]*)\b/

  test "usage rules and synced skills mark references outside the stable API" do
    {manifest, _} = Code.eval_file(Path.join(@root, "priv/api-stability.exs"))
    stable = Map.new(manifest[:modules])
    public = public_modules()
    names = reference_names(Map.keys(public))
    skills = Path.wildcard(Path.join(@root, "usage-rules/skills/*/SKILL.md"))
    assert skills != []

    failures =
      for path <- [Path.join(@root, "usage-rules.md") | skills],
          {ref, annotation} <- references(File.read!(path), names),
          tier = tier(ref, stable, public),
          not covered?(tier, annotation) do
        "#{Path.relative_to(path, @root)}: #{format(ref)} is #{tier}" <>
          if(annotation, do: " (marked candidate)", else: " (unmarked)")
      end

    assert failures == [],
           "Use stable API or mark the candidate reference or example:\n" <>
             Enum.join(failures, "\n")
  end

  defp covered?(:stable, annotation), do: annotation != :reference
  defp covered?(:candidate, annotation), do: annotation in [:reference, :example]
  defp covered?(:unknown, _annotation), do: false

  defp public_modules do
    for module <- Application.spec(:exagent, :modules),
        {:docs_v1, _, _, _, doc, %{stability: tier}, entries} <- [Code.fetch_docs(module)],
        doc != :hidden,
        into: %{},
        do: {module, {tier, entries}}
  end

  defp reference_names(modules) do
    exagent =
      for module <- modules,
          name = inspect(module),
          name == "ExAgent" or String.starts_with?(name, "ExAgent."),
          do: {name, module}

    suffixes =
      exagent
      |> Enum.group_by(fn {name, _} -> name |> String.split(".") |> List.last() end)
      |> Map.new(fn
        {suffix, [{_, module}]} -> {suffix, module}
        {suffix, _ambiguous} -> {suffix, nil}
      end)

    names =
      Enum.flat_map(exagent, fn {name, module} ->
        [{name, module}, {String.replace_prefix(name, "ExAgent.", ""), module}]
      end)

    tasks =
      for module <- modules,
          String.starts_with?(inspect(module), "Mix.Tasks.Exagent."),
          do: {Mix.Task.task_name(module), module}

    Enum.into(names ++ tasks, suffixes)
  end

  defp references(markdown, names) do
    snippets =
      for [label, code] <- Regex.scan(@elixir_block, markdown, capture: :all_but_first),
          {module, name, arity, opts} <-
            code |> Code.string_to_quoted!() |> APIContract.references(),
          do: {{module, name && Atom.to_string(name), arity, opts}, if(label != "", do: :example)}

    prose = Regex.replace(@elixir_block, markdown, "")

    inline =
      for [text | mark] <- Regex.scan(@inline, prose, capture: :all_but_first),
          ref <- text_references(text, names, true),
          do: {ref, if(mark == ["(candidate)"], do: :reference)}

    plain =
      for ref <- text_references(Regex.replace(@inline, prose, " "), names, false),
          do: {ref, nil}

    Enum.uniq(snippets ++ inline ++ plain)
  end

  defp text_references(text, names, inline?) do
    members =
      for [module_name | member] <- Regex.scan(@module_reference, text, capture: :all_but_first),
          inline? or member != [] or module_name == "ExAgent" or
            String.starts_with?(module_name, "ExAgent."),
          module = names[module_name] || unknown_qualified(module_name) do
        {module, List.first(member), parse_arity(Enum.at(member, 1)), []}
      end

    tasks =
      for [task, args] <- Regex.scan(@mix_task, text, capture: :all_but_first) do
        task = if task == "igniter.install exagent", do: "exagent.install", else: task
        flags = for [flag] <- Regex.scan(@switch, args, capture: :all_but_first), do: flag
        {names[task] || task, :task, nil, flags}
      end

    members ++ tasks
  end

  defp unknown_qualified("ExAgent." <> _ = name), do: name
  defp unknown_qualified(_), do: nil

  defp parse_arity(nil), do: nil
  defp parse_arity(arity), do: String.to_integer(arity)

  defp tier({module, nil, nil, []}, stable, public), do: module_tier(module, stable, public)

  defp tier({module, :task, nil, flags}, stable, public) do
    case module_tier(module, stable, public) do
      :stable ->
        candidate_flags =
          for key <- stable[module][:candidate_options] || [],
              do: key |> Atom.to_string() |> String.replace("_", "-")

        if Enum.any?(flags, &(&1 in candidate_flags)), do: :candidate, else: :stable

      tier ->
        tier
    end
  end

  defp tier({module, name, arity, opts}, stable, public) do
    tiers =
      case module_tier(module, stable, public) do
        :stable ->
          for {_, member, full_arity, details} <- stable[module][:api] || [],
              Atom.to_string(member) == name,
              is_nil(arity) or arity in (details[:arities] || [full_arity]),
              do: member_tier(details, opts)

        :candidate ->
          {_, entries} = public[module]

          for {{_, member, full_arity}, _, _, doc, details} <- entries,
              doc != :hidden,
              Atom.to_string(member) == name,
              is_nil(arity) or arity in (full_arity - Map.get(details, :defaults, 0))..full_arity,
              do: :candidate

        :unknown ->
          []
      end

    cond do
      :candidate in tiers -> :candidate
      :stable in tiers -> :stable
      true -> :unknown
    end
  end

  defp member_tier(details, opts) do
    candidate_opts = details[:candidate_options] || []
    if Enum.any?(opts, &(&1 in candidate_opts)), do: :candidate, else: details[:stability]
  end

  defp module_tier(module, stable, public) do
    cond do
      Map.has_key?(stable, module) -> :stable
      match?({:candidate, _}, public[module]) -> :candidate
      true -> :unknown
    end
  end

  defp format({module, nil, nil, []}), do: inspect(module)

  defp format({module, :task, nil, _flags}) when is_atom(module),
    do: "mix " <> Mix.Task.task_name(module)

  defp format({task, :task, nil, _flags}), do: "mix " <> task
  defp format({module, name, nil, []}), do: "#{inspect(module)}.#{name}"
  defp format({module, name, arity, []}), do: "#{inspect(module)}.#{name}/#{arity}"

  defp format({module, name, arity, opts}),
    do: "#{inspect(module)}.#{name}/#{arity} with #{inspect(opts)}"
end
