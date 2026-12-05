# The same records under both presets, side by side, with the rules that make
# them differ.
class Zakat::ComparisonComponent < ApplicationComponent
  # Hawl, debts, jewelry and combining gold with silver are where the two
  # presets part ways.
  DIFFERING_RULES = %w[R6 R7 R20 R21 R10 R5].freeze

  attr_reader :results, :current, :what_if

  def initialize(results:, current:, what_if: {})
    @results = results
    @current = current.to_sym
    @what_if = what_if
  end

  def render?
    results.size == 2 && results.values.none? { |r| r.status == :needs_price }
  end

  def shafii = results.fetch(:shafii)
  def hanafi = results.fetch(:hanafi)

  def difference
    gap = (hanafi.zakat_due.amount - shafii.zakat_due.amount).abs
    Money.new(gap, shafii.zakat_due.currency)
  end

  def same?
    difference.amount.zero? && shafii.status == hanafi.status
  end

  def higher_madhab
    hanafi.zakat_due.amount > shafii.zakat_due.amount ? :hanafi : :shafii
  end

  # Under Shafi'i, money that arrived during the year is not forgiven: its zakat
  # falls due once that money completes its own year, so the gap is mostly timing.
  def deferred_advance
    advance = shafii.zakat_advance
    advance if higher_madhab == :hanafi && advance.amount.positive?
  end

  def rule_ids
    DIFFERING_RULES
  end

  def preview_path(madhab)
    helpers.zakat_path({ madhab: madhab, what_if: what_if.presence }.compact)
  end
end
