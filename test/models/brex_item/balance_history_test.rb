# frozen_string_literal: true

require "test_helper"

# Only cards here: the import still reads the payments of a Brex cash account
# with the wrong sign, which mirrors its history.
class BrexItem::BalanceHistoryTest < ActiveSupport::TestCase
  class FakeBrex < ProviderBalanceHistoryTests::FakeBank
    def get_accounts
      return { accounts: [] } if down?(:balance)

      { accounts: [ { id: "account", name: "Account", account_kind: debt? ? "card" : "cash", status: "ACTIVE", current_balance: (money(balance) if balance) }.compact ] }
    end

    # Brex reports what a card owes, and its purchases, as positive.
    def get_primary_card_transactions(start_date: nil)
      after_balance&.call
      transactions = payments_since(start_date).map do |payment|
        { id: payment[:id], description: "Payment", posted_at_date: payment[:date].iso8601, amount: money(payment[:amount]) }
      end
      { transactions: transactions }
    end

    def get_cash_transactions(_account_id, start_date: nil) = { transactions: [] }

    private
      def money(amount) = { amount: amount * 100, currency: "USD" }
  end

  include ProviderBalanceHistoryTests
  tests_balance_history_of "CreditCard"

  test "a disconnected cash account keeps its balance" do
    @bank.type = "Depository"
    account = link
    sync
    disconnect(account)

    assert_equal 12_000, account.reload.balance
    assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
  end

  {
    "balance" => ->(account) { account[:current_balance] = { amount: "n/a", currency: "USD" } },
    # The client adds up the cards, and counts one it can't read as 0.
    "card in the total" => ->(account) { account[:raw_card_accounts] = [ { id: "one", current_balance: { amount: "n/a", currency: "USD" } } ] },
    # It leaves out one without a balance, which Brex allows for cards.
    "total that misses a card" => ->(account) do
      account[:current_balance] = { amount: 1_000_000, currency: "USD" }
      account[:raw_card_accounts] = [ { id: "one", current_balance: account[:current_balance] }, { id: "two" } ]
    end
  }.each do |kind, break_it|
    test "a malformed #{kind} is not recorded" do
      account = link
      sync
      @bank.balance = 0
      accounts = @bank.get_accounts
      break_it.call(accounts[:accounts].sole)
      @bank.stubs(:get_accounts).returns(accounts)
      travel 1.day
      assert_predicate sync, :completed?

      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)
    end
  end

  private
    def create_item = BrexItem.create!(family: @family, name: "Brex", token: "brex-history-token")
    def client_class = Provider::Brex
    def bank_class = FakeBrex
end
