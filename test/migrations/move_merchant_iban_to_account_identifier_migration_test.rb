# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261201090300_move_merchant_iban_to_account_identifier")

class MoveMerchantIbanToAccountIdentifierMigrationTest < ActiveSupport::TestCase
  MIGRATION = MoveMerchantIbanToAccountIdentifier

  teardown { Merchant.reset_column_information }

  test "moves the encrypted IBAN into the account identification" do
    merchant = merchants(:netflix)
    migrate(:down)
    record = MIGRATION::MigrationMerchant.find(merchant.id)
    record.iban = "GB82 WEST 1234 5698 7654 32"
    record.save!(validate: false, touch: false)

    migrate(:up)

    assert_not connection.column_exists?(:merchants, :iban)
    assert_equal [ "GB82WEST12345698765432", "IBAN" ], # pipelock:ignore IBAN
      merchant.reload.values_at(:account_identifier, :account_identifier_scheme)
  end

  test "does nothing on an install without the old column" do
    assert_nothing_raised { migrate(:up) }
  end

  test "down puts an IBAN back" do
    merchant = merchants(:netflix)
    merchant.update!(account_identifier: "GB82WEST12345698765432", account_identifier_scheme: "IBAN") # pipelock:ignore IBAN

    migrate(:down)

    assert_equal "GB82WEST12345698765432", MIGRATION::MigrationMerchant.find(merchant.id).iban # pipelock:ignore IBAN
  end

  private
    def connection = ActiveRecord::Base.connection

    def migrate(direction)
      ActiveRecord::Migration.suppress_messages { MIGRATION.new.migrate(direction) }
      MIGRATION::MigrationMerchant.reset_column_information
      Merchant.reset_column_information
    end
end
