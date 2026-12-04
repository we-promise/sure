# Pure arithmetic over figures other classes produce: no database, no rates.
# All amounts must already be in one currency. Production Money only reports
# a mismatch (lib/money.rb, ensure_same_currency!), so this raises itself.
module Zakah::Calculator
  Net = Data.define(:deductible, :surplus_applied, :net)   # Zakah::Figure each
  Comparison = Data.define(:status, :gaps)       # :incomplete, :below_nisab, :at_or_above_nisab
  # status: :hawl_pending, :due, :below_nisab, :incomplete; due is Money only when :due.
  Result = Data.define(:status, :due, :anniversary_on, :gaps)

  # The amounts each debt method reads.
  REQUIRED_FIELDS = {
    surplus_first: %i[zakatable_total eligible_debt surplus_assets],
    full: %i[zakatable_total eligible_debt],
    none: %i[zakatable_total]
  }.freeze

  # The amounts a debt method reads. Surplus only offsets debt, so it isn't
  # read when the debt is known to be zero.
  def self.required_fields(method, eligible_debt: nil)
    fields = REQUIRED_FIELDS.fetch(method) { raise ArgumentError, "unknown debt method: #{method.inspect}" }
    eligible_debt&.zero? ? fields - %i[surplus_assets] : fields
  end

  # Each figure from its own inputs: what is deducted, and the surplus used,
  # need only the debt amounts, so they can be known while the total isn't.
  def self.net(breakdown, rules:)
    method = rules.debts.value.fetch(:method)
    required = required_amounts(breakdown, method)
    amounts = money_in(breakdown)
    # Before any gap return: a gap must not hide a currency mismatch.
    ensure_one_currency!(amounts, :net)

    zero = amounts.first&.then { |money| Money.new(0, money.currency) }
    net_gaps = gaps_behind(breakdown, required)
    # With no amount known there is no currency for a zero, so nothing is.
    debt_gaps = zero ? gaps_behind(breakdown, required.except(:zakatable_total)) : net_gaps

    deductible, surplus_applied = offsets(breakdown, method, zero) if debt_gaps.empty?
    net = [ breakdown.zakatable_total - deductible, zero ].max if net_gaps.empty?

    Net.new(deductible: figure(deductible, debt_gaps), surplus_applied: figure(surplus_applied, debt_gaps),
            net: figure(net, net_gaps))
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

  def self.required_amounts(breakdown, method) = breakdown.to_h.slice(*required_fields(method, eligible_debt: breakdown.eligible_debt))

  # A required amount that is nil without a reason still makes the result
  # incomplete, never an error and never zero.
  def self.missing_amount_gaps(amounts)
    amounts.filter_map { |field, amount| Zakah::Gap.new(reason: :missing_amount, subject: field) if amount.nil? }
  end

  # What the debt method deducts, and the part of the surplus the debt used up.
  def self.offsets(breakdown, method, zero)
    debt = breakdown.eligible_debt
    case method
    when :surplus_first
      surplus = debt.zero? ? zero : breakdown.surplus_assets
      [ [ debt - surplus, zero ].max, [ debt, surplus ].min ]
    when :full then [ debt, zero ]
    when :none then [ zero, zero ]
    end
  end

  def self.figure(amount, gaps) = gaps.empty? ? Zakah::Figure.known(amount) : Zakah::Figure.incomplete(gaps)

  # Why some of the given amounts are unknown. A breakdown that says which
  # reasons are behind each amount (amount_gaps) gives each figure only its
  # own; one that doesn't gives every figure all its reasons. A nil amount
  # nobody explained adds a missing_amount gap.
  def self.gaps_behind(breakdown, amounts)
    return breakdown.gaps.presence || missing_amount_gaps(amounts) if breakdown.amount_gaps.empty?

    amounts.flat_map do |field, amount|
      next [] unless amount.nil?

      breakdown.amount_gaps.fetch(field, []).presence || missing_amount_gaps(field => amount)
    end.uniq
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
  private_class_method :due_amount, :required_amounts, :offsets, :figure, :gaps_behind, :missing_amount_gaps, :money_in, :ensure_one_currency!
end
