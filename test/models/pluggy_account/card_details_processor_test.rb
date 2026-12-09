# frozen_string_literal: true

require "test_helper"

class PluggyAccount::CardDetailsProcessorTest < ActiveSupport::TestCase
  setup do
    @pluggy_account = pluggy_accounts(:one)
    @pluggy_account.update!(account_type: "CREDIT", raw_bills_payload: [
      { "id" => "nov", "dueDate" => "2026-11-10T00:00:00.000Z", "billClosingDate" => "2026-11-03T00:00:00.000Z", "minimumPaymentAmount" => 500 },
      { "id" => "dec", "dueDate" => "2026-12-11T00:00:00.000Z", "billClosingDate" => "2026-12-04T00:00:00.000Z", "minimumPaymentAmount" => 888.3796 }
    ])
    @account = @pluggy_account.pluggy_item.family.accounts.create!(
      name: "Cartão", balance: 0, currency: "BRL", accountable: CreditCard.new
    )
    AccountProvider.create!(account: @account, provider: @pluggy_account)
  end

  test "the latest bill gives the card its minimum payment, due day and closing day" do
    PluggyAccount::CardDetailsProcessor.new(@pluggy_account.reload).process

    card = @account.reload.accountable
    assert_equal BigDecimal("888.38"), card.minimum_payment
    assert_equal 11, card.due_day
    assert_equal 4, card.statement_close_day
  end

  test "days the card already has, and details the user locked, are kept" do
    card = @account.accountable
    card.update!(due_day: 15, minimum_payment: 100)
    card.lock_attr!(:minimum_payment)

    PluggyAccount::CardDetailsProcessor.new(@pluggy_account.reload).process

    card.reload
    assert_equal 15, card.due_day
    assert_equal BigDecimal("100"), card.minimum_payment
    assert_equal 4, card.statement_close_day
  end

  test "a card with no bills read is left as it is" do
    @pluggy_account.update!(raw_bills_payload: nil)

    PluggyAccount::CardDetailsProcessor.new(@pluggy_account.reload).process

    card = @account.reload.accountable
    assert_nil card.minimum_payment
    assert_nil card.due_day
  end
end
