class AddRawBillsPayloadToPluggyAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :pluggy_accounts, :raw_bills_payload, :jsonb
  end
end
