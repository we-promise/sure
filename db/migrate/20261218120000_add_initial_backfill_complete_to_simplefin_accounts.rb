class AddInitialBackfillCompleteToSimplefinAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :simplefin_accounts, :initial_backfill_complete, :boolean

    # Accounts that already have transaction history were synced before this column
    # was introduced; treat them as complete so they are not re-backfilled.
    reversible do |dir|
      dir.up do
        # raw_transactions_payload may be encrypted with Active Record Encryption.
        # SQL comparisons against JSON literals cannot read ciphertext, so those
        # installs must use Ruby to decrypt each row.  Plain-JSON installs use a
        # single SQL UPDATE for performance.
        encrypted = defined?(ActiveRecord::Encryption) &&
          SimplefinAccount.type_for_attribute("raw_transactions_payload")
            .is_a?(ActiveRecord::Encryption::EncryptedAttributeType)

        if encrypted
          SimplefinAccount.find_each(batch_size: 100) do |account|
            payload = account.raw_transactions_payload
            next unless payload.is_a?(Array) && payload.any?
            next unless account.linked_account.present? || account.account.present?

            SimplefinAccount.where(id: account.id)
              .update_all(initial_backfill_complete: true)
          end
        else
          execute <<~SQL
            UPDATE simplefin_accounts
            SET initial_backfill_complete = TRUE
            WHERE raw_transactions_payload IS NOT NULL
              AND raw_transactions_payload != 'null'::jsonb
              AND raw_transactions_payload != '[]'::jsonb
              AND (
                EXISTS (
                  SELECT 1 FROM accounts
                  WHERE accounts.simplefin_account_id = simplefin_accounts.id
                )
                OR EXISTS (
                  SELECT 1 FROM account_providers
                  WHERE account_providers.provider_type = 'SimplefinAccount'
                    AND account_providers.provider_id = simplefin_accounts.id
                )
              )
          SQL
        end
      end
    end
  end
end
