class MigrateLegacyLunchflowCreditLimits < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      UPDATE credit_cards
      SET credit_limit = available_credit
      WHERE credit_limit IS NULL
        AND available_credit IS NOT NULL
        AND available_credit > 0
        AND NOT EXISTS (
          SELECT 1 FROM data_enrichments
          WHERE data_enrichments.enrichable_type = 'CreditCard'
            AND data_enrichments.enrichable_id = credit_cards.id
            AND data_enrichments.attribute_name IN ('credit_limit', 'available_credit')
        )
        AND EXISTS (
          SELECT 1
          FROM accounts
          JOIN account_providers ON account_providers.account_id = accounts.id
          WHERE accounts.accountable_type = 'CreditCard'
            AND accounts.accountable_id = credit_cards.id
            AND account_providers.provider_type = 'LunchflowAccount'
        )
    SQL
  end

  def down
    # Conservative no-op: cannot distinguish migrated values from later manual edits.
  end
end
