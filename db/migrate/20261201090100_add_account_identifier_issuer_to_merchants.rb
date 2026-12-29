class AddAccountIdentifierIssuerToMerchants < ActiveRecord::Migration[8.1]
  # The issuer of a proprietary identification scheme (ISO 20022 Othr/Issr),
  # as on accounts.
  def change
    add_column :merchants, :account_identifier_issuer, :string, if_not_exists: true
  end
end
