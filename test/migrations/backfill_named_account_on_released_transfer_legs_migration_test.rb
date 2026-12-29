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

  test "records the leg's name with the account, so a later rename lets it go" do
    leg = released_leg

    run_migration

    assert_equal "Transfer to Hidden Savings", leg.reload.extra.dig("named_account", "name")
  end

  test "records the hidden account on a renamed series from the name it was detected with" do
    series = create_series_from_transfer_fee_to_hidden_account
    series.update!(name: "Bank fees")
    series.update_columns(named_account: {})

    run_migration

    series.reload
    assert_equal "Transfer fee — Transfer to another account", series.name_as_read(series.matcher_hints["detected_name"], @member)
  end

  test "records the hidden account of each learned alias" do
    series = RecurringTransaction.create!(family: families(:dylan_family), account: accounts(:depository), name: "Bank fees",
                                          amount: 2, currency: "USD", expected_day_of_month: 1,
                                          last_occurrence_date: Date.current, next_expected_date: 1.month.from_now.to_date,
                                          matcher_hints: { "name_aliases" => [ "Transfer fee — Transfer to Hidden Savings", "Monthly fee" ] })
    create_transfer_fee_to_hidden_account

    run_migration

    series.reload
    assert_equal "Transfer fee — Transfer to another account", series.name_as_read("Transfer fee — Transfer to Hidden Savings", @member)
    assert_equal "Monthly fee", series.name_as_read("Monthly fee", @member)
    assert_equal({}, series.named_account.to_h)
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
