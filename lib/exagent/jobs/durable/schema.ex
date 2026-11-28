defmodule ExAgent.Jobs.Durable.Schema do
  @moduledoc false

  # Durable IDs encode eight expiry bytes followed by the admission nonce.
  # Index the nonce in existing receipts too, including pruned tombstones.
  @encoded_id "decode(translate(substring(id from 5), '-_', '+/'), 'base64')"
  @job_nonce "substring(#{@encoded_id} from 9)"
  @ordinary_nonce_bytes 19
  @ordinary_id_bytes 4 + div((8 + @ordinary_nonce_bytes) * 4, 3)
  @retired_index "exagent_jobs_retired_expiry"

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
      CREATE INDEX IF NOT EXISTS #{@retired_index}
        ON exagent_jobs (expires_at, scope COLLATE "C", id COLLATE "C")
        WHERE #{retired_filter()};
    END;
    $jobs$
    """
  end

  def nonce_expression, do: @job_nonce

  def expiry_expression,
    do: "('x' || encode(substring(#{@encoded_id} from 1 for 8), 'hex'))::bit(64)::bigint"

  def ordinary_nonce_bytes, do: @ordinary_nonce_bytes

  def ordinary_id?("job_" <> _ = id), do: byte_size(id) == @ordinary_id_bytes
  def ordinary_id?(_), do: false

  def retired_index, do: @retired_index

  def retired_filter do
    """
    phase = 'pruned' AND result_export IS NULL AND expires_at > 0
    AND starts_with(id, 'job_') AND octet_length(id) = #{@ordinary_id_bytes}
    AND expires_at = #{expiry_expression()}
    """
  end
end
