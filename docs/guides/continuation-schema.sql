-- Application-owned migration template. Never executed by ExAgent startup.
-- Use the same selected table for snapshots and atomic record envelopes.
-- Existing installations with this schema need no second authoritative table.
-- For paginated snapshot headers, also apply Store.Postgres.migration_sql(:up,
-- version: 2) to this table. That migration derives headers for existing rows.
-- To opt into segmented writes, also apply migration_sql(:up, version: 3)
-- and set segments: true in the Store descriptor for all owners of the table.
-- Before C7 writes or run pages, apply migration_sql(:up, version: 4) after v2.
-- Backfill existing C7 rows with Store.Postgres.rebuild_run_headers(repo_config).
-- For a supervised recovery sweep, do the backfill with upgraded writers
-- and apply Store.Postgres.migration_sql(:up, version: 6) to the same table.
-- Configure a bare SQL identifier via {Repo, table: "exagent_snapshots"}; manage
-- schema/search_path and connection permissions in the application's Repo.
CREATE TABLE IF NOT EXISTS "exagent_snapshots" (
  key text PRIMARY KEY,
  data text NOT NULL,
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- With this schema data holds a snapshot or a C7 JSON record.
-- Atomic command revision, record lifetime ID, execution fence and operation
-- receipts live inside the envelope and change under SELECT ... FOR UPDATE.
-- The application must stop old writers before an explicit format migration.
-- The application owns SQL permissions, backups, restoration and deployment
-- validation. See docs/guides/durability-and-approvals.md for Store semantics;
-- installing the table alone does not validate database recovery behavior.
