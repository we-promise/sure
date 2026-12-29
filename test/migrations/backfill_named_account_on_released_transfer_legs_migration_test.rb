# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261211100100_backfill_named_account_on_released_transfer_legs")

class BackfillNamedAccountOnReleasedTransferLegsMigrationTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @member = Account.accessible_by(users(:family_member)).pluck(:id).to_set
  end

  test "records the hidden account on a leg released before it was recorded" do
    leg = released_leg

    run_migration

    assert_equal "Transfer to another account", leg.reload.name_for(@member)
    assert_equal "Transfer to Hidden Savings", leg.name_for(Account.accessible_by(users(:family_admin)).pluck(:id).to_set)
  end

  test "touches the leg's entry so entry-keyed caches rebuild" do
    leg = released_leg
    leg.entry.update_columns(updated_at: 1.day.ago)

    run_migration

    assert leg.entry.reload.updated_at > 1.hour.ago
  end

  test "leaves a name that matches two accounts, or none, alone" do
    leg = released_leg
    accounts(:depository).family.accounts.create!(name: "Hidden Savings", owner: users(:family_admin), balance: 0,
                                                  currency: "USD", accountable: Depository.new)
    unmatched = create_transaction(account: accounts(:depository), name: "Transfer to Grandma")

    run_migration

    assert_not leg.reload.extra.key?("named_account")
    assert_not unmatched.transaction.reload.extra.key?("named_account")
  end

  test "leaves a live transfer's legs alone" do
    transfer = create_transfer_to_hidden_account

    run_migration

    assert_not transfer.outflow_transaction.reload.extra.key?("named_account")
  end

  test "records the hidden account on a series named after a transfer fee" do
    fee = create_transfer_fee_to_hidden_account
    series = RecurringTransaction.create_from_transaction(fee.transaction)
    series.update_columns(named_account: {})

    run_migration

    assert_equal "Transfer fee — Transfer to another account", series.reload.display_name(@member)
  end

  private
    def released_leg
      transfer = create_transfer_to_hidden_account
      leg = transfer.outflow_transaction
      transfer.reload.destroy!
      leg.reload.tap { |released| released.update_columns(extra: released.extra.except("named_account")) }
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages do
        BackfillNamedAccountOnReleasedTransferLegs.new.up
      end
    end
end
