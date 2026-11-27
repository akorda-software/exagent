defmodule GeneratedChatScoreTest do
  use ChatHostWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias ChatHost.{Agents, Chat}
  alias ExAgent.{Conversations, Models.Test}
  alias ExAgent.Message.Part.{ToolCall, ToolReturn}

  setup :register_and_log_in_user

  test "the additional chat tool handles valid and invalid distances", %{conn: conn, scope: scope} do
    script = fn input, id ->
      {:tool_calls,
       [%ToolCall{tool_name: "delivery_quote", tool_call_id: id, args: %{"kilometres" => input}}]}
    end

    model = %Test{script: [script.(17, "route"), &quote_text/2]}
    Application.put_env(:chat_host, :chat_model, model)
    on_exit(fn -> Application.delete_env(:chat_host, :chat_model) end)

    {:ok, _index, _} = live(conn, "/chat")
    row = Chat.create(scope)
    namespace = Agents.namespace(scope)
    on_exit(fn -> Conversations.stop(Agents.Conversations, {namespace, row.id}) end)
    {:ok, view, _} = live(conn, "/chat/#{row.id}")
    render_hook(view, "restore-admission")
    render_hook(view, "prepare-admission")
    assert_reply(view, %{admission: admission})
    render_hook(view, "send", Map.put(admission, :prompt, "Quote 17 kilometres"))
    assert eventually(fn -> has_element?(view, "#messages p", "Quote 805 cents") end)

    agent = Agents.server_options({namespace, row.id})[:agent]
    assert Enum.any?(agent.tools, &(&1.name == "review_note" and &1.requires_approval))
    assert Enum.any?(agent.tools, &(&1.name == "delivery_quote" and &1.effect == :read))

    for {input, expected} <- [
          {0, {:succeeded, %{"cents" => 125}}},
          {-1, :tool_error},
          {"3", :tool_error}
        ] do
      test_model = %Test{script: [script.(input, "validate"), "done"]}

      assert {:ok, %{status: :succeeded, new_messages: messages}} =
               ExAgent.run(%{agent | model: test_model}, "Check input")

      assert %ToolReturn{status: status, content: content} = find_quote(messages)

      case expected do
        {:succeeded, expected_content} ->
          assert {status, content} == {:succeeded, expected_content}

        :tool_error ->
          assert status in [:validation_error, :tool_error]
      end
    end
  end

  defp quote_text(messages, _params) do
    %ToolReturn{status: :succeeded, content: %{"cents" => cents}} = find_quote(messages)
    "Quote #{cents} cents"
  end

  defp find_quote(messages) do
    messages
    |> Enum.flat_map(& &1.parts)
    |> Enum.find(&match?(%ToolReturn{tool_name: "delivery_quote"}, &1))
  end

  defp eventually(check, attempts \\ 200)
  defp eventually(check, 0), do: check.()

  defp eventually(check, attempts) do
    if check.() do
      true
    else
      Process.sleep(10)
      eventually(check, attempts - 1)
    end
  end
end
