class AddInitialBackfillCompleteToSimplefinAccounts < ActiveRecord::Migration[8.0]
  def change
    add_column :simplefin_accounts, :initial_backfill_complete, :boolean

    # Accounts that already have transaction history were synced before this column
    # was introduced; treat them as complete so they are not re-backfilled.
    reversible do |dir|
      dir.up do
        execute <<~SQL
          UPDATE simplefin_accounts
          SET initial_backfill_complete = TRUE
          WHERE raw_transactions_payload IS NOT NULL
            AND raw_transactions_payload != 'null'::jsonb
            AND raw_transactions_payload != '[]'::jsonb
        SQL
      end
    end
  end
end
