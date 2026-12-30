# The frequencies detection looks for, and how many payments each needs. The keys are the ones
# FrequencyPreset uses.
class RecurringTransaction::Frequency < Data.define(:key, :months, :min_payments)
  # A payment may show up this long after it was due before the bill counts as ended.
  GRACE_DAYS = 14

  ALL = [
    new(key: "monthly", months: 1, min_payments: 3),
    new(key: "quarterly", months: 3, min_payments: 3),
    new(key: "semiannual", months: 6, min_payments: 2),
    new(key: "annual", months: 12, min_payments: 2)
  ].freeze

  # `due_day` 31 is the last day in shorter months. `anchor_date` picks the months that count.
  def schedule(due_day:, anchor_date:)
    rule = RecurringTransaction::Schedule::Rule.new(
      frequency: "monthly", interval: months, day_of_month: due_day, weekday: nil, weekday_ordinal: nil, month_of_year: nil
    )
    RecurringTransaction::Schedule.new(expected_day_of_month: due_day, rules: [ rule ], anchor_date: anchor_date)
  end

  def running?(last_paid_on, as_of:)
    as_of <= last_paid_on.advance(months: months) + GRACE_DAYS
  end
end
