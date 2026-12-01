class MoveAccountIbanToAccountIdentifier < ActiveRecord::Migration[8.1]
  # A bare model, so the move doesn't depend on Account as it is today.
  class MigrationAccount < ActiveRecord::Base
    include Encryptable

    self.table_name = "accounts"

    if encryption_ready?
      encrypts :iban, :account_identifier
    end
  end

  # Moves the encrypted IBAN into the ISO 20022 identification with scheme
  # IBAN, and the user's lock on the field with it. An identification that is
  # already set wins.
  def up
    return unless column_exists?(:accounts, :iban)

    MigrationAccount.reset_column_information
    MigrationAccount.where.not(iban: nil).find_each do |account|
      next if account.account_identifier.present?

      identifier = account.iban.to_s.gsub(/[^a-zA-Z0-9]/, "").upcase.presence
      next if identifier.nil?

      account.account_identifier = identifier
      account.account_identifier_scheme = "IBAN"
      account.save!(validate: false, touch: false)
    end

    execute <<~SQL
      UPDATE accounts
      SET locked_attributes = (locked_attributes - 'iban')
        || jsonb_build_object('account_identifier', locked_attributes -> 'iban')
      WHERE locked_attributes ? 'iban' AND NOT locked_attributes ? 'account_identifier'
    SQL
    execute "UPDATE accounts SET locked_attributes = locked_attributes - 'iban' WHERE locked_attributes ? 'iban'"

    remove_column :accounts, :iban
  end

  def down
    add_column :accounts, :iban, :string
    MigrationAccount.reset_column_information
    MigrationAccount.where(account_identifier_scheme: "IBAN").find_each do |account|
      account.iban = account.account_identifier
      account.save!(validate: false, touch: false)
    end

    execute <<~SQL
      UPDATE accounts
      SET locked_attributes = (locked_attributes - 'account_identifier')
        || jsonb_build_object('iban', locked_attributes -> 'account_identifier')
      WHERE locked_attributes ? 'account_identifier' AND account_identifier_scheme = 'IBAN'
    SQL
  end
end
