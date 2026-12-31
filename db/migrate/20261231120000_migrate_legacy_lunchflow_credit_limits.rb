class MigrateLegacyLunchflowCreditLimits < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      UPDATE credit_cards
      SET credit_limit = available_credit,
          locked_attributes = COALESCE(locked_attributes, '{}'::jsonb)
            || jsonb_build_object('credit_limit', to_char(NOW() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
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
          LEFT JOIN lunchflow_accounts
            ON account_providers.provider_type = 'LunchflowAccount'
            AND lunchflow_accounts.id = account_providers.provider_id
          LEFT JOIN enable_banking_accounts
            ON account_providers.provider_type = 'EnableBankingAccount'
            AND enable_banking_accounts.id = account_providers.provider_id
          WHERE accounts.accountable_type = 'CreditCard'
            AND accounts.accountable_id = credit_cards.id
            AND (
              (lunchflow_accounts.id IS NOT NULL AND lunchflow_accounts.treat_balance_as_available_credit = TRUE)
              OR (enable_banking_accounts.id IS NOT NULL AND enable_banking_accounts.treat_balance_as_available_credit = TRUE)
            )
        )
    SQL
  end

  def down
    # Conservative no-op: cannot distinguish migrated values from later manual edits.
  end
end
