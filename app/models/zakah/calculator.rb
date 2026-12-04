# Pure arithmetic over figures other classes produce: no database, no rates.
# All amounts must already be in one currency. Production Money only reports
# a mismatch (lib/money.rb, ensure_same_currency!), so this raises itself.
module Zakah::Calculator
  Net = Data.define(:deductible, :net)          # Zakah::Figure each
  Comparison = Data.define(:status, :gaps)       # :incomplete, :below_nisab, :at_or_above_nisab
  # status: :hawl_pending, :due, :below_nisab, :incomplete; due is Money only when :due.
  Result = Data.define(:status, :due, :anniversary_on, :gaps)

  def self.net(breakdown, rules:)
    method = rules.debts.value.fetch(:method)
    required = required_amounts(breakdown, method)
    # Reasons the breakdown gives win; a nil amount nobody explained adds its own.
    gaps = breakdown.gaps.presence || missing_amount_gaps(required)

    # Before the gap return: a gap must not hide a currency mismatch.
    ensure_one_currency!(money_in(breakdown), :net)
    if gaps.any?
      incomplete = Zakah::Figure.incomplete(gaps)
      return Net.new(deductible: incomplete, net: incomplete)
    end

    zero = Money.new(0, breakdown.zakatable_total.currency)
    deductible =
      case method
      when :surplus_first then [ breakdown.eligible_debt - breakdown.surplus_assets, zero ].max
      when :full then breakdown.eligible_debt
      when :none then zero
      end

    Net.new(deductible: Zakah::Figure.known(deductible),
            net: Zakah::Figure.known([ breakdown.zakatable_total - deductible, zero ].max))
  end

  # Equal to the nisab counts as reaching it.
  def self.compare(net:, nisab:)
    nisab_gaps = nisab.gaps.presence || missing_amount_gaps(nisab_threshold: nisab.threshold)
    gaps = (net.gaps + nisab_gaps).uniq
    ensure_one_currency!([ net.amount, nisab.threshold, nisab.gold, nisab.silver ].compact, :compare)
    return Comparison.new(status: :incomplete, gaps: gaps) if gaps.any?

    Comparison.new(status: net.amount < nisab.threshold ? :below_nisab : :at_or_above_nisab, gaps: [])
  end

  # Hawl first: no amount is projected before the anniversary, and a hawl gap
  # makes the result incomplete whatever the comparison says.
  def self.result(hawl:, comparison:, net:, rules:)
    anniversary_on = hawl.anniversary_on
    incomplete = ->(gaps) { Result.new(status: :incomplete, due: nil, anniversary_on: anniversary_on, gaps: gaps) }

    return incomplete.((hawl.gaps + comparison.gaps).uniq) if hawl.gaps.any?
    # Pending or complete, the result is dated by the anniversary.
    if anniversary_on.nil?
      return incomplete.(([ Zakah::Gap.new(reason: :missing_anniversary) ] + comparison.gaps).uniq)
    end
    return Result.new(status: :hawl_pending, due: nil, anniversary_on: anniversary_on, gaps: []) unless hawl.complete

    case comparison.status
    when :incomplete then incomplete.(comparison.gaps)
    when :below_nisab then Result.new(status: :below_nisab, due: nil, anniversary_on: anniversary_on, gaps: [])
    when :at_or_above_nisab
      Result.new(status: :due, due: due_amount(net.amount, rules), anniversary_on: anniversary_on, gaps: [])
    else raise ArgumentError, "unknown comparison status: #{comparison.status.inspect}"
    end
  end

  # The rate applies to the whole net, rounded half up to the currency's minor unit.
  def self.due_amount(net_amount, rules)
    currency = net_amount.currency
    Money.new((net_amount.amount * rules.rate.value).round(currency.default_precision, BigDecimal::ROUND_HALF_UP), currency)
  end

  # The amounts a debt method reads, by field name.
  def self.required_amounts(breakdown, method)
    case method
    when :surplus_first then breakdown.to_h.slice(:zakatable_total, :eligible_debt, :surplus_assets)
    when :full then breakdown.to_h.slice(:zakatable_total, :eligible_debt)
    when :none then breakdown.to_h.slice(:zakatable_total)
    else raise ArgumentError, "unknown debt method: #{method.inspect}"
    end
  end

  # A required amount that is nil without a reason still makes the result
  # incomplete, never an error and never zero.
  def self.missing_amount_gaps(amounts)
    amounts.filter_map { |field, amount| Zakah::Gap.new(reason: :missing_amount, subject: field) if amount.nil? }
  end

  # Every Money the breakdown carries, used or not: a stray currency anywhere
  # means the caller didn't convert.
  def self.money_in(breakdown)
    totals = breakdown.to_h.slice(:zakatable_total, :eligible_debt, :surplus_assets, :earned_interest, :interest_owed).values
    (totals + breakdown.lines.map(&:value)).compact
  end

  def self.ensure_one_currency!(amounts, operation)
    first = amounts.first
    return if first.nil?

    other = amounts.find { |amount| amount.currency != first.currency }
    return unless other

    raise Money::CurrencyMismatchError.new(left_currency: first.currency.iso_code,
                                           right_currency: other.currency.iso_code, operation: operation)
  end
  private_class_method :due_amount, :required_amounts, :missing_amount_gaps, :money_in, :ensure_one_currency!
end
