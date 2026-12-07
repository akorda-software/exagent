defmodule ExAgent.ReasoningRecipesRouterTest do
  use ExUnit.Case, async: true
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.Models.Test
  @guide "docs/guides/recipes/reasoning.md"

  defp route(label) do
    routes = %{
      "LOOKUP" => ExAgent.new(model: %Test{label: "found"}),
      "SEARCH" => ExAgent.new(model: %Test{label: "solved"})
    }

    {result, _} =
      DocumentationSnippet.block(@guide, "## Route by task")
      |> DocumentationSnippet.eval(
        router_model: %Test{label: label},
        routes: routes,
        prompt: "Consulta el registro"
      )

    result
  end

  test "only the selected agent runs and invalid labels fail before dispatch" do
    for {label, answer} <- [{"LOOKUP", "found"}, {"SEARCH", "solved"}] do
      assert {:ok, %{output: ^label, request_count: 1}, %{output: ^answer, request_count: 1}} =
               route(label)
    end

    assert :error = route("UNDECLARED")
  end
end
