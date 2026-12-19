class AddBankAccountIdentificationToAccounts < ActiveRecord::Migration[8.1]
  # Modelled on ISO 20022: the account (IBAN or another identifier with its
  # scheme) and the bank (BIC, clearing system and member id). Identifier,
  # BIC and member id hold Active Record Encryption ciphertext.
  def change
    add_column :accounts, :account_identifier, :string
    add_column :accounts, :account_identifier_scheme, :string
    add_column :accounts, :bank_bic, :string
    add_column :accounts, :bank_clearing_system, :string
    add_column :accounts, :bank_clearing_member_id, :string
  end
end
