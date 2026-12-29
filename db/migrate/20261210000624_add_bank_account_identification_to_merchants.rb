class AddBankAccountIdentificationToMerchants < ActiveRecord::Migration[8.1]
  def change
    add_column :merchants, :account_identifier, :string, if_not_exists: true
    add_column :merchants, :account_identifier_scheme, :string, if_not_exists: true
    add_column :merchants, :bank_bic, :string, if_not_exists: true
    add_column :merchants, :bank_clearing_system, :string, if_not_exists: true
    add_column :merchants, :bank_clearing_member_id, :string, if_not_exists: true
  end
end
