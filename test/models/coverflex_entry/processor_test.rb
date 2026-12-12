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

  test "rejects malformed settled movements rather than silently dropping them" do
    valid = movement(id: "purchase-1", is_debit: true)
    [
      valid.except(:id),
      valid.except(:is_debit),
      valid.merge(is_debit: "invalid"),
      valid.merge(amount: { amount: "invalid" }),
      valid.merge(amount: { amount: "NaN" }),
      valid.merge(amount: nil),
      valid.merge(executed_at: "invalid")
    ].each do |data|
      assert_raises(Provider::Coverflex::MalformedResponseError) do
        CoverflexEntry::Processor.new(data, coverflex_account: @coverflex_account).process
      end
    end
    assert_not @account.entries.exists?(external_id: "coverflex_purchase-1")
  end

  test "reports a malformed settled movement with account context and rolls back processing" do
    @coverflex_account.update!(raw_transactions_payload: [ movement(id: "bad", is_debit: true).except(:executed_at) ])

    result = @item.process_accounts.sole

    assert_not result[:success]
    incident = DebugLogEntry.find_by!(message: "Failed to process Coverflex account")
    assert_equal @coverflex_account.account_provider.id, incident.account_provider_id
    assert_equal "Provider::Coverflex::MalformedResponseError", incident.metadata["error_class"]
    assert_not @account.entries.exists?(external_id: "coverflex_bad")
  end

  test "removes a previously imported movement once it is cancelled" do
    CoverflexEntry::Processor.new(movement(id: "purchase-2", is_debit: true), coverflex_account: @coverflex_account).process
    assert @account.entries.exists?(external_id: "coverflex_purchase-2")

    cancelled = movement(id: "purchase-2", is_debit: true).merge(status: "cancelled")
    CoverflexEntry::Processor.new(cancelled, coverflex_account: @coverflex_account).process

    assert_not @account.entries.exists?(external_id: "coverflex_purchase-2")
  end

  test "uses merchant_name for the transaction name and merchant" do
    data = movement(id: "purchase-3", is_debit: true).except(:description).merge(merchant_name: "Cantina Lda")

    CoverflexEntry::Processor.new(data, coverflex_account: @coverflex_account).process

    entry = @account.entries.find_by!(external_id: "coverflex_purchase-3")
    assert_equal "Cantina Lda", entry.name
    assert_equal "Cantina Lda", entry.transaction.merchant&.name
  end

  test "combines distinct merchant and description without duplicating matching names" do
    [
      [ { merchant: { name: "Cantina" }, description: "Lunch payment" }, "Cantina - Lunch payment" ],
      [ { merchant_name: "Cantina", description: "Cantina" }, "Cantina" ],
      [ { merchant_name: "Cantina", description: nil }, "Cantina" ],
      [ { merchant_name: nil, description: "Lunch payment" }, "Lunch payment" ]
    ].each_with_index do |(attributes, expected), index|
      data = movement(id: "name-#{index}", is_debit: true).merge(attributes)
      CoverflexEntry::Processor.new(data, coverflex_account: @coverflex_account).process
      assert_equal expected, @account.entries.find_by!(external_id: "coverflex_name-#{index}").name
    end
  end

  private

    def movement(id:, is_debit:)
      {
        id: id,
        status: "confirmed",
        is_debit: is_debit,
        amount: { amount: 1234, currency: "EUR" },
        executed_at: "2026-12-01T10:00:00Z",
        description: "Meal"
      }
    end
end
