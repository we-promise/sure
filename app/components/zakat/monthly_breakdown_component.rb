class Zakat::MonthlyBreakdownComponent < ApplicationComponent
  attr_reader :monthly

  def initialize(monthly:)
    @monthly = monthly
  end
end
