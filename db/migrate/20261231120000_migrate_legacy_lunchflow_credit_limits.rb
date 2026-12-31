class MigrateLegacyLunchflowCreditLimits < ActiveRecord::Migration[8.1]
  def up
    lock_expression = <<~SQL.squish
      locked_attributes = COALESCE(locked_attributes, '{}'::jsonb)
        || jsonb_build_object('credit_limit', to_char(NOW() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'))
    SQL

    # Lunch Flow's old available-credit mode always derived debt from the
    # manual Available credit field, even when a display limit was also set.
    # Preserve that basis for confirmed manual totals.
    execute <<~SQL
      UPDATE credit_cards
      SET credit_limit = available_credit,
          #{lock_expression}
      WHERE available_credit IS NOT NULL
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
          JOIN lunchflow_accounts
            ON account_providers.provider_type = 'LunchflowAccount'
            AND lunchflow_accounts.id = account_providers.provider_id
          WHERE accounts.accountable_type = 'CreditCard'
            AND accounts.accountable_id = credit_cards.id
            AND lunchflow_accounts.treat_balance_as_available_credit = TRUE
        )
    SQL

    # Enable Banking's old available-credit mode used the bank limit when one
    # was reported and otherwise the manual Available credit field. Only
    # migrate locked manual totals, and leave bank-written values unlocked so
    # later limit changes still update the card.
    execute <<~SQL
      UPDATE credit_cards
      SET credit_limit = available_credit,
          #{lock_expression}
      WHERE available_credit IS NOT NULL
        AND available_credit > 0
        AND COALESCE(locked_attributes, '{}'::jsonb) ? 'available_credit'
        AND (SELECT MAX(value::timestamptz) FROM jsonb_each_text(COALESCE(locked_attributes, '{}'::jsonb))) >= updated_at - interval '1 second'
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
          JOIN enable_banking_accounts
            ON account_providers.provider_type = 'EnableBankingAccount'
            AND enable_banking_accounts.id = account_providers.provider_id
          WHERE accounts.accountable_type = 'CreditCard'
            AND accounts.accountable_id = credit_cards.id
            AND enable_banking_accounts.treat_balance_as_available_credit = TRUE
            AND (enable_banking_accounts.credit_limit IS NULL OR enable_banking_accounts.credit_limit <= 0)
        )
    SQL
  end

  def down
    # Conservative no-op: cannot distinguish migrated values from later manual edits.
  end
end
