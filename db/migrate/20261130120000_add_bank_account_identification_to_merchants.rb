class AddBankAccountIdentificationToMerchants < ActiveRecord::Migration[8.1]
  def change
    add_column :merchants, :account_identifier, :string
    add_column :merchants, :account_identifier_scheme, :string
    add_column :merchants, :bank_bic, :string
    add_column :merchants, :bank_clearing_system, :string
    add_column :merchants, :bank_clearing_member_id, :string
  end
end
