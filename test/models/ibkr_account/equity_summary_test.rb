require "test_helper"

class IbkrAccount::EquitySummaryTest < ActiveSupport::TestCase
  fixtures :ibkr_items, :ibkr_accounts

  setup do
    @ibkr_account = ibkr_accounts(:main_account)
  end

  test "a statement keeps the stored NAV for days it does not report and replaces the days it does" do
    @ibkr_account.update!(raw_equity_summary_payload: [
      nav("2024-06-03", "500.00"),
      nav("2025-05-08", "900.00"),
      nav("2025-05-09", "910.00")
    ])

    @ibkr_account.upsert_from_ibkr_statement!(statement([ nav("2025-05-09", "915.00"), nav("2025-05-12", "920.00") ]))

    assert_equal [ %w[2024-06-03 500.00], %w[2025-05-08 900.00], %w[2025-05-09 915.00], %w[2025-05-12 920.00] ],
                 stored_rows
    assert_equal Date.new(2024, 6, 3), @ibkr_account.reload.equity_summary_start_date
  end

  test "a statement without NAV rows keeps the stored ones" do
    @ibkr_account.update!(raw_equity_summary_payload: [ nav("2025-05-08", "900.00") ])

    @ibkr_account.upsert_from_ibkr_statement!(statement([]))

    assert_equal [ %w[2025-05-08 900.00] ], stored_rows
  end

  test "merging an older window adds its days and moves the start back" do
    @ibkr_account.upsert_from_ibkr_statement!(statement([ nav("2025-05-08", "900.00") ]))
    assert_equal Date.new(2025, 5, 8), @ibkr_account.equity_summary_start_date

    # Adjacent windows can both report their boundary day; the rows are keyed by day and currency.
    @ibkr_account.merge_equity_summary!([ nav("2024-05-08", "700.00"), nav("2025-05-08", "900.00") ])

    assert_equal [ %w[2024-05-08 700.00], %w[2025-05-08 900.00] ], stored_rows
    assert_equal Date.new(2024, 5, 8), @ibkr_account.reload.equity_summary_start_date
  end

  test "the start date skips zero NAV, other currencies and BASE_SUMMARY rows" do
    @ibkr_account.merge_equity_summary!([
      nav("2023-01-03", "0"),
      nav("2023-01-04", "400.00", currency: "USD"),
      nav("2023-01-05", "400.00", currency: "BASE_SUMMARY"),
      { "report_date" => "2023-01-06", "total" => "450.00" }
    ])

    assert_equal 4, @ibkr_account.reload.raw_equity_summary_payload.size
    assert_equal Date.new(2023, 1, 6), @ibkr_account.equity_summary_start_date
  end

  test "a restated row without a usable total keeps the stored one, and a zero total replaces it" do
    @ibkr_account.update!(raw_equity_summary_payload: [ nav("2025-05-08", "900.00"), nav("2025-05-09", "910.00") ])

    @ibkr_account.merge_equity_summary!([ nav("2025-05-08", nil), nav("2025-05-09", "N/A") ])
    assert_equal [ %w[2025-05-08 900.00], %w[2025-05-09 910.00] ], stored_rows

    @ibkr_account.merge_equity_summary!([ nav("2025-05-09", "0") ])
    assert_equal [ %w[2025-05-08 900.00], %w[2025-05-09 0] ], stored_rows
  end

  test "records whether the latest statement reported NAV" do
    @ibkr_account.upsert_from_ibkr_statement!(statement([ nav("2025-05-08", "900.00") ]))
    assert @ibkr_account.reload.current_statement_reports_equity_summary?

    @ibkr_account.upsert_from_ibkr_statement!(statement([ nav("2025-05-09", "910.00", currency: "BASE_SUMMARY") ]))
    assert_not @ibkr_account.reload.current_statement_reports_equity_summary?
    assert_equal [ %w[2025-05-08 900.00], %w[2025-05-09 910.00] ], stored_rows
  end

  test "rows without a currency keep the base currency of the statement they came from" do
    @ibkr_account.update!(raw_equity_summary_payload: [ { "report_date" => "2025-05-08", "total" => "900.00" } ])

    @ibkr_account.upsert_from_ibkr_statement!(statement([ { "report_date" => "2025-05-09", "total" => "1000.00" } ]).merge(currency: "USD"))
    @ibkr_account.merge_equity_summary!([ { "report_date" => "2024-05-08", "total" => "700.00" } ], statement_currency: "EUR")

    assert_equal [ %w[2024-05-08 EUR], %w[2025-05-08 CHF], %w[2025-05-09 USD] ],
                 @ibkr_account.reload.raw_equity_summary_payload.map { |row| [ row["report_date"], row["currency"] ] }
    assert_equal Date.new(2025, 5, 9), @ibkr_account.equity_summary_start_date, "only base-currency (USD) rows start the history"
  end

  private

    def nav(date, total, currency: "CHF")
      { "currency" => currency, "report_date" => date, "total" => total }
    end

    def statement(equity_summary)
      { ibkr_account_id: "U1234567", name: "U1234567", currency: "CHF", current_balance: 920, cash_balance: 100,
        statement: { "from_date" => "2025-05-08", "to_date" => "2026-05-08" }, report_date: Date.new(2026, 5, 8),
        equity_summary_in_base: equity_summary }
    end

    def stored_rows
      @ibkr_account.reload.raw_equity_summary_payload.map { |row| [ row["report_date"], row["total"] ] }
    end
end
