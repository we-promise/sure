class LockExistingManualCreditLimits < ActiveRecord::Migration[8.1]
  def up
    # Pre-upgrade manual credit limits have no lock and no provider provenance,
    # so provider enrichment can overwrite them after linking. Lock only limits
    # with no recorded credit_limit enrichment history.
    execute <<~SQL
      UPDATE credit_cards
      SET locked_attributes = COALESCE(locked_attributes, '{}'::jsonb)
        || jsonb_build_object('credit_limit', to_char(NOW() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
      WHERE credit_limit IS NOT NULL
        AND NOT (COALESCE(locked_attributes, '{}'::jsonb) ? 'credit_limit')
        AND NOT EXISTS (
          SELECT 1
          FROM data_enrichments
          WHERE data_enrichments.enrichable_type = 'CreditCard'
            AND data_enrichments.enrichable_id = credit_cards.id
            AND data_enrichments.attribute_name = 'credit_limit'
        )
    SQL
  end

  def down
    # Conservative no-op: we cannot safely distinguish locks added by this
    # migration from later legitimate manual locks.
  end
end
