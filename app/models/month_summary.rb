# This calendar month's money in and out, compared with the same number of days
# last month, and how net worth has moved since the month began. Independent of
# the dashboard's period picker.
class MonthSummary
  def initialize(income_statement:, balance_sheet:, today: Date.current)
    @income_statement = income_statement
    @balance_sheet = balance_sheet
    @today = today
  end

  def period
    @period ||= Period.custom(start_date: today.beginning_of_month, end_date: today)
  end

  def income
    totals.income_money
  end

  def spending
    totals.expense_money
  end

  def saved
    income - spending
  end

  # Positive when more has been spent than by this day last month.
  def spending_change
    spending - previous_totals.expense_money
  end

  def net_worth_change
    balance_sheet.net_worth_series(period: period).trend&.value
  end

  private
    attr_reader :income_statement, :balance_sheet, :today

    def totals
      @totals ||= income_statement.totals_for(period)
    end

    def previous_totals
      @previous_totals ||= income_statement.totals_for(previous_period)
    end

    # A finished month is compared with the whole of the one before it.
    def previous_period
      start_date = today.prev_month.beginning_of_month
      end_date = today == today.end_of_month ? start_date.end_of_month : [ start_date + (today.day - 1), start_date.end_of_month ].min

      Period.custom(start_date: start_date, end_date: end_date)
    end
end
