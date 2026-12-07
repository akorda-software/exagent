defmodule ExAgent.ReasoningRecipesTreeTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Models.Test, Store}
  alias ExAgent.Test.DocumentationSnippet

  test "only feasible branches expand at the next level" do
    start_supervised!({Store.ETS, name: __MODULE__})
    ref = %{"id" => "search", "version" => "1"}

    continuation = %{
      store: Store.scoped({Store.ETS, __MODULE__}, "search"),
      id: "case",
      policy: ref,
      durability: :ephemeral,
      expires_at: nil,
      lease_ms: 30_000
    }

    propose = fn messages, _ ->
      content =
        Enum.find_value(ExAgent.Message.parts(messages), fn
          %ExAgent.Message.Part.User{content: text} -> text
          _ -> nil
        end)

      %{"state" => parent, "branch" => branch} = Jason.decode!(content)
      parent <> "/" <> branch
    end

    template = %{
      id: "expand",
      agent: ExAgent.new(model: %Test{script: [propose]}),
      definition: ref,
      policy: ref,
      model_ref: ref,
      output_ref: ref,
      model_codec: %{
        dump: fn m -> {:ok, %{"index" => m.index}} end,
        load: fn m, %{"index" => i} -> {:ok, %{m | index: i}} end
      }
    }

    evaluate = fn path ->
      if String.starts_with?(path, "root/alternative"), do: :invalid, else: {:ok, byte_size(path)}
    end

    snippet =
      DocumentationSnippet.block(
        "docs/guides/recipes/reasoning.md",
        "## Search a small tree with a Flow"
      )

    assert {{:ok, ["root/direct/direct", "root/direct/alternative"], [one, two]}, _} =
             DocumentationSnippet.eval(snippet,
               template: template,
               continuation: continuation,
               root: "root",
               evaluate: evaluate
             )

    assert one.request_count == 2 and two.request_count == 2
  end
end
