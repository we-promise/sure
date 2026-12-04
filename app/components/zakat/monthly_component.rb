class Zakat::MonthlyComponent < ApplicationComponent
  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def render?
    result.monthly.any?
  end
end
