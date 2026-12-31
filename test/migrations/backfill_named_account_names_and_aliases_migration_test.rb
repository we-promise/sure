# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261231100000_backfill_named_account_names_and_aliases")

class BackfillNamedAccountNamesAndAliasesMigrationTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @member = users(:family_member).accessible_account_ids
  end

  test "keeps a recorded account with the leg's name, so a later rename lets it go" do
    transfer = create_transfer_to_hidden_account
    leg = transfer.outflow_transaction
    transfer.reload.destroy!
    leg.reload.update_columns(extra: leg.extra.merge("named_account" => leg.extra["named_account"].except("name")))

    run_migration

    assert_equal "Transfer to Hidden Savings", leg.reload.extra.dig("named_account", "name")
    leg.entry.update!(name: "Payment to Dentist")
    assert_equal "Payment to Dentist", Transaction.find(leg.id).name_for(@member)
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
    assert_nil series.named_account
  end

  test "records the other account on a confirmed leg that was already one-time" do
    transfer = create_transfer_to_hidden_account
    leg = Transaction.find(transfer.outflow_transaction_id)
    leg.update_columns(kind: "one_time")
    assert_equal "Transfer to Hidden Savings", Transaction.find(leg.id).name_for(@member), "nothing recorded before the backfill"

    run_migration

    assert_equal "Transfer to another account", Transaction.find(leg.id).name_for(@member)
    assert_includes Transaction.with_counterpart_hidden_from(users(:family_member)).ids, leg.id
    assert_equal "Transfer to Hidden Savings", Transaction.find(leg.id).name_for(users(:family_admin).accessible_account_ids)
  end

  test "records the hidden account on a released leg whose bank label is in capitals" do
    transfer = create_transfer_to_hidden_account
    leg = Transaction.find(transfer.outflow_transaction_id)
    transfer.reload.destroy!
    leg.reload.update_columns(extra: {})
    leg.entry.update_columns(name: "TRANSFER TO HIDDEN SAVINGS")

    run_migration

    assert_equal "TRANSFER TO another account", Transaction.find(leg.id).name_for(@member)
  end

  test "records the hidden account on a series and a learned alias named in capitals" do
    series = create_series_from_transfer_fee_to_hidden_account
    series.update_columns(name: "TRANSFER FEE — TRANSFER TO HIDDEN SAVINGS", named_account: {},
                          matcher_hints: { "name_aliases" => [ "PAYMENT TO HIDDEN SAVINGS", "Monthly fee" ],
                                           "alias_named_accounts" => { "Monthly fee" => { "account_id" => SecureRandom.uuid, "account_name" => "Elsewhere" } } })

    run_migration

    series.reload
    assert_equal "TRANSFER FEE — TRANSFER TO another account", series.display_name(@member)
    assert_equal "PAYMENT TO another account", series.name_as_read("PAYMENT TO HIDDEN SAVINGS", @member)
    assert_equal "Elsewhere", series.matcher_hints.dig("alias_named_accounts", "Monthly fee", "account_name")
  end

  private
    def run_migration
      ActiveRecord::Migration.suppress_messages do
        BackfillNamedAccountNamesAndAliases.new.up
      end
    end
end
