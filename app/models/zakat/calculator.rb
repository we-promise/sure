# Works out Zakat from a list of lines on one date (R1, R1a, R1b, R10) and
# keeps every step it took, in order, so the page can explain the result.
#
# This is the calculation entry point, so it refuses any calendar, hawl method
# or nisab metal that Zakat::Rules does not know. The explanation starts with
# the three choices in use, each described in its own terms.
#
# `hawl` is the Zakat::HawlTracker::Hawl that applies on `as_of`, or nil when
# no hawl has started. Zakat is due only when the hawl has ended by `as_of`
# and net wealth is at or above nisab; it is then the rate applied to the full
# net zakatable wealth on `as_of`. `amount_if_due` gives the projected figure
# while the hawl is still running.
#
# `price_per_gram` is the metal's price on or before `as_of`, in `currency`.
# When it is nil, zero or negative the estimate is withheld: `status` is
# :missing_price or :invalid_price, the amounts are nil, and the steps say
# which price is the problem. Every read gives the same answer.
class Zakat::Calculator
  attr_reader :lines, :price_per_gram, :hawl, :as_of, :currency, :calendar, :hawl_method, :nisab_metal

  def initialize(lines:, price_per_gram:, hawl:, as_of:, currency:, **options)
    options = Zakat::Rules.resolve_options(options)
    @calendar = options[:calendar]
    @hawl_method = options[:hawl_method]
    @nisab_metal = options[:nisab_metal]

    @lines = lines
    @price_per_gram = price_per_gram
    @hawl = hawl
    @as_of = as_of
    @currency = Money::Currency.new(currency)

    mismatched = lines.map(&:amount).push(price_per_gram).grep(Money).reject { |money| money.currency == @currency }
    raise ArgumentError, "Zakat amounts must be in #{@currency.iso_code}: convert them first" if mismatched.any?
  end

  # The choices that produced this estimate, for display next to the result.
  def options
    { calendar: calendar, hawl_method: hawl_method, nisab_metal: nisab_metal }
  end

  def rate
    Zakat::Rules.rate_for(calendar)
  end

  # :ok, :missing or :invalid.
  def price_status
    Zakat::Nisab.price_status(price_per_gram)
  end

  def nisab
    return nil unless price_status == :ok

    @nisab ||= Zakat::Nisab.new(metal: nisab_metal, price_per_gram: price_per_gram)
  end

  # True when there is no usable price, whether missing or invalid.
  def missing_price?
    price_status != :ok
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
    !missing_price? && net >= nisab.amount
  end

  def hawl_complete?
    hawl.present? && as_of >= hawl.end_date
  end

  # Zakat on today's net wealth, whether or not the hawl has ended yet. Nil
  # while the price is missing.
  def amount_if_due
    return nil if missing_price?

    above_nisab? ? net * rate : zero
  end

  def due
    return nil if missing_price?

    due? ? amount_if_due : zero
  end

  def due?
    above_nisab? && hawl_complete?
  end

  # :missing_price, :invalid_price, :below_nisab, :hawl_incomplete or :due.
  def status
    if missing_price?
      :"#{price_status}_price"
    elsif !above_nisab?
      :below_nisab
    elsif !hawl_complete?
      :hawl_incomplete
    else
      :due
    end
  end

  def steps
    @steps ||= rules_steps + totals_steps + result_steps
  end

  private
    def rules_steps
      [
        step(:"#{calendar}_year_in_use", :rate, rate: rate, year_days: Zakat::Rules::LUNAR_YEAR_DAYS),
        step(:"#{hawl_method}_method_in_use", :hawl_method),
        step(:nisab_metal_in_use, :nisab, metal: nisab_metal, grams: Zakat::Rules.nisab_grams(nisab_metal))
      ]
    end

    def totals_steps
      [
        step(:assets_total, :due, amount: assets_total, count: asset_lines.size),
        step(:deductions_total, :debts, amount: deductions_total, count: deduction_lines.size),
        step(:net, :due, assets: assets_total, deductions: deductions_total, amount: net)
      ]
    end

    def result_steps
      case price_status
      when :missing
        return [ step(:missing_price, :nisab, metal: nisab_metal, date: as_of, currency: currency.iso_code) ]
      when :invalid
        return [ step(:invalid_price, :nisab, metal: nisab_metal, date: as_of, price: price_per_gram.is_a?(Money) ? price_per_gram : price_per_gram.inspect) ]
      end

      [
        step(:nisab, :nisab, grams: nisab.grams, metal: nisab.metal, price: nisab.price_per_gram, amount: nisab.amount),
        nisab_comparison_step,
        hawl_step,
        outcome_step
      ]
    end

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

    def outcome_step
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
