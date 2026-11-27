defmodule ExAgent.Jobs.Durable.Schema do
  @moduledoc false

  # Durable IDs encode eight expiry bytes followed by the admission nonce.
  # Index the nonce in existing receipts too, including pruned tombstones.
  @job_nonce "substring(decode(translate(substring(id from 5), '-_', '+/'), 'base64') from 9)"

  # A queue row may be pruned independently of the C7 record. This small
  # admission receipt outlives both Oban retries and a Server process.
  def migration_sql do
    """
    DO $jobs$
    BEGIN
      CREATE TABLE IF NOT EXISTS exagent_jobs (
        scope text NOT NULL,
        id text NOT NULL,
        token text NOT NULL,
        spec bytea NOT NULL,
        expires_at bigint NOT NULL,
        phase text NOT NULL DEFAULT 'queued',
        starting_until bigint,
        held_revision bigint,
        notice text NOT NULL DEFAULT 'pending',
        PRIMARY KEY (scope, id)
      );
      ALTER TABLE exagent_jobs ADD COLUMN IF NOT EXISTS result_export text
        CHECK (result_export IN ('sending', 'dispatched'));
      ALTER TABLE exagent_jobs ADD COLUMN IF NOT EXISTS delivery_diagnostic text;
      CREATE INDEX IF NOT EXISTS exagent_jobs_scope_nonce
        ON exagent_jobs (scope, (#{@job_nonce}));
    END;
    $jobs$
    """
  end

  def nonce_expression, do: @job_nonce
end
