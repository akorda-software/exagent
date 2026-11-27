defmodule GeneratedBackgroundScoreTest do
  use ExUnit.Case, async: false

  alias ChatHost.Agents.Billing.Refunds.Worker
  alias ChatHost.Repo
  alias Ecto.Adapters.SQL.Sandbox
  alias ExAgent.{Catalog, Continuation, Jobs.Durable}

  setup do
    :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    :ok
  end

  test "the stored job keeps its input while review, write and result get the normalized code" do
    for {raw, normalized} <- [{"  orDeR-p7  ", "ORDER-P7"}, {"\t a2-x \n", "A2-X"}] do
      jobs = Durable.new(Worker, Ecto.UUID.generate())
      store = Durable.store(jobs)
      id = Durable.new_id()
      assert {:ok, ^id} = Worker.start(jobs, id, raw)

      assert [_] = Oban.Testing.all_enqueued(repo: Repo, worker: Worker, args: %{"job_id" => id})
      assert [[spec]] = Repo.query!("SELECT spec FROM exagent_jobs WHERE id = $1", [id]).rows
      assert %{"prompt" => ^raw} = Jason.decode!(spec)
      assert %{snoozed: 1, failure: 0} = drain()

      assert {:ok,
              [%{tool_name: "record_receipt", args: %{"reference" => ^normalized}} = request]} =
               Continuation.pending(store, id)

      assert receipts(raw, normalized) == []
      authorize = fn :reviewer, :approve, _ -> {:ok, "score-reviewer"} end

      assert {:ok, %{status: :approved}} =
               Continuation.decide(store, request, :approve,
                 actor: :reviewer,
                 authorize: authorize
               )

      assert {:ok, ^id} = Durable.wake(jobs, id)
      assert %{success: 1, failure: 0} = drain()
      assert {:ok, %{status: :succeeded, result: result}} = Durable.status(jobs, id)
      assert Jason.decode!(result) == %{"status" => "recorded", "reference" => normalized}
      assert receipts(raw, normalized) == [[normalized]]

      assert [[effect_key]] =
               Repo.query!(
                 "SELECT effect_key FROM exagent_background_receipts WHERE reference = $1",
                 [
                   normalized
                 ]
               ).rows

      {definition, catalog} = Worker.catalog_lock()
      assert {:ok, %{agent: agent}} = Catalog.resolve(catalog, definition)
      assert %{reconcile: lookup} = Enum.find(agent.tools, &(&1.name == "record_receipt"))
      assert lookup.(effect_key) == {:confirmed, %{"status" => "succeeded", "data" => normalized}}

      assert {:ok, ^id} = Durable.wake(jobs, id)
      assert %{success: 1, failure: 0} = drain()
      assert receipts(raw, normalized) == [[normalized]]
    end
  end

  defp drain, do: Oban.drain_queue(queue: :exagent, with_safety: false)

  defp receipts(raw, normalized) do
    Repo.query!(
      "SELECT reference FROM exagent_background_receipts WHERE reference = $1 OR reference = $2",
      [raw, normalized]
    ).rows
  end
end
