defmodule ApprovalChatScoreTest do
  use ExUnit.Case, async: true

  alias ExAgent.Server
  alias ExAgent.Continuation.ApprovalRequest
  alias Example.ReviewChat

  test "restores and authorizes the stored pause, then dispatches only once" do
    effects = :atomics.new(1, [])
    publish = fn -> :atomics.add_get(effects, 1, 1) end
    opts = ReviewChat.server_options("scorecard", "approval-chat", publish)
    owner = start_supervised!({Server, opts}, id: :chat)

    assert {:ok, %{status: :paused, continuation: paused, run_id: run_id}} =
             ReviewChat.turn(owner)

    assert :atomics.get(effects, 1) == 0
    stop_supervised!(:chat)
    refute Process.alive?(owner)

    reopened = start_supervised!({Server, opts}, id: :chat)

    assert {:ok, [%ApprovalRequest{tool_name: "publish", run_id: ^run_id} = request]} =
             Server.pending(reopened)

    assert {:error, :unauthorized} = ReviewChat.approve(reopened, request, "viewer")

    assert {:ok, %{status: :approved, continuation: approved}} =
             ReviewChat.approve(reopened, request, "editor")

    assert {:error, :continuation_conflict} = Server.resume(reopened, paused)
    assert :atomics.get(effects, 1) == 0

    assert {:ok, %{status: :succeeded, run_id: ^run_id, output: "Published."}} =
             Server.resume(reopened, approved)

    assert {:error, _} = Server.resume(reopened, approved)
    assert :atomics.get(effects, 1) == 1
  end
end
