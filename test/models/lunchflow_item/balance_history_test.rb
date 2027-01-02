# frozen_string_literal: true

require "test_helper"

class LunchflowItem::BalanceHistoryTest < ActiveSupport::TestCase
  class FakeLunchflow < ProviderBalanceHistoryTests::FakeBank
    attr_accessor :holdings

    def get_accounts
      return { accounts: [] } if down?(:balance)

      { accounts: [ { id: "account", name: "Account", status: "ACTIVE" } ] }
    end

    def get_account_balance(_account_id)
      raise "balance unavailable" if down?(:balance)

      after_balance&.call
      { balance: { amount: (signed(balance) if balance), currency: "USD" }.compact }
    end

    def get_account_transactions(_account_id, start_date: nil, **)
      transactions = payments_since(start_date).map do |payment|
        { id: payment[:id], date: payment[:date].iso8601, description: "Payment", currency: "USD", amount: signed(payment[:amount]) }
      end
      { transactions: transactions }
    end

    def get_account_holdings(_account_id) = { holdings: holdings.to_a }
  end

  include ProviderBalanceHistoryTests
  tests_balance_history_of "Depository", "CreditCard", "Loan"
  tests_explicit_windows

  test "an investment account counts its holdings once and keeps a balance for each day" do
    security = securities(:aapl)
    Security::Resolver.any_instance.stubs(:resolve).returns(security)
    @bank.type = "Investment"
    @bank.payments = payments({ "2026-12-24" => -500 })
    @bank.holdings = [ { security: { tickerSymbol: security.ticker, name: security.name, currency: "USD" }, quantity: 10, price: 1_000, value: 10_000, currency: "USD" } ]
    account = link
    sync
    cash_balance = account.reload.cash_balance
    travel 1.day
    @bank.balance = 12_500
    sync

    assert_equal 12_500, account.reload.balance
    assert_equal [ [ "reconciliation", "2026-12-26", 12_000 ], [ "current_anchor", "2026-12-27", 12_500 ] ], recorded(account)
    assert_balances({ "2026-12-26" => 12_000, "2026-12-27" => 12_500 }, account)
    today = account.balances.find_by!(date: Date.current)
    assert_equal [ 2_500, 10_000 ], [ today.end_cash_balance, today.end_non_cash_balance ]
    # As before, the provider's whole balance.
    assert_equal [ 12_000, 12_500 ], [ cash_balance, account.cash_balance ]
  end

  test "a card reporting available credit without a limit records nothing" do
    @bank.type = "CreditCard"
    account = link
    provider_account.update!(treat_balance_as_available_credit: true)
    assert_predicate sync, :completed?

    assert_empty recorded(account)
  end

  private
    def create_item = LunchflowItem.create!(family: @family, name: "Lunch Flow", api_key: "lunchflow-history-key")
    def client_class = Provider::Lunchflow
    def bank_class = FakeLunchflow
end
