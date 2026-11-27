# Run with MIX_ENV=test and ExAgent.TestRepo pointing to a private database.
alias ExAgent.{Retention, Store, TestRepo}
alias ExAgent.Server.Snapshot

{:ok, _repo} = TestRepo.start_link()
table = "retention_repro_#{System.unique_integer([:positive])}"
:ok = Store.Postgres.migrate(TestRepo, table)
store = Store.scoped({Store.Postgres, {TestRepo, table: table}}, "soak")

try do
  for i <- 1..3 do
    id = "thread-#{i}"
    :ok = Store.save_agent_snapshot(store, Snapshot.new(agent_id: id, history: []))
    {:ok, receipt} = Retention.erase(store, id, tombstone_ttl: 10)
    :deleted = receipt[:snapshot]
    :sealed = receipt[:tombstone]
    {:error, :not_found} = Store.load_agent_snapshot(store, id)
  end

  Process.sleep(100)

  %{rows: [[retained, expired]]} =
    TestRepo.query!("""
    SELECT count(*), count(*) FILTER (WHERE data LIKE 'sealed_until:%' AND
      CASE WHEN data LIKE 'sealed_until:%' THEN split_part(data, ':', 3)::bigint END
        <= floor(extract(epoch FROM clock_timestamp()) * 1000))
    FROM #{table}
    """)

  IO.inspect(%{remaining_rows: retained, expired_tombstones: expired})
after
  TestRepo.query!("DROP TABLE #{table}")
end
