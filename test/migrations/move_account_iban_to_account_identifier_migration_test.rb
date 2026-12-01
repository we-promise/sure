# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261201090200_move_account_iban_to_account_identifier")

class MoveAccountIbanToAccountIdentifierMigrationTest < ActiveSupport::TestCase
  MIGRATION = MoveAccountIbanToAccountIdentifier

  teardown { Account.reset_column_information }

  test "moves the encrypted IBAN and its lock into the account identification" do
    migrate(:down)
    account = accounts(:depository)
    store_iban(account, "GB82 WEST 1234 5698 7654 32")
    connection.execute(ActiveRecord::Base.sanitize_sql_array([
      "UPDATE accounts SET locked_attributes = jsonb_build_object('iban', '2026-11-01T00:00:00Z') WHERE id = ?", account.id
    ]))

    migrate(:up)

    account.reload
    assert_not connection.column_exists?(:accounts, :iban)
    assert_equal [ "GB82WEST12345698765432", "IBAN" ], account.values_at(:account_identifier, :account_identifier_scheme) # pipelock:ignore IBAN
    assert account.locked?(:account_identifier)
    assert_not account.locked_attributes.key?("iban")
  end

  test "keeps an identification that is already set" do
    account = accounts(:depository)
    account.update!(account_identifier: "12345678", account_identifier_scheme: "BBAN")
    migrate(:down)
    store_iban(account, "GB82WEST12345698765432") # pipelock:ignore IBAN

    migrate(:up)

    assert_equal [ "12345678", "BBAN" ], account.reload.values_at(:account_identifier, :account_identifier_scheme)
  end

  test "does nothing on an install without the old column" do
    assert_not connection.column_exists?(:accounts, :iban)

    assert_nothing_raised { migrate(:up) }
  end

  test "down puts an IBAN back" do
    account = accounts(:depository)
    account.update!(account_identifier: "GB82WEST12345698765432", account_identifier_scheme: "IBAN") # pipelock:ignore IBAN

    migrate(:down)

    assert_equal "GB82WEST12345698765432", MIGRATION::MigrationAccount.find(account.id).iban # pipelock:ignore IBAN
  end

  private
    def connection = ActiveRecord::Base.connection

    def migrate(direction)
      ActiveRecord::Migration.suppress_messages { MIGRATION.new.migrate(direction) }
      MIGRATION::MigrationAccount.reset_column_information
      Account.reset_column_information
    end

    def store_iban(account, iban)
      record = MIGRATION::MigrationAccount.find(account.id)
      record.iban = iban
      record.save!(validate: false, touch: false)
      assert_not_equal iban, connection.select_value(
        ActiveRecord::Base.sanitize_sql_array([ "SELECT iban FROM accounts WHERE id = ?", account.id ])
      ), "precondition: the IBAN is stored encrypted"
    end
end
