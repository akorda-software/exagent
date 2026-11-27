defmodule ExAgent.APIStabilityTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Exagent.Api.Manifest

  @root Path.expand("../..", __DIR__)

  test "every public library module declares its stability and appears in the design map" do
    lib_path = Path.join(@root, "lib") <> "/"
    tiers = design_tiers()

    modules =
      for module <- Application.spec(:exagent, :modules),
          source = List.to_string(module.module_info(:compile)[:source]),
          String.starts_with?(source, lib_path),
          {:docs_v1, _, _, _, doc, metadata, _} = Code.fetch_docs(module),
          doc != :hidden do
        {module, doc, metadata}
      end

    assert Enum.any?(modules, &match?({ExAgent, _, _}, &1))

    for {module, doc, metadata} <- modules do
      stability = metadata[:stability]
      assert stability in [:stable, :candidate], "#{inspect(module)} has no public API tier"
      name = design_name(module)

      assert for({^name, tier} <- tiers, do: tier) == [stability],
             "#{name} must appear once as #{stability} in design §3"

      assert %{"en" => text} = doc

      label = "**Stability — #{stability |> Atom.to_string() |> String.capitalize()}.**"

      labels =
        text |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "**Stability — "))

      assert labels == [label], "#{inspect(module)} must display its #{stability} stability label"
    end
  end

  test "function and callback stability overrides agree with design §3" do
    candidate_members =
      for module <- Application.spec(:exagent, :modules),
          {:docs_v1, _, _, _, module_doc, module_meta, entries} <- [Code.fetch_docs(module)],
          module_doc != :hidden,
          {{kind, name, arity}, _, _, doc, %{stability: tier}} <- entries,
          kind in [:function, :macro, :callback, :macrocallback] do
        member = "#{design_name(module)}.#{name}/#{arity}"

        assert module_meta[:stability] == :stable and tier == :candidate and is_map(doc),
               "#{member} must be a documented candidate override in a stable module"

        member
      end

    candidates_in_design =
      for {name, :candidate} <- design_tiers(),
          Regex.match?(~r/\.[^\/]+\/\d+$/, name),
          do: name

    assert Enum.sort(candidate_members) == Enum.sort(candidates_in_design)
  end

  test "the compiled public API matches the versioned manifest" do
    assert File.read(Path.join(@root, Manifest.path())) == {:ok, Manifest.render()},
           """
           The ExAgent API manifest has changed or is missing.
           Run mix exagent.api.manifest from the source checkout and review the diff.
           For an intentional contract change, update design §3 and the migration before accepting it.
           """
  end

  defp design_name(module) do
    case inspect(module) do
      "Mix.Tasks." <> _ -> "mix " <> Mix.Task.task_name(module)
      "ExAgent." <> name -> name
      name -> name
    end
  end

  test "ExDoc groups public modules by stability tier" do
    groups = Mix.Project.config()[:docs][:groups_for_modules]

    for {stability, group_name} <- [stable: "Stable API", candidate: "Candidate API"] do
      matching =
        for {name, matches?} <- groups, matches?.(%{stability: stability}), do: to_string(name)

      assert matching == [group_name]
    end
  end

  test "ExDoc annotates candidate functions and callbacks" do
    annotations = Mix.Project.config()[:docs][:annotations_for_docs]

    for kind <- [:function, :macro, :callback] do
      assert annotations.(%{kind: kind, stability: :candidate}) == ["candidate API"]
      assert annotations.(%{kind: kind}) == []
    end
  end

  defp design_tiers do
    design = File.read!(Path.join(@root, "docs/architecture/design.md"))
    [_, section] = String.split(design, "## 3. Mapa de módulos y estabilidad\n", parts: 2)
    [section, _] = String.split(section, "\n## 4.", parts: 2)

    for row <- String.split(section, "\n"),
        [_, _area, stable, candidate, ""] <- [String.split(row, "|")],
        {tier, column} <- [stable: stable, candidate: candidate],
        [_, name] <- Regex.scan(~r/`([^`]+)`/, column),
        do: {name, tier}
  end
end
