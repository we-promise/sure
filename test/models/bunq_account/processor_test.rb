# frozen_string_literal: true

require "test_helper"

class BunqAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @bunq_item = BunqItem.create!(family: @family, name: "bunq", api_key: "sandbox_key")
    @bunq_account = BunqAccount.create!(
      bunq_item: @bunq_item,
      bunq_account_id: "3869952",
      name: "Bank Account",
      currency: "EUR",
      current_balance: 88.0
    )
  end

  test "does nothing for an account the user has not linked" do
    assert_nil BunqAccount::Processor.new(@bunq_account).process
  end

  test "writes the balance and currency bunq reported onto the linked account" do
    account = link(accountable: Depository.new(subtype: "checking"), currency: "USD", balance: 0)
    @bunq_account.update!(current_balance: 1500.25, currency: "EUR")

    BunqAccount::Processor.new(@bunq_account).process

    account.reload
    assert_equal 1500.25, account.balance.to_f
    assert_equal 1500.25, account.cash_balance.to_f
    assert_equal "EUR", account.currency
  end

  # bunq reports a drawn balance as negative; Sure holds a liability as positive, so the
  # same number would otherwise show as a debt of minus several hundred.
  test "stores a liability's drawn balance as a positive amount" do
    account = link(accountable: Loan.new, currency: "EUR", balance: 0)
    @bunq_account.update!(current_balance: -1250.0)

    BunqAccount::Processor.new(@bunq_account).process

    assert_equal 1250.0, account.reload.balance.to_f
  end

  test "imports the stored payments into the linked account" do
    account = link(accountable: Depository.new(subtype: "checking"), currency: "EUR", balance: 0)
    @bunq_account.update!(
      raw_transactions_payload: [ JSON.parse(Rails.root.join("test/fixtures/files/bunq/payments.json").read).first ]
    )

    result = BunqAccount::Processor.new(@bunq_account).process

    assert result[:transactions_processed]
    assert_equal 1, account.reload.entries.where(source: "bunq").count
  end

  # A payment that cannot be parsed is skipped and counted; the anchor stays the
  # provider's figure, but the account must not report success with a hole in its
  # ledger (review finding on the discarded transaction result).
  test "reports a failed payment import instead of success" do
    account = link(accountable: Depository.new(subtype: "checking"), currency: "EUR", balance: 0)
    broken = JSON.parse(Rails.root.join("test/fixtures/files/bunq/payments.json").read).first
    broken = broken.merge("id" => 999_001, "amount" => { "value" => "not-a-number", "currency" => "EUR" })
    @bunq_account.update!(raw_transactions_payload: [ broken ])

    result = BunqAccount::Processor.new(@bunq_account).process

    refute result[:success], "a failed payment must not report success"
    assert_equal 1, result[:transactions_failed]
    assert_equal 1, account.reload.entries.count, "the account itself was still processed"
  end

  test "reports no transactions for an empty payload" do
    link(accountable: Depository.new(subtype: "checking"), currency: "EUR", balance: 0)
    @bunq_account.update!(raw_transactions_payload: [])

    result = BunqAccount::Processor.new(@bunq_account).process

    refute result[:transactions_processed]
  end

  private

    def link(accountable:, currency:, balance:)
      account = Account.create!(
        family: @family, name: "bunq", accountable: accountable, balance: balance, currency: currency
      )
      AccountProvider.create!(account: account, provider: @bunq_account)
      @bunq_account.reload
      account
    end
end
