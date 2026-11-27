defmodule MCPReviewScoreTest do
  use ExUnit.Case, async: true

  alias Example.MCPReview
  alias ExAgent.{MCP.Client, Server}
  alias ExAgent.Message.Part.ToolReturn

  @tag :tmp_dir
  test "requires an editor and restores only the approved principal", %{tmp_dir: root} do
    audit = Path.join(root, "calls")
    first = start_peer(audit, "tenant-notes")
    owner = start_chat(first)
    assert {:ok, %{status: :paused, continuation: paused}} = Server.chat(owner, "South door")

    assert {:ok, [%{tool_name: "create_note", args: %{"text" => "South door"}} = request]} =
             Server.pending(owner)

    assert {:error, :unauthorized} = MCPReview.approve(owner, request, "guest")
    refute File.exists?(audit)

    assert {:ok, %{status: :approved, continuation: approved}} =
             MCPReview.approve(owner, request, "editor")

    assert approved != paused
    refute File.exists?(audit)
    stop_supervised!(:chat)
    stop_supervised!(:peer)

    wrong = start_peer(audit, "another-tenant")

    case start_supervised({Server, MCPReview.server_options("notes", "conversation", wrong)},
           id: :chat
         ) do
      {:ok, chat} ->
        assert {:error, _} = Server.resume(chat, approved)
        stop_supervised!(:chat)

      {:error, {{:restore_failed, _}, _}} ->
        :ok
    end

    refute File.exists?(audit)
    stop_supervised!(:peer)

    current = start_peer(audit, "tenant-notes")
    restored = start_chat(current)

    assert {:ok, %{status: :succeeded, output: "note: South door", new_messages: messages}} =
             Server.resume(restored, approved)

    assert [%ToolReturn{status: :succeeded, content: %{"text" => "South door"}}] =
             for(
               message <- messages,
               %ToolReturn{tool_name: "create_note"} = part <- message.parts,
               do: part
             )

    assert {:error, _} = Server.resume(restored, approved)
    assert File.read!(audit) == ~s("South door"\n)
  end

  defp start_peer(audit, principal) do
    python = System.find_executable("python3")
    args = [Path.expand("priv/note_peer.py"), audit]
    opts = MCPReview.client_options(python, args, "scorecard-peer", principal)
    start_supervised!({Client, opts}, id: :peer)
  end

  defp start_chat(client),
    do:
      start_supervised!({Server, MCPReview.server_options("notes", "conversation", client)},
        id: :chat
      )
end
