require "test_helper"

class Zakat::HawlEngineTest < ActiveSupport::TestCase
  GOLD_PRICE = BigDecimal("65.7")
  NISAB = 85 * GOLD_PRICE # 5584.5 (T1)
  RATE = BigDecimal("0.025")
  START = Date.new(2025, 1, 1)

  # Builds one Day per calendar day from a block that maps day index -> base.
  def series(days:, nisab: NISAB)
    (0..days).map do |i|
      Zakat::HawlEngine::Day.new(date: START + i, base: BigDecimal(yield(i).to_s), nisab: nisab)
    end
  end

  def run_engine(days, mode:, as_of: nil, anchor: nil)
    Zakat::HawlEngine.new(days: days, mode: mode, rate: RATE, hawl_length: 354,
                          as_of: as_of, anchor: anchor).call
  end

  test "T1 nisab is 85 grams of gold at the day's price" do
    assert_equal BigDecimal("5584.5"), NISAB
  end

  test "T4 savings that never reach nisab owe nothing" do
    days = series(days: 360) { |i| [ (i / 30 + 1) * 100, 1200 ].min }

    %i[endpoints continuous].each do |mode|
      outcome = run_engine(days, mode: mode)
      assert_equal :below_nisab, outcome.status, mode
      assert_equal 0, outcome.due_amount
      assert_nil outcome.running
    end
  end

  test "T5 a stable balance for a full year owes 2.5 percent under both presets" do
    days = series(days: 354) { 10_000 }

    %i[endpoints continuous].each do |mode|
      outcome = run_engine(days, mode: mode)
      assert_equal :due, outcome.status, mode
      assert_equal BigDecimal("250"), outcome.due_amount, mode
      assert_equal 0, outcome.advance_amount, mode
      assert_equal START, outcome.completed.start
      assert_equal START + 354, outcome.completed.end_date
    end
  end

  test "T6 growing wealth: Hanafi pays on the end, Shafi'i on the minimum plus an optional advance" do
    # 10,000 then +500 every 29 days: 12 steps land by day 348, ending at 16,000.
    days = series(days: 354) { |i| 10_000 + [ i / 29, 12 ].min * 500 }

    hanafi = run_engine(days, mode: :endpoints)
    assert_equal :due, hanafi.status
    assert_equal BigDecimal("400"), hanafi.due_amount
    assert_equal 0, hanafi.advance_amount

    shafii = run_engine(days, mode: :continuous)
    assert_equal :due, shafii.status
    assert_equal BigDecimal("250"), shafii.due_amount
    assert_equal BigDecimal("150"), shafii.advance_amount
  end

  test "T8 a dip below nisab mid-year: Hanafi ignores it, Shafi'i restarts the year" do
    days = series(days: 354) { |i| (150...160).cover?(i) ? 4_000 : 10_000 }

    hanafi = run_engine(days, mode: :endpoints)
    assert_equal :due, hanafi.status
    assert_equal BigDecimal("250"), hanafi.due_amount

    shafii = run_engine(days, mode: :continuous)
    assert_equal :hawl_running, shafii.status
    assert_equal START + 160, shafii.running.start
    assert_equal START + 160 + 354, shafii.running.end_date
    assert_equal 160, shafii.running.days_remaining
    assert_includes shafii.restarts, START + 150
  end

  test "T9 wealth reaching zero restarts the year under both presets" do
    days = series(days: 354) { |i| i == 100 ? 0 : 10_000 }

    %i[endpoints continuous].each do |mode|
      outcome = run_engine(days, mode: mode)
      assert_equal :hawl_running, outcome.status, mode
      assert_equal START + 101, outcome.running.start, mode
    end
  end

  test "Hanafi year that ends below nisab owes nothing and waits for nisab again" do
    days = series(days: 400) { |i| i >= 350 && i < 380 ? 3_000 : 10_000 }

    outcome = run_engine(days, mode: :endpoints)
    assert_equal :hawl_running, outcome.status
    assert_nil outcome.completed
    assert_equal START + 380, outcome.running.start
    assert_includes outcome.restarts, START + 354
  end

  test "a running year projects what will be due at the current balances" do
    days = series(days: 200) { |i| i < 100 ? 10_000 : 12_000 }

    hanafi = run_engine(days, mode: :endpoints)
    assert_equal :hawl_running, hanafi.status
    assert_equal 154, hanafi.running.days_remaining
    assert_equal BigDecimal("300"), hanafi.projected_due

    shafii = run_engine(days, mode: :continuous)
    assert_equal BigDecimal("250"), shafii.projected_due
    assert_equal BigDecimal("50"), shafii.projected_advance
  end

  test "after a completed year a new one starts on its last day" do
    days = series(days: 500) { 10_000 }

    outcome = run_engine(days, mode: :continuous)
    assert_equal :due, outcome.status
    assert_equal START + 354, outcome.running.start
    assert_equal START + 708, outcome.running.end_date
  end

  test "two unbroken years starting on the first data day still flag the estimated start" do
    outcome = run_engine(series(days: 708) { 10_000 }, mode: :continuous)

    assert_equal :due, outcome.status
    assert_equal START + 354, outcome.completed.start
    assert_includes outcome.warnings, :missing_history
  end

  test "a year that starts after a dip is not flagged as estimated" do
    outcome = run_engine(series(days: 300) { |i| i == 20 ? 1_000 : 10_000 }, mode: :continuous)

    assert_equal START + 21, outcome.running.start
    assert_empty outcome.warnings
  end

  test "as_of ignores later days" do
    days = series(days: 500) { 10_000 }

    outcome = run_engine(days, mode: :endpoints, as_of: START + 200)
    assert_equal :hawl_running, outcome.status
    assert_equal 154, outcome.running.days_remaining
  end

  test "an anchor date sets the earliest start and silences the missing history warning" do
    days = series(days: 300) { 10_000 }

    without_anchor = run_engine(days, mode: :continuous)
    assert_includes without_anchor.warnings, :missing_history

    anchored = run_engine(days, mode: :continuous, anchor: START + 30)
    assert_equal START + 30, anchored.running.start
    assert_empty anchored.warnings
  end

  test "nisab that changes with the gold price is checked day by day" do
    days = (0..200).map do |i|
      nisab = i == 120 ? BigDecimal("11000") : NISAB
      Zakat::HawlEngine::Day.new(date: START + i, base: BigDecimal("10000"), nisab: nisab)
    end

    assert_equal START, run_engine(days, mode: :endpoints).running.start
    assert_equal START + 121, run_engine(days, mode: :continuous).running.start
  end

  test "no data means below nisab with a missing history warning" do
    outcome = run_engine([], mode: :endpoints)
    assert_equal :below_nisab, outcome.status
    assert_includes outcome.warnings, :missing_history
  end
end
