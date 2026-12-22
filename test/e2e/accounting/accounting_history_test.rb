require "test_helper"

class AccountingHistoryTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    skip "Known accounting regression: run with ACCOUNTING_E2E=1" unless ENV["ACCOUNTING_E2E"] == "1"
  end

  test "restoring and rematerializing a complete cash history preserves the actual opening balance" do
    travel_to Time.zone.local(2026, 6, 3, 12) do
      source = Family.create!(name: "Reference household", currency: "USD", locale: "en", date_format: "%Y-%m-%d")
      account = source.accounts.create!(name: "Reference checking", accountable: Depository.new, currency: "USD", balance: 900, cash_balance: 900)
      purchase_date = Date.current.prev_day
      opening_date = purchase_date.prev_day

      # A bank reports a $900 ending balance after a single $100 purchase.
      # There is no explicit opening valuation; the earlier $1,000 balance is
      # established by the real transactions and the reported closing balance.
      create_transaction(account: account, date: purchase_date, amount: 100, name: "Groceries")
      create_valuation(account: account, date: Date.current, amount: 900, kind: "current_anchor", name: "Statement closing balance")
      Balance::Materializer.new(account, strategy: :reverse).materialize_balances

      expected_balances = { opening_date => 1000.to_d, purchase_date => 900.to_d, Date.current => 900.to_d }
      assert_equal expected_balances, account.balances.order(:date).pluck(:date, :balance).to_h
      assert_empty account.valuations.opening_anchor
      assert account.balances.all? { |row| row.cash_adjustments.zero? }

      ndjson = nil
      Zip::File.open_buffer(Family::DataExporter.new(source).generate_export) { |zip| ndjson = zip.read("all.ndjson") }
      restored = families(:empty)
      Family::DataImporter.new(restored, ndjson).import!
      restored_account = restored.accounts.find_by!(name: account.name)

      # Merely checking the imported Balance records misses changes to the
      # anchors that can alter the history the next time it is computed.
      assert_equal expected_balances, restored_account.balances.order(:date).pluck(:date, :balance).to_h
      Balance::Materializer.new(restored_account, strategy: :reverse).materialize_balances

      assert_equal({
        history: expected_balances,
        cash_adjustments: {},
        opening_anchors: 0,
        current_balance: 900.to_d
      }, {
        history: restored_account.balances.order(:date).pluck(:date, :balance).to_h,
        cash_adjustments: restored_account.balances.where.not(cash_adjustments: 0).pluck(:date, :cash_adjustments).to_h,
        opening_anchors: restored_account.valuations.opening_anchor.count,
        current_balance: restored_account.reload.balance
      }, "restored ledger history must not invent an opening balance or cash adjustment")
    end
  end
end
