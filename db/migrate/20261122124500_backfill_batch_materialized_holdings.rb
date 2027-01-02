class BackfillBatchMaterializedHoldings < ActiveRecord::Migration[8.1]
  def up
    # Legacy bulk holding writes shared both timestamps across multiple dates.
    # Imports saved each row separately and could overwrite a holding after sync.
    # shortcut: infer legacy provenance from eligible batches, use the stored flag for new writes.
    execute <<~SQL
      WITH candidates AS (
        SELECT id, updated_at, COUNT(*) OVER (
          PARTITION BY account_id, security_id, currency, created_at, updated_at
        ) AS batch_size
        FROM holdings
        WHERE created_at <> updated_at
          AND materialized = false
          AND account_provider_id IS NULL
          AND provider_security_id IS NULL
          AND external_id IS NULL
          AND cost_basis_locked = false
          AND security_locked = false
          AND EXISTS (
            SELECT 1
            FROM entries
            JOIN trades ON entries.entryable_id = trades.id
            WHERE entries.entryable_type = 'Trade'
              AND entries.account_id = holdings.account_id
              AND entries.date <= holdings.date
              AND trades.security_id = holdings.security_id
              AND trades.qty <> 0
          )
      )
      UPDATE holdings
      SET materialized = true
      FROM candidates
      WHERE holdings.id = candidates.id
        AND holdings.updated_at = candidates.updated_at
        AND holdings.materialized = false
        AND candidates.batch_size > 1
    SQL
  end

  def down
    # Keep verified provenance until the materialized column itself is removed.
  end
end
