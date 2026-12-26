class AddAccountIdentifierIssuerToAccounts < ActiveRecord::Migration[8.1]
  # The issuer of a proprietary identification scheme (ISO 20022 Othr/Issr),
  # kept next to the scheme code so matching compares like with like.
  def change
    add_column :accounts, :account_identifier_issuer, :string
  end
end
