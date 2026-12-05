class Zakat::MonthlyComponent < ApplicationComponent
  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def render?
    result.monthly.any?
  end

  # A month before the first recorded balance shows "no records" instead of
  # a zero that reads like the user had nothing.
  def recorded?(month)
    month.balance_history_available || !month.base.amount.zero?
  end
end
