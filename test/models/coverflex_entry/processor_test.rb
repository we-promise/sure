# frozen_string_literal: true

require "test_helper"

class CoverflexEntry::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = CoverflexItem.create!(
      family: @family,
      name: "Meal wallet",
      email: "person@example.com",
      session_blob: { refresh_token: "refresh" }.to_json
    )
    @coverflex_account = CoverflexAccount.create!(
      coverflex_item: @item,
      account_id: "meal-pocket-1",
      name: "Meal wallet",
      currency: "EUR",
      current_balance: 100
    )
    @account = Account.create!(
      family: @family,
      name: "Meal wallet",
      accountable: Depository.new(subtype: "checking"),
      balance: 100,
      currency: "EUR"
    )
    AccountProvider.create!(account: @account, provider: @coverflex_account)
  end

  test "imports settled debits as expenses and credits as inflows" do
    debit = movement(id: "purchase-1", is_debit: true)
    credit = movement(id: "refund-1", is_debit: false)

    CoverflexEntry::Processor.new(debit, coverflex_account: @coverflex_account).process
    CoverflexEntry::Processor.new(credit, coverflex_account: @coverflex_account).process

    assert_equal BigDecimal("12.34"), @account.entries.find_by!(external_id: "coverflex_purchase-1").amount
    assert_equal BigDecimal("-12.34"), @account.entries.find_by!(external_id: "coverflex_refund-1").amount
  end

  test "does not import pending movements" do
    pending = movement(id: "pending-1", is_debit: true).merge(status: "PENDING")

    assert_nil CoverflexEntry::Processor.new(pending, coverflex_account: @coverflex_account).process
    assert_not @account.entries.exists?(external_id: "coverflex_pending-1")
  end

  private

    def movement(id:, is_debit:)
      {
        id: id,
        status: "COMPLETED",
        is_debit: is_debit,
        amount: { amount: 1234, currency: "EUR" },
        executed_at: "2026-12-01T10:00:00Z",
        description: "Meal"
      }
    end
end
