# The "how it was calculated" table: one row per account line, the debts, and
# the totals that lead to the amount.
class Zakat::BreakdownComponent < ApplicationComponent
  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def currency = result.base.currency

  def assets_total
    Money.new(result.lines.select(&:counted).sum(BigDecimal("0")) { |l| l.zakatable.amount }, currency)
  end

  def deductions_total
    Money.new(result.deductions.select(&:counted).sum(BigDecimal("0")) { |l| l.zakatable.amount }, currency)
  end

  def category_label(category)
    return t("zakat.show.breakdown.unclassified") if category.blank?

    t("zakat.categories.#{category}", default: category.to_s.humanize)
  end

  def percent(value)
    number_to_percentage(value || 0, precision: 2, strip_insignificant_zeros: true)
  end

  def rate_label
    number_to_percentage(result.rate * 100, precision: 3, strip_insignificant_zeros: true)
  end

  def edit_path(line)
    helpers.edit_zakat_account_setting_path(line.account_id) if line.account_id
  end
end
