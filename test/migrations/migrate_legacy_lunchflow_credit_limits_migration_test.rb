# frozen_string_literal: true

require "test_helper"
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

  test "migrates and locks a verified manual Lunch Flow available-credit total" do
    card, account = credit_card(available_credit: 5_000)
    lunchflow_account(account, treat_balance_as_available_credit: true)

    run_migration

    assert_equal 5_000, card.reload.credit_limit
    assert card.locked?(:credit_limit)
  end

  test "leaves a debt-mode Lunch Flow card unchanged" do
    card, account = credit_card(available_credit: 7_000)
    lunchflow_account(account, treat_balance_as_available_credit: false)

    run_migration

    assert_nil card.reload.credit_limit
    assert_not card.locked?(:credit_limit)
  end

  test "migrates and locks a verified manual Enable Banking available-credit total" do
    card, account = credit_card(available_credit: 10_000)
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

  private
    def credit_card(available_credit:)
      card = CreditCard.create!(available_credit: available_credit, credit_limit: nil)
      account = Account.create!(
        family: @family,
        owner: @user,
        name: "Card #{SecureRandom.hex(3)}",
        balance: 3_000,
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

    def enable_banking_account(account, treat_balance_as_available_credit:)
      provider = @enable_banking_item.enable_banking_accounts.create!(
        name: "EB Card",
        uid: "eb_#{SecureRandom.hex(3)}",
        currency: "EUR",
        treat_balance_as_available_credit: treat_balance_as_available_credit
      )
      AccountProvider.create!(account: account, provider: provider)
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages { MigrateLegacyLunchflowCreditLimits.new.up }
    end
end
