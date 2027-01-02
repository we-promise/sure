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
  tests_explicit_windows

  test "a balance that setup reads while the payments are fetched is left to the next sync" do
    account = link
    sync
    travel 1.day
    @bank.after_balance = -> { provider_account.update!(current_balance: 11_800) }
    sync

    assert_left_to_the_next_sync account
  end

  test "a balance that setup reads before the payments are fetched is left to the next sync" do
    account = link
    sync
    travel 1.day
    # The importer calls this between saving the accounts and fetching payments.
    MercuryItem::Importer.any_instance.expects(:unrefreshed_linked_credit_accounts_count)
      .with { provider_account.update!(current_balance: 11_800) }.returns(0)
    sync
    MercuryItem::Importer.any_instance.unstub(:unrefreshed_linked_credit_accounts_count)

    assert_left_to_the_next_sync account
  end

  private
    def assert_left_to_the_next_sync(account)
      assert_equal [ [ "current_anchor", "2026-12-26", 12_000 ] ], recorded(account)

      @bank.after_balance = nil
      @bank.balance = 11_800
      @bank.payments += payments({ "2026-12-27" => -200 })
      sync
      assert_equal [ [ "current_anchor", "2026-12-27", 11_800 ] ], recorded(account)
      assert_balances HISTORY.merge("2026-12-27" => 11_800), account
    end

    def create_item = MercuryItem.create!(family: @family, name: "Mercury", token: "mercury-history-token")
    def client_class = Provider::Mercury
    def bank_class = FakeMercury
end
