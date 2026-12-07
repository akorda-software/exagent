defmodule ExAgent.ReasoningRecipesTurnTest do
  use ExUnit.Case, async: true
  alias ExAgent.{Compaction, Message}
  alias ExAgent.Message.Part
  alias ExAgent.Models.Test
  alias ExAgent.Test.DocumentationSnippet

  defmodule ObserveProjection do
    use ExAgent.Capability
    defstruct [:owner]

    @impl true
    def before_model_request(cap, req, _ctx) do
      for %Part.ToolReturn{content: content} <- Message.parts(req.messages),
          do: send(cap.owner, {:projection, content})

      {:ok, req}
    end
  end

  setup_all do
    snippet =
      DocumentationSnippet.block(
        "docs/guides/recipes/reasoning.md",
        "## Restrict the next answer to observed tool values"
      )

    {{:module, recipe, _, _}, _} = DocumentationSnippet.eval(snippet)
    {:ok, recipe: recipe}
  end

  test "the latest confirmed receipt supplies the native enum after compaction clears its projection",
       %{recipe: recipe} do
    codes = ["beta", "alpha"]

    receipt = %Part.ToolReturn{
      tool_call_id: "lookup",
      tool_name: "seen_codes",
      content: %{"codes" => codes, "padding" => String.duplicate("x", 1000)}
    }

    call = %Part.ToolCall{tool_call_id: "lookup", tool_name: "seen_codes", args: %{}}

    history = [
      Message.new_request([%Part.User{content: "look up"}]),
      Message.new_response([call], finish_reason: :tool_calls),
      Message.new_request([receipt]),
      Message.new_response([%Part.Text{content: "Lookup complete."}], finish_reason: :stop)
    ]

    cap = Compaction.capability(Compaction.ClearToolResults, threshold_tokens: 0, keep_recent: 0)
    owner = self()

    model = %Test{
      profile: %{ExAgent.Model.profile(%Test{}) | supports_json_schema_output: true},
      script: [
        fn messages, params ->
          send(owner, {:selector, Message.parts(messages), params})
          ~s({"code":"alpha"})
        end
      ]
    }

    tool =
      ExAgent.Tool.new(
        name: "seen_codes",
        takes_ctx: false,
        call: fn _ -> {:ok, receipt.content} end
      )

    root =
      ExAgent.new(
        model: %Test{script: [{:tool_calls, [call]}]},
        tools: [tool],
        capabilities: [cap, %ObserveProjection{owner: owner}, recipe.new(model)]
      )

    assert {:ok, %{output: output, request_count: 2, tool_calls: 1}} =
             ExAgent.run(root, "Look up codes, choose the alphabetically first.")

    assert Jason.decode!(output) == %{"code" => "alpha"}
    assert_received {:projection, "[Earlier tool result cleared]"}

    assert_received {:selector, [%Part.User{content: "Choose the alphabetically first code."}],
                     %{
                       output_mode: :native,
                       output_tools: [],
                       output_object: %{json_schema: schema}
                     }}

    assert %{"properties" => %{"code" => %{"enum" => ^codes}}} =
             Jason.decode!(Jason.encode!(schema))

    failed = history ++ [Message.new_request([%{receipt | status: :tool_error}])]

    assert {:error,
            %{
              reason:
                {:capability_failed, MyApp.ObservedCodes, :before_model_request,
                 :missing_confirmed_codes}
            }} = ExAgent.run(root, "Choose", message_history: failed)
  end

  test "a selector with a tool-only profile sends the enum on its output tool", %{recipe: recipe} do
    model = %Test{
      script: [
        fn _, params ->
          %{output_mode: :tool, output_tools: [tool]} = params

          %{"enum" => ["alpha"]} =
            Jason.decode!(Jason.encode!(tool.parameters_json_schema))["properties"]["code"]

          {:tool_calls,
           [
             %Part.ToolCall{
               tool_call_id: "final",
               tool_name: tool.name,
               args: %{"code" => "alpha"}
             }
           ]}
        end
      ]
    }

    schema = %{
      type: "object",
      properties: %{code: %{type: "string", enum: ["alpha"]}},
      required: ["code"]
    }

    selector = recipe.new(model).selector.(schema)
    assert {:ok, %{output: %{"code" => "alpha"}}} = ExAgent.run(selector, "Choose a code.")
  end
end
