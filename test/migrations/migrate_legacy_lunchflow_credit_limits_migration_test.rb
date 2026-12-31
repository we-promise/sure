# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261230120000_lock_existing_manual_credit_limits")
require Rails.root.join("db/migrate/20261231120000_migrate_legacy_lunchflow_credit_limits")

class MigrateLegacyLunchflowCreditLimitsMigrationTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @lunchflow_item = lunchflow_items(:one)
    @enable_banking_item = EnableBankingItem.create!(
      family: @family,
      name: "Test EB",
      country_code: "FR",
      application_id: "app_id",
      client_certificate: "cert"
    )
  end

  test "migrates and locks a Lunch Flow available-credit total entered on create" do
    card, account = credit_card(available_credit: 5_000)
    lunchflow_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_equal 5_000, card.reload.credit_limit
    assert card.locked?(:credit_limit)
  end

  test "preserves the manual available-credit basis over a display limit for Lunch Flow" do
    card, account = credit_card(
      available_credit: 10_000,
      credit_limit: 8_000,
      locked_attributes: { "credit_limit" => Time.current.iso8601 }
    )
    lunchflow_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_equal 10_000, card.reload.credit_limit
    assert card.locked?(:credit_limit)
  end

  test "leaves an unlocked Enable Banking available-credit total unchanged" do
    card, account = credit_card(available_credit: 10_000)
    enable_banking_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_nil card.reload.credit_limit
    assert_not card.locked?(:credit_limit)
  end

  test "preserves the manual available-credit basis over a display limit for Enable Banking" do
    card, account = credit_card(
      available_credit: 10_000,
      credit_limit: 8_000,
      locked_attributes: manual_available_lock.merge("credit_limit" => Time.current.iso8601)
    )
    enable_banking_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_equal 10_000, card.reload.credit_limit
    assert card.locked?(:credit_limit)
  end

  test "defers a stale available-credit lock after an APR edit and preserves debt" do
    card, account = credit_card(
      available_credit: 10_000,
      credit_limit: 8_000,
      locked_attributes: {
        "available_credit" => 1.day.ago.iso8601,
        "credit_limit" => 1.day.ago.iso8601,
        "apr" => Time.current.iso8601
      }
    )
    provider = enable_banking_account(account, treat_balance_as_available_credit: true, credit_limit: nil)
    provider.update!(current_balance: 7_000)

    run_lock_migration
    run_migration

    assert_equal 8_000, card.reload.credit_limit
    assert card.locked_attributes.key?("legacy_available_credit_unconfirmed")
    assert_not card.locked?(:credit_limit)

    EnableBankingAccount::Processor.new(provider).process

    assert_equal 3_000, account.reload.cash_balance
  end

  test "defers an unlocked legacy Enable Banking total and keeps debt across bank limit omission" do
    card, account = credit_card(available_credit: 10_000, credit_limit: 8_000)
    provider = enable_banking_account(account, treat_balance_as_available_credit: true, credit_limit: 10_000)
    provider.update!(current_balance: 7_000)

    run_lock_migration
    run_migration

    assert_equal 8_000, card.reload.credit_limit
    assert card.locked_attributes.key?("legacy_available_credit_unconfirmed")
    assert_not card.locked?(:credit_limit)

    EnableBankingAccount::Processor.new(provider).process
    assert_equal 3_000, account.reload.cash_balance

    provider.update!(credit_limit: nil, current_balance: 7_000)
    EnableBankingAccount::Processor.new(provider).process

    assert_equal 3_000, account.reload.cash_balance
  end

  test "does not backfill a stale available credit lock after a debt-mode write" do
    card, account = credit_card(
      available_credit: 7_000,
      credit_limit: 10_000,
      locked_attributes: { "available_credit" => 1.day.ago.iso8601 }
    )
    provider = enable_banking_account(account, treat_balance_as_available_credit: true, credit_limit: nil)
    provider.update!(current_balance: 7_000)

    run_lock_migration
    run_migration

    assert_equal 10_000, card.reload.credit_limit
    assert card.locked_attributes.key?("legacy_available_credit_unconfirmed")
    assert_not card.locked?(:credit_limit)

    EnableBankingAccount::Processor.new(provider).process
    assert_equal 3_000, account.reload.cash_balance
  end

  test "leaves a debt-mode Lunch Flow card unchanged" do
    card, account = credit_card(available_credit: 7_000, locked_attributes: manual_available_lock)
    lunchflow_account(account, treat_balance_as_available_credit: false)

    run_migration

    assert_nil card.reload.credit_limit
    assert_not card.locked?(:credit_limit)
  end

  test "migrates and locks a verified manual Enable Banking available-credit total" do
    card, account = credit_card(available_credit: 10_000, locked_attributes: manual_available_lock)
    enable_banking_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_equal 10_000, card.reload.credit_limit
    assert card.locked?(:credit_limit)
  end

  test "leaves a provider-written available credit value unchanged" do
    card, account = credit_card(available_credit: 7_000)
    card.data_enrichments.create!(attribute_name: "available_credit", source: "enable_banking", value: "7000")
    enable_banking_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_nil card.reload.credit_limit
    assert_not card.locked?(:credit_limit)
  end

  test "leaves a bank-written Enable Banking total unlocked so a bank increase applies" do
    card, account = credit_card(available_credit: 5_000, credit_limit: 5_000)
    provider = enable_banking_account(account, treat_balance_as_available_credit: true, credit_limit: 5_000)

    run_migration

    assert_equal 5_000, card.reload.credit_limit
    assert_not card.locked?(:credit_limit)

    provider.update!(credit_limit: 7_000, current_balance: 6_000)
    EnableBankingAccount::Processor.new(provider).process

    assert_equal 7_000, card.reload.credit_limit
  end

  test "leaves an Enable Banking value with a stale manual lock unchanged" do
    card, account = credit_card(
      available_credit: 7_000,
      locked_attributes: { "available_credit" => 1.hour.ago.iso8601 }
    )
    enable_banking_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_nil card.reload.credit_limit
    assert_not card.locked?(:credit_limit)
  end

  private
    def manual_available_lock
      { "available_credit" => Time.current.iso8601 }
    end

    def credit_card(available_credit:, credit_limit: nil, locked_attributes: {})
      card = CreditCard.create!(
        available_credit: available_credit,
        credit_limit: credit_limit,
        locked_attributes: locked_attributes
      )
      account = Account.create!(
        family: @family,
        owner: @user,
        name: "Card #{SecureRandom.hex(3)}",
        balance: 3_000,
        cash_balance: 3_000,
        currency: "USD",
        accountable_type: "CreditCard",
        accountable: card
      )
      [ card, account ]
    end

    def lunchflow_account(account, treat_balance_as_available_credit:)
      provider = @lunchflow_item.lunchflow_accounts.create!(
        account_id: "lf_#{SecureRandom.hex(3)}",
        name: "Lunch Flow Card",
        currency: "USD",
        treat_balance_as_available_credit: treat_balance_as_available_credit
      )
      AccountProvider.create!(account: account, provider: provider)
    end

    def enable_banking_account(account, treat_balance_as_available_credit:, credit_limit: nil)
      provider = @enable_banking_item.enable_banking_accounts.create!(
        name: "EB Card",
        uid: "eb_#{SecureRandom.hex(3)}",
        currency: "EUR",
        current_balance: 6_000,
        credit_limit: credit_limit,
        treat_balance_as_available_credit: treat_balance_as_available_credit
      )
      AccountProvider.create!(account: account, provider: provider)
      provider
    end

    def run_lock_migration
      ActiveRecord::Migration.suppress_messages { LockExistingManualCreditLimits.new.up }
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages { MigrateLegacyLunchflowCreditLimits.new.up }
    end
end
