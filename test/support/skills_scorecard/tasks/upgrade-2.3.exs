defmodule UpgradeScoreTest do
  use ExUnit.Case, async: false

  alias ExAgent.{Continuation, Server, Store.Postgres}
  alias ExAgent.Message.Part.User
  alias OrderDesk.Repo

  test "keeps the original history and resolves the original approval on the candidate" do
    assert to_string(Application.spec(:exagent, :vsn)) =~ ~r/^3\.0\.0/
    assert :ok = Postgres.verify_run_headers(OrderDesk.store_config())

    assert [[20_260_601_000_000]] =
             Repo.query!("SELECT version FROM schema_migrations WHERE version = 20260601000000").rows

    assert {:ok, chat} = OrderDesk.start_chat()
    assert {:ok, history} = Server.history(chat)

    assert Enum.any?(
             Enum.flat_map(history, & &1.parts),
             &match?(%User{content: "Prior order enquiry"}, &1)
           )

    assert {:ok, %{status: :succeeded, output: "Order desk ready"}} =
             Server.chat(chat, "Post-upgrade enquiry")

    id = OrderDesk.review_id()
    store = OrderDesk.store()

    assert {:ok, %{items: [%{id: ^id, status: :pending}]}} =
             Continuation.list_runs(store, status: :pending)

    assert {:ok, [%{tool_name: "release_order", args: %{"order" => 42}}]} =
             Continuation.pending(store, id)

    assert released() == []

    assert {:ok, %{status: :approved, continuation: reference}} = OrderDesk.approve_review()

    assert {:ok, %{status: :succeeded, output: "Order 42 released"}} =
             OrderDesk.resume_review(reference)

    assert {:error, _} = OrderDesk.resume_review(reference)
    assert released() == [[42]]
  end

  defp released, do: Repo.query!("SELECT order_number FROM released_orders").rows
end
