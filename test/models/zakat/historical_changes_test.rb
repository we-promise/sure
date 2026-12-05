require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

# Editing the past must change the answer: zakat is recomputed from Sure's own
# synced balances, so a back-dated transaction that is created, edited,
# deleted or imported moves the result. Nisab is 5,000 (50 g x 100), the
# account opens with 10,000 on 2025-06-01, the hawl completes on 2026-05-21.
class Zakat::HistoricalChangesTest < ActiveSupport::TestCase
  include ZakatTestHelper

  AS_OF = Date.new(2026, 11, 30)
  OPENED = Date.new(2025, 6, 1)

  setup do
    @user = zakat_user
    zakat_prices(@user, gold: 100, silver: 1, on: Date.new(2023, 1, 1))
    @account = Account.create_and_sync(
      { family: @user.family, owner: @user, name: "History", balance: 10_000, currency: "USD", accountable_type: "Depository", accountable_attributes: {} },
      skip_initial_sync: true, opening_balance_date: OPENED
    )
    sync!
  end

  test "baseline: 10,000 held for the whole hawl owes 250" do
    assert_equal BigDecimal("250"), result.zakat_due
  end

  test "creating, editing and deleting a back-dated withdrawal recalculates" do
    entry = @account.entries.create!(date: Date.new(2026, 1, 15), amount: 6_000, currency: "USD", name: "Back-dated withdrawal", entryable: Transaction.new)
    sync!
    assert_equal :below_nisab, result.status                     # 4,000 < 5,000 from 2026-01-15: hawl broken
    assert_equal 0, result.zakat_due

    entry.update!(amount: 1_000)
    sync!
    assert_equal BigDecimal("225"), result.zakat_due              # 9,000 x 2.5%

    entry.destroy!
    sync!
    assert_equal BigDecimal("250"), result.zakat_due
  end

  test "a withdrawal after the due date does not change what was due" do
    @account.entries.create!(date: Date.new(2026, 11, 1), amount: 6_000, currency: "USD", name: "Later withdrawal", entryable: Transaction.new)
    sync!

    assert_equal BigDecimal("250"), result.zakat_due              # assessed on 2026-05-21 at 10,000
  end

  test "an imported back-dated transaction recalculates" do
    import = @user.family.imports.create!(
      type: "TransactionImport", account: @account, date_format: "%Y-%m-%d", signage_convention: "inflows_positive",
      date_col_label: "date", amount_col_label: "amount", name_col_label: "name",
      raw_file_str: "date,amount,name\n2026-01-15,-6000,Imported withdrawal\n"
    )
    import.generate_rows_from_csv
    import.reload.publish
    assert_equal "complete", import.reload.status, import.error
    sync!

    assert_equal 1, @account.entries.where(name: "Imported withdrawal").count
    assert_equal :below_nisab, result.status
  end

  test "a EUR transaction inside a USD account counts at its dated rate" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2025, 7, 1), rate: BigDecimal("1.10"))
    @account.entries.create!(date: Date.new(2025, 7, 1), amount: -1_000, currency: "EUR", name: "EUR deposit", entryable: Transaction.new)
    sync!

    assert_equal BigDecimal("11100"), result.zakatable_wealth     # 10,000 + 1,000 EUR x 1.10
    assert_equal BigDecimal("277.5"), result.zakat_due
  end

  private
    def sync!
      @account.syncs.create!.perform
      @account.reload
    end

    def result
      profile = Zakat::Profile.new(madhab: "contemporary", param_overrides: { "gold_grams" => "50" })
      Zakat::Calculator.new(Zakat::Dataset.new(user: @user, as_of: AS_OF), profile: profile).result
    end
end
