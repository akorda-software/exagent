defmodule ExAgent.APIStabilityTest do
  use ExUnit.Case, async: true

  test "every public library module declares its API stability in its docs" do
    lib_path = Path.expand("lib") <> "/"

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
      assert %{"en" => text} = doc

      label = "**Stability — #{stability |> Atom.to_string() |> String.capitalize()}.**"

      labels =
        text |> String.split("\n") |> Enum.filter(&String.starts_with?(&1, "**Stability — "))

      assert labels == [label], "#{inspect(module)} must display its #{stability} stability label"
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
