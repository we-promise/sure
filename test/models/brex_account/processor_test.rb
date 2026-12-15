# frozen_string_literal: true

require "test_helper"

class BrexAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @brex_item = brex_items(:one)
    @account = @family.accounts.create!(
      name: "Brex Card",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.new
    )
    @brex_account = @brex_item.brex_accounts.create!(
      account_id: BrexAccount.card_account_id,
      account_kind: "card",
      name: "Brex Card",
      currency: "USD",
      current_balance: 10,
      available_balance: 1_000,
      account_limit: 1_500
    )
    AccountProvider.create!(account: @account, provider: @brex_account)
    BrexAccount::Transactions::Processor.any_instance.stubs(:process).returns({})
  end

  test "stores the provider credit limit alongside the available balance" do
    BrexAccount::Processor.new(@brex_account).process

    @account.reload
    assert_equal BigDecimal("1500"), @account.accountable.credit_limit
    assert_equal BigDecimal("1000"), @account.accountable.available_credit
  end

  test "stores the provider credit limit when the available balance is omitted" do
    @brex_account.update!(available_balance: nil)

    BrexAccount::Processor.new(@brex_account).process

    @account.reload
    assert_equal BigDecimal("1500"), @account.accountable.credit_limit
    assert_nil @account.accountable.available_credit
  end

  test "keeps a manually locked credit limit" do
    card = @account.accountable
    card.update!(credit_limit: 9_999)
    card.lock_attr!(:credit_limit)

    BrexAccount::Processor.new(@brex_account).process

    card.reload
    assert_equal BigDecimal("9999"), card.credit_limit
    assert_equal BigDecimal("1000"), card.available_credit
  end
end
