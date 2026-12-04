# Works out Zakat from a list of lines on one date (R1, R1a, R1b, R10) and
# keeps every step it took, in order, so the page can explain the result.
#
# `hawl` is the Zakat::HawlTracker::Hawl that applies on `as_of`, or nil when
# no hawl has started. Zakat is due only when the hawl has ended by `as_of`
# and net wealth is at or above nisab. `amount_if_due` gives the projected
# figure even while the hawl is still running.
class Zakat::Calculator
  attr_reader :lines, :nisab, :rate, :hawl, :as_of

  def initialize(lines:, nisab:, rate:, hawl:, as_of:)
    @lines = lines
    @nisab = nisab
    @rate = rate.to_d
    @hawl = hawl
    @as_of = as_of

    mismatched = lines.reject { |line| line.amount.currency == currency }
    raise ArgumentError, "Zakat lines must be in #{currency.iso_code}: convert them first" if mismatched.any?
  end

  def currency
    nisab.currency
  end

  def asset_lines
    lines.select(&:asset?)
  end

  def deduction_lines
    lines.select(&:deduction?)
  end

  def assets_total
    sum(asset_lines)
  end

  def deductions_total
    sum(deduction_lines)
  end

  # May be negative when debts are larger than assets.
  def net
    assets_total - deductions_total
  end

  def above_nisab?
    net >= nisab.amount
  end

  def hawl_complete?
    hawl.present? && as_of >= hawl.end_date
  end

  # Zakat on today's net wealth, whether or not the hawl has ended yet.
  def amount_if_due
    above_nisab? ? net * rate : zero
  end

  def due
    due? ? amount_if_due : zero
  end

  def due?
    above_nisab? && hawl_complete?
  end

  # :due, :below_nisab or :hawl_incomplete.
  def status
    if !above_nisab?
      :below_nisab
    elsif !hawl_complete?
      :hawl_incomplete
    else
      :due
    end
  end

  def steps
    @steps ||= [
      step(:assets_total, :due, amount: assets_total, count: asset_lines.size),
      step(:deductions_total, :debts, amount: deductions_total, count: deduction_lines.size),
      step(:net, :due, assets: assets_total, deductions: deductions_total, amount: net),
      step(:nisab, :nisab, grams: nisab.grams, metal: nisab.metal, price: nisab.price_per_gram, amount: nisab.amount),
      nisab_comparison_step,
      hawl_step,
      result_step
    ]
  end

  private
    def nisab_comparison_step
      key = above_nisab? ? :above_nisab : :below_nisab
      step(key, :due, net: net, nisab: nisab.amount)
    end

    def hawl_step
      if hawl.nil?
        step(:no_hawl, :hawl_method)
      elsif hawl_complete?
        step(:hawl_complete, :due, start_date: hawl.start_date, end_date: hawl.end_date)
      else
        step(:hawl_in_progress, :due, start_date: hawl.start_date, end_date: hawl.end_date, days_left: hawl.days_left(as_of))
      end
    end

    def result_step
      case status
      when :due then step(:due, :rate, net: net, rate: rate, amount: due)
      when :hawl_incomplete then step(:due_when_hawl_completes, :rate, net: net, rate: rate, amount: amount_if_due)
      else step(:not_due, :due)
      end
    end

    def step(key, rule_key, **params)
      Zakat::Step.new(key: key, params: params, rule_key: rule_key)
    end

    def sum(selected)
      selected.sum(zero) { |line| line.amount }
    end

    def zero
      Money.new(0, currency)
    end
end
