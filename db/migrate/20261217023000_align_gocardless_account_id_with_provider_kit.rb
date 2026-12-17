class AlignGocardlessAccountIdWithProviderKit < ActiveRecord::Migration[8.1]
  def change
    rename_column :gocardless_accounts, :gocardless_account_id, :account_id
  end
end
