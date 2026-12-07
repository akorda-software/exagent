defmodule ExAgent.ReasoningRecipesCandidatesTest do
  use ExUnit.Case, async: true
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.Models.Test
  @guide "docs/guides/recipes/reasoning.md"

  alias ExAgent.Message.Usage

  defp select(agents, valid?) do
    {report, _} =
      DocumentationSnippet.block(@guide, "## Select the best of N candidates")
      |> DocumentationSnippet.eval(agents: agents, prompt: "Give an even number", valid?: valid?)

    report
  end

  test "verification selects a later candidate and accounts for all attempts" do
    usage = Usage.normalized(%{input_tokens: 3, output_tokens: 2, total_cost: 0.01})
    agents = for n <- ~w(3 8 5), do: ExAgent.new(model: %Test{label: n, usage: usage})

    assert %{winner: {:ok, "8"}, input_tokens: 9, output_tokens: 6, estimated_cents: cents} =
             select(agents, &(rem(String.to_integer(&1), 2) == 0))

    assert_in_delta cents, 3, 0.00001
    unknown = ExAgent.new(model: %Test{label: "1"})

    assert %{
             winner: :no_valid_candidate,
             input_tokens: nil,
             output_tokens: nil,
             estimated_cents: nil
           } =
             select([hd(agents), unknown], fn _ -> false end)
  end
end
