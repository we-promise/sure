# frozen_string_literal: true

require "test_helper"

class OpenfeedAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @everyday = openfeed_accounts(:everyday)
    @home_loan = openfeed_accounts(:home_loan)
    @deposit = accounts(:depository)
    @loan = accounts(:loan)
  end

  test "a loan balance is stored as money owed" do
    link(@home_loan, @loan)
    @home_loan.update!(current_balance: -400_000)

    process(@home_loan)

    assert_equal 400_000, @loan.reload.balance
    assert_equal 400_000, @loan.cash_balance
    assert_equal 400_000, @loan.current_anchor_balance
    assert_equal "AUD", @loan.currency
  end

  test "a card balance is stored as money owed" do
    card = accounts(:credit_card)
    link(@everyday, card)
    @everyday.update!(current_balance: -842.15)

    process(@everyday)

    assert_equal BigDecimal("842.15"), card.reload.balance
  end

  test "a card in credit is not turned into a debt" do
    card = accounts(:credit_card)
    link(@everyday, card)
    @everyday.update!(current_balance: 50)

    process(@everyday)

    assert_equal(-50, card.reload.balance)
    assert_equal(-50, card.current_anchor_balance)
  end

  test "a card that has been paid off owes nothing" do
    card = accounts(:credit_card)
    link(@everyday, card)
    @everyday.upsert_balance!({ "currentBalance" => "0.00", "currency" => "AUD" }, fetched_at: Time.current)

    process(@everyday)

    assert_equal 0, card.reload.balance
    assert_equal 0, card.current_anchor_balance
  end

  test "a deposit balance keeps its sign" do
    link(@everyday, @deposit)
    @everyday.update!(current_balance: -50)

    process(@everyday)

    assert_equal(-50, @deposit.reload.balance)
    assert_equal(-50, @deposit.current_anchor_balance)
  end

  test "a missing balance leaves the account's balance" do
    link(@everyday, @deposit)
    @everyday.update!(current_balance: nil)

    assert_no_changes -> { @deposit.reload.balance } do
      assert_no_difference -> { @deposit.entries.valuations.count } do
        process(@everyday)
      end
    end
  end

  test "a balance is dated the day it was fetched" do
    link(@everyday, @deposit)
    day_one, day_two, day_three = Array.new(3) { |day| Time.utc(2026, 3, 10 + day, 12) }

    travel_to day_one do
      @everyday.upsert_balance!({ "currentBalance" => "1000" }, fetched_at: day_one)
      process(@everyday)
    end
    assert_equal [ day_one.to_date, 1000 ], anchor(@deposit)

    travel_to day_two do
      @everyday.update!(raw_transactions_payload: [
        { transactionId: "t1", amount: "-12.50", transactionDate: "2026-03-11" }
      ])

      assert_no_difference -> { @deposit.entries.valuations.count } do
        assert_difference(-> { @deposit.entries.where(source: "openfeed").count }, 1) { process(@everyday) }
      end
    end
    assert_equal [ day_one.to_date, 1000 ], anchor(@deposit)

    travel_to day_three do
      @everyday.upsert_balance!({ "currentBalance" => "900" }, fetched_at: day_three)
      process(@everyday)
    end
    assert_equal [ day_three.to_date, 900 ], anchor(@deposit)
    assert_not @deposit.entries.valuations.exists?(date: day_two.to_date)
  end

  test "a balance older than the current anchor leaves the account's balance" do
    link(@everyday, @deposit)
    @everyday.upsert_balance!({ "currentBalance" => "900" }, fetched_at: Time.utc(2026, 3, 12))
    process(@everyday)

    @everyday.upsert_balance!({ "currentBalance" => "1000" }, fetched_at: Time.utc(2026, 3, 10))
    process(@everyday)

    assert_equal [ Date.new(2026, 3, 12), 900 ], anchor(@deposit)
    assert_equal [ 900, 900 ], @deposit.reload.values_at(:balance, :cash_balance)
  end

  test "a balance is dated by the family's calendar" do
    link(@everyday, @deposit)
    @deposit.family.update!(timezone: "Australia/Sydney")
    @everyday.update!(balance_fetched_at: Time.utc(2026, 3, 10, 20))

    process(@everyday)

    assert_equal Date.new(2026, 3, 11), @deposit.reload.current_anchor_date
  end

  test "a balance is dated by Sydney's calendar when the family has no zone" do
    link(@everyday, @deposit)
    @deposit.family.update!(timezone: nil)
    @everyday.update!(balance_fetched_at: Time.utc(2026, 3, 10, 20))

    process(@everyday)

    assert_equal Date.new(2026, 3, 11), @deposit.reload.current_anchor_date
  end

  test "a balance that was never fetched is not dated" do
    link(@everyday, @deposit)
    @everyday.update!(balance_fetched_at: nil)

    assert_no_difference -> { @deposit.entries.valuations.count } do
      process(@everyday)
    end
  end

  test "imports the stored transactions" do
    link(@everyday, @deposit)
    @everyday.update!(raw_transactions_payload: [
      { transactionId: "t1", amount: "-12.50", transactionDate: "2026-03-09" }
    ])

    assert_difference -> { @deposit.entries.where(source: "openfeed").count }, 1 do
      assert_equal({ success: true }, process(@everyday))
    end
  end

  test "imports transactions in the currency openfeed reports" do
    link(@everyday, @deposit)
    assert_equal "USD", @deposit.currency
    @everyday.update!(raw_transactions_payload: [
      { transactionId: "t1", amount: "-12.50", transactionDate: "2026-03-09" }
    ])

    process(@everyday)

    assert_equal "AUD", @deposit.entries.find_by!(source: "openfeed").currency
  end

  test "transactions keep their currency when no balance was ever read" do
    link(@everyday, @deposit)
    @everyday.update!(current_balance: nil, raw_transactions_payload: [
      { transactionId: "t1", amount: "-12.50", currency: "AUD", transactionDate: "2026-03-09" }
    ])

    process(@everyday)

    assert_equal "AUD", @deposit.entries.find_by!(source: "openfeed").currency
    assert_equal "USD", @deposit.reload.currency
  end

  test "a failed transaction keeps the new balance from being explained by the ledger" do
    link(@everyday, @deposit)
    @everyday.update!(raw_transactions_payload: [
      { transactionId: "t1", amount: "-12.50", transactionDate: "2026-03-09" }
    ])
    Account::ProviderImportAdapter.any_instance.stubs(:import_transaction).raises(StandardError, "boom")
    Account.any_instance.expects(:set_current_balance)
      .with(2500, date: @everyday.balance_fetched_at.in_time_zone(@everyday.openfeed_item.time_zone).to_date, schedule_sync: false, reuse_explained_anchor: false).once
      .returns(Account::CurrentBalanceManager::Result.new(success?: true))

    assert_equal({ success: false }, process(@everyday))
  end

  test "a balance that cannot be recorded is logged and fails the account" do
    link(@everyday, @deposit)
    Account::CurrentBalanceManager.any_instance.stubs(:set_current_balance)
      .returns(Account::CurrentBalanceManager::Result.new(success?: false, error: "date taken"))

    assert_no_changes -> { @deposit.reload.cash_balance } do
      assert_difference -> { DebugLogEntry.where(provider_key: "openfeed", level: "error").count }, 1 do
        assert_equal({ success: false }, process(@everyday))
      end
    end

    entry = DebugLogEntry.where(provider_key: "openfeed").recent.first
    assert_equal "Failed to set the current balance: date taken", entry.message
    assert_equal @everyday.account_provider, entry.account_provider
  end

  private

    def link(openfeed_account, account)
      AccountProvider.create!(account: account, provider: openfeed_account)
      openfeed_account.reload
    end

    def anchor(account)
      account = Account.find(account.id)
      [ account.current_anchor_date, account.current_anchor_balance ]
    end

    def process(openfeed_account)
      OpenfeedAccount::Processor.new(openfeed_account).process
    end
end
