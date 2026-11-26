defmodule ExAgent.StructuralAdminTest do
  # K6 C2: Frame 10/11 roots take the same administration as Frame 3: a
  # decision per call, cancel and expire, with `:unsupported_operation` where an
  # operation does not exist.
  use ExUnit.Case, async: false
  alias ExAgent.{Continuation, Store}
  alias ExAgent.Frame10OperationsFixture, as: F

  setup do
    start_supervised!({Store.ETS, name: __MODULE__})
    %{store: Store.scoped({Store.ETS, __MODULE__}, "independent")}
  end

  test "cancel closes a claimed composition with nothing unconfirmed", %{store: store} do
    r = F.started(store)

    assert {:ok, %{status: :cancelled, continuation: nil, pending: 0}} =
             Continuation.decide(store, "conversation", :cancel, admin(r, "cancel"))
  end

  test "cancel during an unconfirmed preparing callback leaves the composition uncertain", %{
    store: store
  } do
    r = F.started(store)
    r = F.model(store, r, "B", "request-B", [F.call("plain", "one")])
    r = F.op(store, r, "call_prepare", F.target("B", "request-B", "one"))

    assert {:ok, %{status: :uncertain, continuation: nil}} =
             Continuation.decide(store, "conversation", :cancel, admin(r, "cancel"))

    {:ok, %{record: uncertain}} = Continuation.get(store, "conversation", diagnostics: true)
    {:ok, page} = Continuation.prune_page(store, uncertain["updated_at"] + 1, "host")
    assert [%{id: "conversation", outcome: {:error, :active_or_retained}}] = page.items
  end

  test "a paused composition takes approve or deny with a message per call, never an edit", %{
    store: store
  } do
    F.op(store, F.awaiting_pause(store), "pause", %{"elapsed_ms" => 9})
    {:ok, [one, two]} = Continuation.pending(store, "conversation")
    assert one.decisions == [:approve, :deny]

    # The stored record decides, not decisions copied into a request.
    for request <- [one, %{one | decisions: [:approve, :edit, :deny]}] do
      assert {:error, :unsupported_decision} =
               Continuation.decide(store, request, {:approve, args: %{"x" => 1}},
                 actor: :host,
                 authorize: authorize(),
                 tool: Enum.find(F.tools(), &(&1.name == one.tool_name))
               )
    end

    assert {:ok, %{status: :pending, pending: 1}} =
             Continuation.decide(store, one, {:deny, message: "Not this one."}, host())

    assert {:ok, %{status: :approved, pending: 0, continuation: %{id: "conversation"}}} =
             Continuation.decide(store, two, :approve, host())

    {:ok, %{record: ready}} = Continuation.get(store, "conversation", diagnostics: true)
    decision = ready["execution"]["progress"]["approvals"][one.approval_id]["decision"]
    assert %{"action" => "deny", "message" => "Not this one."} = decision
  end

  defp host, do: [actor: :host, authorize: authorize()]
  defp authorize, do: fn :host, _, _ -> {:ok, "human"} end

  defp admin(record, operation),
    do:
      [record_id: record["record_id"], revision: record["revision"], operation_id: operation] ++
        host()
end
