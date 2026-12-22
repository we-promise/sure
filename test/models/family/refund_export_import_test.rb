require "test_helper"

# Refund links through a family export and import (all.ndjson).
class Family::RefundExportImportTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @purchase = create_transaction(account: accounts(:credit_card), name: "Export shoes", amount: 100, date: 20.days.ago.to_date, category: categories(:food_and_drink))
    @refund = create_transaction(account: accounts(:depository), name: "Export shoes back", amount: -30, date: 5.days.ago.to_date)
    @target = Family.create!(name: "Import target", currency: "USD")
  end

  test "a link and a turned-down pair survive a round trip" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    other = create_transaction(account: accounts(:depository), name: "Turned down", amount: -10, date: 4.days.ago.to_date)
    RejectedRefund.create!(inflow_transaction: other.transaction, outflow_transaction: @purchase.transaction)

    summary = import(export)[:summary]

    link = imported("Export shoes back").refund_as_inflow
    assert link.confirmed?
    assert_equal imported("Export shoes"), link.outflow_transaction
    assert_equal imported("Export shoes").category_id, link.inflow_transaction.category_id
    assert_equal 1, summary.dig("refunds", "created")
    assert RejectedRefund.exists?(inflow_transaction_id: imported("Turned down").id, outflow_transaction_id: imported("Export shoes").id)
  end

  test "a link to a part of a split purchase goes to the imported part" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    @purchase.split_refunded_once!([ { name: "Left shoe", amount: 60 }, { name: "Right shoe", amount: 40 } ], refund_parts: { @refund.entryable_id => 1 })

    import(export)

    assert_equal "Right shoe", imported("Export shoes back").refund_as_inflow.purchase_entry.name
  end

  test "a pair turned down before its purchase was split survives" do
    RejectedRefund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction)
    @purchase.split_once!([ { name: "Left shoe", amount: 60 }, { name: "Right shoe", amount: 40 } ])

    import(export)

    assert RejectedRefund.exists?(inflow_transaction_id: imported("Export shoes back").id, outflow_transaction_id: imported("Export shoes").id)
  end

  test "a replayed import leaves a linked refund in its purchase's category" do
    lines = [
      { type: "Account", data: { id: "a", name: "Checking", balance: "1000", currency: "USD", accountable_type: "Depository" } },
      { type: "Transaction", data: { id: "out", account_id: "a", date: "2024-01-10", amount: "50.00", name: "Bought", currency: "USD" } },
      { type: "Transaction", data: { id: "in", account_id: "a", date: "2024-01-20", amount: "-25.00", name: "Returned", currency: "USD" } },
      { type: "Refund", data: { id: "r", inflow_transaction_id: "in", outflow_transaction_id: "out" } }
    ].map(&:to_json)
    session = @target.import_sessions.create!(expected_chunks: 1)
    Family::DataImporter.new(@target, lines.join("\n"), import_session: session).import!
    category = @target.categories.create!(name: "Shoes", color: "#787878")
    imported("Bought").update!(category: category)

    # With the link's record in the chunk, and without it.
    [ [ 0, 2, 3 ], [ 0, 2 ] ].each do |chunk|
      Family::DataImporter.new(@target, lines.values_at(*chunk).join("\n"), import_session: session).import!
      assert_equal category, imported("Returned").category
    end

    # A replay of the purchase gives both the file's category.
    Family::DataImporter.new(@target, lines.values_at(0, 1).join("\n"), import_session: session).import!
    assert_equal [ nil, nil ], [ imported("Bought"), imported("Returned") ].map(&:category)
  end

  test "a link kept after its refund was excluded is restored" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    @refund.update!(excluded: true)

    import(export)

    assert imported("Export shoes back").refund?
  end

  test "a refund with no purchase survives a round trip, and money going out is never imported as one" do
    @refund.transaction.update!(kind: "refund")

    import(export)

    assert imported("Export shoes back").refund?

    lines = [
      { type: "Account", data: { id: "a", name: "Checking", balance: "1000", currency: "USD", accountable_type: "Depository" } },
      { type: "Transaction", data: { id: "out", account_id: "a", date: "2024-01-10", amount: "50.00", name: "Wrongly marked", currency: "USD", kind: "refund" } }
    ].map(&:to_json).join("\n")
    import(lines)

    assert imported("Wrongly marked").standard?
  end

  test "suggestions are not exported" do
    Refund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "pending")

    assert_no_match(/"type":"Refund"/, export)
  end

  test "a link that can't be restored is skipped and its refund stays a refund with no purchase" do
    lines = [
      { type: "Account", data: { id: "a", name: "Checking", balance: "1000", currency: "USD", accountable_type: "Depository" } },
      { type: "Transaction", data: { id: "in", account_id: "a", date: "2024-01-20", amount: "-25.00", name: "Lone refund", currency: "USD", kind: "refund" } },
      { type: "Transaction", data: { id: "in2", account_id: "a", date: "2024-01-20", amount: "-25.00", name: "Not a purchase", currency: "USD" } },
      { type: "Refund", data: { id: "r1", inflow_transaction_id: "in", outflow_transaction_id: "missing" } },
      { type: "Refund", data: { id: "r2", inflow_transaction_id: "in", outflow_transaction_id: "in2" } }
    ].map(&:to_json).join("\n")
    session = @target.import_sessions.create!(expected_chunks: 1)

    result = Family::DataImporter.new(@target, lines, import_session: session).import!

    assert_equal 2, result[:summary].dig("refunds", "skipped")
    assert imported("Lone refund").refund?
    assert_not imported("Lone refund").linked_refund?
  end

  test "importing a link twice keeps one" do
    lines = [
      { type: "Account", data: { id: "a", name: "Checking", balance: "1000", currency: "USD", accountable_type: "Depository" } },
      { type: "Transaction", data: { id: "out", account_id: "a", date: "2024-01-10", amount: "50.00", name: "Bought", currency: "USD" } },
      { type: "Transaction", data: { id: "in", account_id: "a", date: "2024-01-20", amount: "-25.00", name: "Returned", currency: "USD" } },
      *Array.new(2) { { type: "Refund", data: { id: "r", inflow_transaction_id: "in", outflow_transaction_id: "out" } } }
    ].map(&:to_json).join("\n")

    summary = import(lines)[:summary]

    assert_equal 1, summary.dig("refunds", "created")
    assert_equal 1, summary.dig("refunds", "updated")
    assert_equal 1, Refund.where(outflow_transaction_id: imported("Bought").id).count
  end

  private
    def export
      Zip::File.open_buffer(Family::DataExporter.new(@family).generate_export) { |zip| return zip.read("all.ndjson").force_encoding("UTF-8") }
    end

    def import(ndjson)
      Family::DataImporter.new(@target, ndjson).import!
    end

    def imported(name)
      @target.transactions.joins(:entry).find_by!(entries: { name: name })
    end
end
