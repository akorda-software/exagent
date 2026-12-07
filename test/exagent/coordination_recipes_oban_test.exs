defmodule ExAgent.CoordinationRecipesObanTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias ExAgent.Coordination.Actors.Calendar
  alias ExAgent.Test.DocumentationSnippet
  alias ExAgent.TestRepo

  @moduletag :postgres

  defmodule Repo do
    use Ecto.Repo, otp_app: :exagent, adapter: Ecto.Adapters.Postgres
  end

  defmodule Migration do
    use Ecto.Migration
    def up, do: Oban.Migration.up(prefix: prefix())
  end

  setup do
    saved = Application.fetch_env(:elixir, :time_zone_database)
    Application.put_env(:elixir, :time_zone_database, Tz.TimeZoneDatabase)

    on_exit(fn ->
      case saved do
        {:ok, db} -> Application.put_env(:elixir, :time_zone_database, db)
        :error -> Application.delete_env(:elixir, :time_zone_database)
      end
    end)

    schema = "oban_calendar_#{System.unique_integer([:positive])}"
    TestRepo.query!("CREATE SCHEMA #{schema}")
    on_exit(fn -> TestRepo.query!("DROP SCHEMA #{schema} CASCADE") end)

    opts =
      Keyword.take(TestRepo.config(), [
        :socket_dir,
        :hostname,
        :port,
        :database,
        :username,
        :password
      ])

    start_supervised!({Repo, opts ++ [parameters: [search_path: schema], log: false]})
    :ok = Ecto.Migrator.up(Repo, 1, Migration, prefix: schema, log: false)

    start_supervised!(
      {Oban, repo: Repo, prefix: schema, testing: :manual, notifier: Oban.Notifiers.Isolated}
    )

    %{schema: schema}
  end

  defp pending(schema) do
    Repo.all(from(j in Oban.Job, where: j.state in ~w(available scheduled executing retryable)),
      prefix: schema
    )
  end

  test "an early or overdue fire leaves one later successor, including on a repeated insert", %{
    schema: schema
  } do
    snippet =
      DocumentationSnippet.block(
        "docs/guides/recipes/coordination-actors.md",
        "## Durable calendar work with Oban"
      )

    {{:ok, %Oban.Job{conflict?: false} = first}, _} = DocumentationSnippet.eval(snippet)
    worker = Module.concat([DigestWorker])
    assert [first_pending] = pending(schema)
    assert first_pending.id == first.id
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :digests, with_scheduled: true)
    assert [%Oban.Job{state: "scheduled"} = next] = pending(schema)
    assert DateTime.after?(next.scheduled_at, first.scheduled_at)

    assert next.args["fire_at"] ==
             DateTime.to_iso8601(DateTime.truncate(next.scheduled_at, :second))

    assert :ok = worker.perform(first)
    assert [same] = pending(schema)
    assert same.id == next.id

    Repo.delete_all(Oban.Job, prefix: schema)
    yesterday = DateTime.utc_now(:second) |> DateTime.add(-86_400)
    overdue = Map.put(first.args, "fire_at", DateTime.to_iso8601(yesterday))
    assert {:ok, _} = overdue |> worker.new(scheduled_at: yesterday) |> Oban.insert()
    now = DateTime.utc_now()
    assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :digests, with_scheduled: now)
    assert [later] = pending(schema)
    assert DateTime.after?(later.scheduled_at, now)

    calendar = Calendar.new(fold: :first, clock: fn -> ~U[2026-03-28 23:00:00Z] end)
    changeset = worker.next(Map.delete(first.args, "fire_at"), calendar)
    assert changeset.changes.args["fire_at"] == "2026-03-29T01:00:00Z"
    assert changeset.changes.unique.keys == [:tenant, :fire_at]
    assert changeset.changes.unique.period == :infinity
  end
end
