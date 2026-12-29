# frozen_string_literal: true

require "test_helper"

class MercuryItem::BalanceHistoryTest < ActiveSupport::TestCase
  class FakeMercury < ProviderBalanceHistoryTests::FakeBank
    def last_credit_error = ({ error_type: :server_error, message: "unavailable" } if down?(:balance))

    # Without /credit, Mercury's client lists no credit accounts.
    def get_accounts
      return { accounts: [] } if down?(:balance)

      { accounts: [ { id: "account", name: "Account", kind: debt? ? "credit" : "checking", currentBalance: (signed(balance) if balance) }.compact ] }
    end

    def get_account_transactions(_account_id, start_date: nil, offset: 0, **)
      after_balance&.call
      transactions = payments_since(start_date).map do |payment|
        { id: payment[:id], status: "sent", bankDescription: "Payment", postedAt: "#{payment[:date]}T09:00:00Z", amount: signed(payment[:amount]) }
      end
      { transactions: transactions.drop(offset.to_i) }
    end
  end

  include ProviderBalanceHistoryTests
  tests_balance_history_of "Depository", "CreditCard"

  private
    def create_item = MercuryItem.create!(family: @family, name: "Mercury", token: "mercury-history-token")
    def client_class = Provider::Mercury
    def bank_class = FakeMercury
end
