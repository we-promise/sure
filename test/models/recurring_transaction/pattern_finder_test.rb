require "test_helper"

class RecurringTransaction::PatternFinderTest < ActiveSupport::TestCase
  AS_OF = Date.new(2026, 6, 17)

  # --- Frequencies ---

  test "finds a monthly bill and its due day" do
    pattern = only_pattern(monthly(6))

    assert_equal "monthly", pattern.frequency.key
    assert_equal BigDecimal("9.99"), pattern.amount
    assert_equal :fixed, pattern.amount_type
    assert_equal 6, pattern.payments.size
    assert_equal Date.new(2026, 7, 10), pattern.schedule.first_occurrence_after(AS_OF)
    assert pattern.clear?
  end

  test "finds quarterly, semiannual and annual bills" do
    { "quarterly" => [ 3, 3 ], "semiannual" => [ 6, 2 ], "annual" => [ 12, 2 ] }.each do |key, (months, count)|
      payments = every_months(months, count)

      assert_equal key, only_pattern(payments).frequency.key
      assert_empty find(payments.drop(1)), "#{key} with one payment less"
    end
  end

  test "does not read weekly or biweekly payments as monthly" do
    [ 7, 14 ].each do |days|
      (3..30).each do |count|
        assert_empty find(Array.new(count) { |index| [ AS_OF - (days * index), 25 ] }), "#{count} payments every #{days} days"
      end
    end
  end

  # --- Dates ---

  test "follows a bill due on the last day through short months and weekends" do
    pattern = only_pattern(on([ "2025-11-30", "2025-12-31", "2026-01-31", "2026-03-02", "2026-03-31", "2026-04-30", "2026-06-01" ]))

    assert pattern.clear?
    assert_equal 7, pattern.payments.size
    assert_equal Date.new(2026, 6, 30), pattern.schedule.first_occurrence_after(AS_OF)
  end

  test "accepts a late payment" do
    payments = monthly(6)
    payments[2][0] += 6

    assert only_pattern(payments).clear?
  end

  test "doubts a bill that is often late" do
    payments = monthly(6)
    payments[1][0] += 6
    payments[3][0] += 6

    assert_equal [ :late ], only_pattern(payments).doubts
  end

  test "is not affected by the order of the payments" do
    payments = monthly(8)

    assert_equal only_pattern(payments).payments.map(&:date), only_pattern(payments.reverse).payments.map(&:date)
  end

  # --- Missed payments ---

  test "keeps one bill when a payment is missing" do
    pattern = only_pattern(monthly(6).tap { |payments| payments.delete_at(2) })

    assert pattern.clear?
    assert_equal 5, pattern.payments.size
    assert_equal [ Date.new(2026, 3, 10) ], pattern.slots.reject(&:paid?).map(&:due_on)
  end

  test "doubts a bill with too many missing payments" do
    payments = monthly(7).values_at(0, 1, 3, 5, 6)

    assert_equal [ :missed ], only_pattern(payments).doubts
  end

  test "starts over after three missing payments in a row" do
    pattern = only_pattern(monthly(15).tap { |payments| payments.slice!(6, 3) })

    assert pattern.clear?
    assert_equal 6, pattern.payments.size
  end

  test "needs a longer run after a restart, so that a few regular visits are not enough" do
    assert_empty find(monthly(12).tap { |payments| payments.slice!(6, 3) })
  end

  test "does not count a payment that may still come as missing" do
    pattern = only_pattern(on([ "2026-03-14", "2026-04-14", "2026-05-14" ]))

    assert_empty pattern.slots.reject(&:paid?)
  end

  test "ignores a bill that has ended" do
    assert_empty find(monthly(12).first(10))
  end

  test "finds the new due day of a bill once it has been used for a while" do
    before = Array.new(8) { |index| [ Date.new(2025, 12, 25) - index.months, 9.99 ] }

    assert_equal 6, only_pattern(before + monthly(6)).payments.size
    assert_empty find(before + monthly(3))
  end

  # --- Prices ---

  test "keeps one bill through a price increase" do
    payments = monthly(8)
    payments.last(3).each { |payment| payment[1] = 12.99 }
    pattern = only_pattern(payments)

    assert_equal :stepped, pattern.amount_type
    assert_equal BigDecimal("12.99"), pattern.amount
    assert_equal 8, pattern.payments.size
  end

  test "finds a varying bill from five payments on" do
    amounts = [ 60, 82, 101, 74, 90 ]

    assert_equal :varying, only_pattern(monthly(5, amounts)).amount_type
    assert_empty find(monthly(4, amounts))
  end

  test "finds a bill whose price varies a little from three payments on" do
    assert only_pattern(monthly(3, [ 9.71, 9.84, 9.65 ])).clear?
  end

  test "doubts a bill with an extreme price" do
    assert_equal [ :price ], only_pattern(monthly(6, [ 50, 55, 48, 190, 45, 52 ])).doubts
    assert_empty find(monthly(6, [ 50, 55, 48, 900, 45, 52 ]))
  end

  test "finds a bill that follows the seasons" do
    assert only_pattern(monthly(12, [ 95, 60, 38, 30, 32, 55, 98, 160, 195, 205, 190, 150 ])).clear?
  end

  test "is strict about late payments when the price varies" do
    payments = monthly(8, [ 60, 82, 101, 74, 90, 66, 97, 71 ])
    payments[2][0] += 5
    assert only_pattern(payments).clear?

    payments[5][0] += 5
    assert_empty find(payments)
  end

  test "doubts a varying price that is only paid around the same day" do
    shopping = monthly(8, [ 60, 82, 101, 74, 90, 66, 97, 71 ])
    [ 1, 0, -1, 1, 0, 2, -1, 1 ].each_with_index { |days, index| shopping[index][0] += days }

    assert_equal [ :inexact_dates ], only_pattern(shopping).doubts
    assert only_pattern(shopping.map { |date, _| [ date, 9.99 ] }).clear?, "a stable price may move around"
  end

  test "a varying bill may move off weekends" do
    # Due on the 1st, which was a Sunday in February and March.
    payments = on([ "2026-02-02", "2026-03-02", "2026-04-01", "2026-05-01", "2026-06-01" ]).zip([ 60, 82, 101, 74, 90 ])

    assert only_pattern(payments.map { |(date, _), amount| [ date, amount ] }).clear?
  end

  test "keeps one bill when a missed payment is made up for with the next one" do
    payments = monthly(8)
    payments.delete_at(3)
    payments[3][1] *= 2
    pattern = only_pattern(payments)

    assert_equal 7, pattern.payments.size
    assert_equal BigDecimal("9.99"), pattern.amount
  end

  test "needs two payments to cost nearly the same" do
    assert_equal "annual", only_pattern(every_months(12, 2, [ 100, 107 ])).frequency.key
    assert_empty find(every_months(12, 2, [ 100, 130 ]))
  end

  test "doubts two payments that are not on the exact day" do
    tyre_changes = on([ "2025-12-10", "2026-06-12" ])

    assert_equal [ :inexact_dates ], only_pattern(tyre_changes).doubts
    assert only_pattern(on([ "2025-06-12", "2025-12-10", "2026-06-10" ])).clear?, "a third payment settles it"
  end

  test "finds the due day of two payments that moved off weekends" do
    # Due on the 1st, which was a Sunday in 2025.
    pattern = only_pattern(on([ "2025-06-02", "2026-06-01" ]))

    assert pattern.clear?
    assert_equal 1, pattern.schedule.expected_day_of_month
  end

  test "doubts a price far from the ones before until it was paid three times" do
    assert_equal [ :new_price ], only_pattern(monthly(3, [ 30, 90, 90 ])).doubts
    assert_equal [ :new_price ], only_pattern(monthly(3, [ 90, 30, 30 ])).doubts
    assert only_pattern(monthly(4, [ 30, 90, 90, 90 ])).clear?
    assert only_pattern(monthly(3, [ 30, 40, 40 ])).clear?, "a normal increase is fine"
  end

  test "does not doubt the usual price after a one-off" do
    salary = Array.new(14, -2400).tap { |amounts| amounts[-2] = -4800 }

    assert only_pattern(monthly(14, salary)).clear?
  end

  test "ignores payments of zero" do
    assert_empty find(monthly(6, [ 0 ]))

    free_trial = only_pattern(monthly(5, [ 0, 0, 9.99, 9.99, 9.99 ]))
    assert_equal 3, free_trial.payments.size
    assert free_trial.clear?
  end

  # --- Several bills at one payee ---

  test "tells two contracts at the same price apart" do
    patterns = find(monthly(6) + monthly(5, day: 24))

    assert_equal [ 10, 24 ], patterns.map { |pattern| pattern.schedule.expected_day_of_month }.sort
    assert patterns.all?(&:clear?)
  end

  test "tells two contracts with slightly varying prices apart" do
    patterns = find(monthly(5, [ 9.71, 9.84, 9.65 ]) + monthly(5, [ 19.42, 19.68, 19.3 ], day: 14))

    assert_equal [ 5, 5 ], patterns.map { |pattern| pattern.payments.size }
    assert patterns.all?(&:clear?)
  end

  test "tells two contracts charged on the same day apart" do
    assert_equal [ 6, 6 ], find(monthly(6) + monthly(6)).map { |pattern| pattern.payments.size }
  end

  test "does not read semimonthly pay as two incomes" do
    assert_empty find(monthly(6, [ -1500 ]) + monthly(6, [ -1500 ], day: 24))
  end

  test "finds income" do
    assert_equal(-2400, only_pattern(monthly(6, [ -2400 ])).amount)
  end

  test "tells a monthly from an annual contract" do
    patterns = find(monthly(12) + every_months(12, 2, [ 240 ]))

    assert_equal({ "monthly" => 12, "annual" => 2 }, patterns.to_h { |pattern| [ pattern.frequency.key, pattern.payments.size ] })
    assert patterns.all?(&:clear?)
  end

  # --- Bills among other purchases ---

  test "finds a subscription among other purchases" do
    assert only_pattern(monthly(4) + purchases).clear?
  end

  test "doubts a few payments picked out of many purchases" do
    assert_equal [ :few_payments ], only_pattern(monthly(3) + purchases).doubts
    assert_equal [ :few_payments ], only_pattern(every_months(12, 2, [ 89.9 ]) + purchases).doubts
  end

  test "a fixed price alone does not make a bill" do
    haircuts = [ 0, 34, 79, 108, 160, 189, 233, 280 ].map { |days| [ AS_OF - days, 25 ] }
    coffees = Array.new(200) { |index| [ AS_OF - (index * 2), 3.5 ] }

    assert_empty find(haircuts)
    assert_empty find(coffees)
  end

  test "finds nothing without payments" do
    assert_empty find([])
  end

  private
    def find(payments)
      payments = payments.each_with_index.map do |(date, amount), id|
        RecurringTransaction::PatternFinder::Payment.new(id: id, date: date, amount: amount.to_d)
      end
      RecurringTransaction::PatternFinder.new(payments, as_of: AS_OF).patterns
    end

    def only_pattern(payments)
      patterns = find(payments)
      assert_equal 1, patterns.size
      patterns.first
    end

    # Dates and amounts, oldest first. The last payment is in June 2026.
    def monthly(count, amounts = [ 9.99 ], day: 10)
      day > AS_OF.day ? every_months(1, count, amounts, last: Date.new(2026, 5, day)) : every_months(1, count, amounts, last: Date.new(2026, 6, day))
    end

    def every_months(months, count, amounts = [ 9.99 ], last: Date.new(2026, 6, 10))
      Array.new(count) { |index| [ last - ((count - 1 - index) * months).months, amounts[index % amounts.size] ] }
    end

    def on(dates, amount = 9.99)
      dates.map { |date| [ Date.parse(date), amount ] }
    end

    def purchases
      [ 8, 21, 60, 71, 118, 135, 190 ].zip([ 12.4, 71.3, 33.1, 8.75, 54, 19.2, 104.6 ]).map { |days, amount| [ AS_OF - days, amount ] }
    end
end
