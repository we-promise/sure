class MoveMerchantIbanToAccountIdentifier < ActiveRecord::Migration[8.1]
  # A bare model, so the move doesn't depend on Merchant as it is today.
  class MigrationMerchant < ActiveRecord::Base
    include Encryptable

    self.table_name = "merchants"
    self.inheritance_column = nil

    if encryption_ready?
      encrypts :iban, :account_identifier
    end
  end

  # Moves the encrypted IBAN into the account identification with scheme
  # IBAN. An identification that is already set wins.
  def up
    return unless column_exists?(:merchants, :iban)

    MigrationMerchant.reset_column_information
    MigrationMerchant.where.not(iban: nil).find_each do |merchant|
      next if merchant.account_identifier.present?

      identifier = merchant.iban.to_s.gsub(/[^a-zA-Z0-9]/, "").upcase.presence
      next if identifier.nil?

      merchant.account_identifier = identifier
      merchant.account_identifier_scheme = "IBAN"
      merchant.save!(validate: false, touch: false)
    end

    remove_column :merchants, :iban
  end

  def down
    add_column :merchants, :iban, :string
    MigrationMerchant.reset_column_information
    MigrationMerchant.where(account_identifier_scheme: "IBAN").find_each do |merchant|
      merchant.iban = merchant.account_identifier
      merchant.save!(validate: false, touch: false)
    end
  end
end
