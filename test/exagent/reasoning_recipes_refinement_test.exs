defmodule ExAgent.ReasoningRecipesRefinementTest do
  use ExUnit.Case, async: true
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.Models.Test
  @guide "docs/guides/recipes/reasoning.md"

  defp review(writer, reviewer) do
    {result, _} =
      DocumentationSnippet.block(@guide, "## Refine an answer with a Judge")
      |> DocumentationSnippet.eval(
        writer: writer,
        reviewer: reviewer,
        prompt: "Tell the customer their replacement ships within two business days."
      )

    result
  end

  test "the writer sees the critique and the reviewer accepts the revised answer" do
    writer = %Test{
      script: [
        "Your replacement is on its way.",
        fn messages, _ ->
          assert inspect(messages) =~ "include the shipping deadline"
          "It ships within two business days."
        end
      ]
    }

    reviewer = %Test{
      script: [
        fn messages, _ ->
          accepted? =
            Enum.any?(messages, fn message ->
              Enum.any?(message.parts, fn
                %ExAgent.Message.Part.User{content: text} ->
                  String.ends_with?(
                    text,
                    "<answer>\nIt ships within two business days.\n</answer>"
                  )

                _ ->
                  false
              end)
            end)

          if accepted?, do: "PASS", else: "FAIL include the shipping deadline"
        end
      ]
    }

    assert {:ok, %{output: "It ships within two business days.", request_count: 4}} =
             review(writer, reviewer)
  end

  test "two corrections bound an always-failing review" do
    assert {:unverified, "third draft",
            %{reason: {:output_retries_exhausted, _}, partial: %{output: nil, request_count: 6}}} =
             review(
               %Test{script: ["first draft", "second draft", "third draft"]},
               %Test{label: "FAIL include the shipping deadline"}
             )
  end
end
