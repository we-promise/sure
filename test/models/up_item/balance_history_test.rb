# frozen_string_literal: true

require "test_helper"

class UpItem::BalanceHistoryTest < ActiveSupport::TestCase
  class FakeUp < ProviderBalanceHistoryTests::FakeBank
    def get_accounts
      value = signed(balance).to_s if balance
      [ { id: "account", displayName: "Account", accountType: debt? ? "HOME_LOAN" : "TRANSACTIONAL", balance: { currencyCode: "AUD", value: value } } ]
    end

    def get_account_transactions(account_id:, since: nil)
      payments_since(since).map do |payment|
        time = payment[:date].in_time_zone("UTC").change(hour: 9).iso8601
        { id: payment[:id], account_id: account_id, status: "SETTLED", description: "Payment", createdAt: time, settledAt: time, amount: { currencyCode: "AUD", value: signed(payment[:amount]).to_s } }
      end
    end
  end

  include ProviderBalanceHistoryTests
  tests_balance_history_of "Depository", "Loan"

  test "a loan keeps the day and the balance it was linked with as its origination" do
    @bank.type = "Loan"
    account = link
    3.times do
      sync
      travel 1.day
      @bank.balance -= 100
    end

    loan = Account.find(account.id).loan
    assert_equal Date.new(2026, 12, 26), loan.origination_date
    assert_equal 12_000, loan.original_balance.amount
  end

  private
    def create_item = UpItem.create!(family: @family, name: "Up", access_token: "up-history-token")
    def client_class = Provider::Up
    def bank_class = FakeUp
    def bank_currency = "AUD"
end
