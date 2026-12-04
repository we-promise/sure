class Zakat::CalculationTableComponent < ApplicationComponent
  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def rows
    result.lines.map { |line| [ line, false ] } + result.deductions.map { |line| [ line, true ] }
  end

  def percentage(value)
    helpers.number_to_percentage(value, precision: 2, strip_insignificant_zeros: true)
  end

  def category_label(category)
    I18n.t("zakat.account_settings.edit.categories.#{category}", default: category.to_s.humanize)
  end

  def subtotal(lines)
    lines.sum { |line| line.zakatable.amount }
  end
end
