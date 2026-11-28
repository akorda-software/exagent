defmodule ExAgent.UsageRulesStabilityTest do
  use ExUnit.Case, async: true

  alias ExAgent.Test.APIContract

  @root Path.expand("../..", __DIR__)
  @elixir_block ~r/^(?:(\*\*Candidate API\.\*\*)[^\n]*\n\n)?```elixir[^\S\n]*\n(.*?)^```[^\S\n]*$/ms
  @inline ~r/`([^`]+)`(?:\s+(\(candidate\)))?/
  @module_reference ~r/(?<![\w\/.])([A-Z]\w*(?:\.[A-Z]\w*)*)(?:\.([a-z_]\w*[!?]?)(?:\/(\d+))?)?/
  @mix_task ~r/\bmix (exagent(?:\.[a-z][\w]*)+|igniter\.install exagent)\b([^\n]*)/
  @switch ~r/(?<![\w-])--([a-zA-Z][\w-]*)/

  setup_all do
    {manifest, _} = Code.eval_file(Path.join(@root, "priv/api-stability.exs"))
    stable = Map.new(manifest[:modules])
    public = public_modules()
    %{contract: {stable, public, reference_names(Map.keys(public))}}
  end

  test "usage rules and synced skills mark references outside the stable API", %{
    contract: contract
  } do
    skills = Path.wildcard(Path.join(@root, "usage-rules/skills/*/SKILL.md"))
    assert skills != []

    failures =
      for path <- [Path.join(@root, "usage-rules.md") | skills],
          failure <- reference_failures(File.read!(path), contract) do
        "#{Path.relative_to(path, @root)}: #{failure}"
      end

    assert failures == [],
           "Use stable API or mark the candidate reference or example:\n" <>
             Enum.join(failures, "\n")
  end

  test "the probe rejects unknown Mix switches even on marked commands", %{contract: contract} do
    assert reference_failures("Run `mix exagent.install --bogus-switch`.", contract) ==
             ["mix exagent.install --bogus-switch is unknown (unmarked)"]

    assert reference_failures("Run `mix exagent.install --no-model` (candidate).", contract) ==
             ["mix exagent.install --no-model is unknown (marked candidate)"]

    assert reference_failures("```sh\nmix exagent.gen.approvals --bogus-switch\n```", contract) ==
             ["mix exagent.gen.approvals --bogus-switch is unknown (unmarked)"]

    assert reference_failures("Run `mix exagent.qualify --bogus-switch` (candidate).", contract) ==
             ["mix exagent.qualify --bogus-switch is unknown (marked candidate)"]

    assert reference_failures("Run `mix igniter.install exagent --no-auth --yes`.", contract) ==
             []
  end

  test "the probe rejects unknown options in Elixir examples and inline calls", %{
    contract: contract
  } do
    call = "ExAgent.Eval.run(suite, target, bogus_option: 1)"
    diagnostic = "ExAgent.Eval.run/3 with [:bogus_option] is unknown"

    assert reference_failures("```elixir\n#{call}\n```", contract) ==
             [diagnostic <> " (unmarked)"]

    assert reference_failures("Use `#{call}` (candidate).", contract) ==
             [diagnostic <> " (marked candidate)"]

    chat = ~s|Server.chat(server, "Hi", observability: config, bogus_option: 1)|

    assert reference_failures("Use `#{chat}` (candidate).", contract) ==
             [
               "ExAgent.Server.chat/3 with [:observability, :bogus_option] is unknown (marked candidate)"
             ]

    assert reference_failures("`Eval.run(suite, target, evaluators: [score])`", contract) == []

    assert reference_failures("`Server.regenerate(server, queue: false)`", contract) ==
             ["ExAgent.Server.regenerate/2 with [:queue] is unknown (unmarked)"]

    assert reference_failures(
             "`Continuation.decide(store, id, :approve, actor: actor, revision: revision)`",
             contract
           ) == []
  end

  test "the probe still requires candidate option and switch annotations", %{contract: contract} do
    call = "Eval.tool_called(\"memo\", step: \"review\")"
    command = "mix exagent.doctor --base-url URL"

    assert reference_failures("Use `#{call}`.", contract) ==
             ["ExAgent.Eval.tool_called/2 with [:step] is candidate (unmarked)"]

    assert reference_failures("Use `#{command}`.", contract) ==
             ["mix exagent.doctor --base-url is candidate (unmarked)"]

    assert reference_failures("Use `#{call}` (candidate).", contract) == []
    assert reference_failures("Use `#{command}` (candidate).", contract) == []

    assert reference_failures("```sh\nmix exagent.qualify\n```", contract) ==
             ["mix exagent.qualify is candidate (unmarked)"]
  end

  test "the option probe is limited to visible top-level keyword literals", %{contract: contract} do
    # Values supplied by variables or nested inside an option are outside the probe.
    assert reference_failures("`Eval.run(suite, target, opts)`", contract) == []

    assert reference_failures("`Eval.run(suite, target, run_opts: [bogus_option: 1])`", contract) ==
             []
  end

  defp reference_failures(markdown, {stable, public, names}) do
    for {ref, annotation} <- references(markdown, names),
        tier = tier(ref, stable, public),
        not covered?(tier, annotation) do
      "#{format(ref)} is #{tier}" <>
        if(annotation, do: " (marked candidate)", else: " (unmarked)")
    end
  end

  defp covered?(:stable, annotation), do: annotation != :reference
  defp covered?(:candidate, annotation), do: annotation in [:reference, :example]
  defp covered?(:unknown, _annotation), do: false

  defp public_modules do
    for module <- Application.spec(:exagent, :modules),
        {:docs_v1, _, _, _, doc, %{stability: _} = metadata, entries} <- [Code.fetch_docs(module)],
        doc != :hidden,
        into: %{},
        do: {module, {metadata, entries}}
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
          ref <- inline_references(text, names),
          do: {ref, if(mark == ["(candidate)"], do: :reference)}

    plain =
      for ref <- text_references(Regex.replace(@inline, prose, " "), names, false),
          do: {ref, nil}

    Enum.uniq(snippets ++ inline ++ plain)
  end

  defp inline_references(text, names) do
    references = text_references(text, names, true)

    case Code.string_to_quoted(text, emit_warnings: false) do
      {:ok, ast} ->
        calls =
          for {module, name, arity, [_ | _] = opts} <- APIContract.references(ast, names),
              do: {module, Atom.to_string(name), arity, opts}

        members = MapSet.new(calls, fn {module, name, _, _} -> {module, name} end)

        calls ++
          Enum.reject(references, fn {module, name, _, _} ->
            MapSet.member?(members, {module, name})
          end)

      {:error, _} ->
        references
    end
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
        metadata = stable[module]
        candidates = get_in(metadata, [:options, :candidate_options])
        switch_tier(module, flags, metadata[:mix_switches], candidates, :stable)

      :candidate ->
        {metadata, _} = public[module]

        switch_tier(
          module,
          flags,
          metadata[:mix_switches],
          metadata[:candidate_options],
          :candidate
        )

      :unknown ->
        :unknown
    end
  end

  defp tier({module, name, arity, opts}, stable, public) do
    tiers =
      case module_tier(module, stable, public) do
        :stable ->
          for {_, member, full_arity, details} <- stable[module][:api] || [],
              Atom.to_string(member) == name,
              is_nil(arity) or arity in (details[:arities] || [full_arity]),
              do: member_tier(details, if(arity == full_arity, do: opts, else: []))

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

  defp switch_tier(module, flags, declared, candidates, stability) do
    switches = (declared || []) ++ igniter_switches(module)
    keys = Enum.map(flags, &switch_key(&1, switches))

    cond do
      nil in keys -> :unknown
      Enum.any?(keys, &(&1 in (candidates || []))) -> :candidate
      true -> stability
    end
  end

  defp switch_key(flag, switches) do
    Enum.find_value(switches, fn {key, type} ->
      name = key |> Atom.to_string() |> String.replace("_", "-")
      if flag == name or (flag == "no-" <> name and :boolean in List.wrap(type)), do: key
    end)
  end

  defp igniter_switches(module) do
    # Igniter supplies shared switches to its tasks alongside each task's schema.
    attributes = module.module_info(:attributes)

    if Enum.any?(Keyword.get_values(attributes, :behaviour), &(Igniter.Mix.Task in &1)),
      do: Igniter.Mix.Task.Info.global_options()[:switches],
      else: []
  end

  defp member_tier(details, opts) do
    schema = details[:validated_options]
    candidate_opts = details[:candidate_options] || []

    cond do
      schema && Enum.uniq(opts) -- option_keys(schema) != [] -> :unknown
      Enum.any?(opts, &(&1 in candidate_opts)) -> :candidate
      true -> details[:stability]
    end
  end

  defp option_keys(schema) do
    Enum.flat_map(schema, fn
      {key, _, _, _} -> [key]
      {_profile, options} -> option_keys(options)
    end)
  end

  defp module_tier(module, stable, public) do
    cond do
      Map.has_key?(stable, module) -> :stable
      match?({%{stability: :candidate}, _}, public[module]) -> :candidate
      true -> :unknown
    end
  end

  defp format({module, nil, nil, []}), do: inspect(module)

  defp format({module, :task, nil, flags}) when is_atom(module),
    do: format({Mix.Task.task_name(module), :task, nil, flags})

  defp format({task, :task, nil, flags}),
    do: "mix " <> task <> Enum.map_join(flags, "", &(" --" <> &1))

  defp format({module, name, nil, []}), do: "#{inspect(module)}.#{name}"
  defp format({module, name, arity, []}), do: "#{inspect(module)}.#{name}/#{arity}"

  defp format({module, name, arity, opts}),
    do: "#{inspect(module)}.#{name}/#{arity} with #{inspect(opts)}"
end
