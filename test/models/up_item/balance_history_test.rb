# frozen_string_literal: true

require "test_helper"

class UpItem::BalanceHistoryTest < ActiveSupport::TestCase
  class FakeUp < ProviderBalanceHistoryTests::FakeBank
    def get_accounts
      return [] if down?(:balance)

      value = signed(balance).to_s if balance
      [ { id: "account", displayName: "Account", accountType: debt? ? "HOME_LOAN" : "TRANSACTIONAL", balance: { currencyCode: "AUD", value: value } } ]
    end

    def get_account_transactions(account_id:, since: nil)
      after_balance&.call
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

  test "a balance the user is saving right now goes first" do
    entry = entries(:valuation)
    account = entry.account
    entry.valuation.update_columns(kind: "current_anchor")
    up_account = @item.up_accounts.create!(name: "Account", account_id: "held", currency: "AUD", current_balance: 1)
    AccountProvider.create!(account: account, provider: up_account)
    reading = ProviderItem::BalanceReading.new(date: Date.current, balance: 1, payments_fetched: true)

    being_saved_elsewhere(entry) { UpAccount.find(up_account.id).record_current_balance(1, reading, { success: true }) }

    # Refused at once: waiting for the edit could deadlock with it, as the API
    # locks the account after the entry.
    assert_match(/could not obtain lock/, DebugLogEntry.find_by!(message: "Current balance not recorded", account: account).metadata["error_message"])
    assert_equal "current_anchor", entry.valuation.reload.kind
    assert_no_changes -> { [ entry.amount, entry.date ] } do
      entry.reload
    end
  end

  private
    # Changes the entry in an open transaction on a connection of its own.
    # Fixtures are committed before the test starts, so it sees the entry.
    def being_saved_elsewhere(entry)
      ActiveRecord::Base.connection.execute("SET LOCAL lock_timeout = '5s'")
      config = ActiveRecord::Base.connection_pool.db_config.configuration_hash
      other = PG.connect({ dbname: config[:database], host: config[:host], port: config[:port], user: config[:username], password: config[:password] }.compact)
      other.exec("BEGIN")
      other.exec_params("UPDATE entries SET amount = amount + 1 WHERE id = $1", [ entry.id ])
      yield
    ensure
      other&.exec("ROLLBACK")
      other&.close
    end

    def create_item = UpItem.create!(family: @family, name: "Up", access_token: "up-history-token")
    def client_class = Provider::Up
    def bank_class = FakeUp
    def bank_currency = "AUD"
end
