defmodule ExAgent.APIStabilityTest do
  use ExUnit.Case, async: true

  test "every public library module declares its stability and appears in the design map" do
    lib_path = Path.expand("lib") <> "/"
    design = File.read!(Path.expand("../../docs/architecture/design.md", __DIR__))
    [_, section] = String.split(design, "## 3. Mapa de módulos y estabilidad\n", parts: 2)
    [section, _] = String.split(section, "\n## 4.", parts: 2)

    tiers =
      for row <- String.split(section, "\n"),
          [_, _area, stable, candidate, ""] <- [String.split(row, "|")],
          {tier, column} <- [stable: stable, candidate: candidate],
          [_, name] <- Regex.scan(~r/`([^`]+)`/, column),
          do: {name, tier}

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
end
