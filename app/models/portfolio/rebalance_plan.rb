# What to buy and sell, per asset class, to bring a portfolio back to its
# targets: the drift between them, some new cash and a strategy, as amounts.
#
# Every amount is a whole number of the currency's smallest unit, and the plan
# always reconciles: what is bought equals the new cash plus what is deployed
# and sold. A held amount finer than that unit is rounded down, so a row never
# sells more than is held.
#
# Unclassified holdings are never traded: Drift leaves them out, and so does
# the total divided here. With nothing classified held, the new cash is split
# by the target weights alone.
class Portfolio::RebalancePlan
  include ActiveModel::Validations

  # cash_flow never sells. The other two both spend cash before selling. What
  # has to be sold depends only on the total being divided, so their class
  # amounts are the same.
  STRATEGIES = %w[cash_flow sell_to_rebalance hybrid].freeze
  # How far to go: every class to its target, or a class outside its band only
  # to the band's nearest edge. When the new cash and the classes over their
  # band do not free enough to lift another class into its band, band_edge also
  # sells classes above target but inside their band, no further than target.
  STOPS = %w[target band_edge].freeze

  # Holdings are decimal(19, 4), so no real amount reaches this. Checked before
  # cash is turned into units, which for "1e40000000" would build a huge integer.
  CASH_CEILING = 10**15

  # side is :deploy (cash to spend), :sell or :buy. The liquidity class can also
  # hold securities, a money market fund for one, which have to be sold: it can
  # have a row of each. A buy of liquidity is cash to keep.
  Row = Data.define(:bucket, :side, :amount)

  LIQUIDITY = InvestmentStatement::CASH_ASSET_CLASS

  attr_reader :drift, :cash, :strategy, :stop_at

  validates :cash, numericality: { greater_than_or_equal_to: 0, less_than: CASH_CEILING }
  validates :strategy, inclusion: { in: STRATEGIES }
  validates :stop_at, inclusion: { in: STOPS }
  validate :targets_are_set, :rates_are_known

  # Cash may arrive as a form string; anything that is not a number is kept as
  # nil so validation refuses it, as it does NaN and Infinity.
  def initialize(drift, strategy:, cash: 0, stop_at: "target")
    @drift = drift
    @cash = BigDecimal(cash.to_s, exception: false)
    @strategy = strategy.to_s
    @stop_at = stop_at.to_s
  end

  # Money in first (deployed, then sold), then what it buys. None when the plan
  # is not valid, and #errors says why; a valid plan without rows has nothing
  # to do.
  def rows
    @rows ||= valid? ? build_rows : []
  end

  private
    def targets_are_set
      errors.add(:base, :no_targets) unless drift.targets.valid?
    end

    def rates_are_known
      errors.add(:base, :missing_rates, currencies: drift.missing_currencies.to_sentence) if drift.missing_currencies.any?
    end

    def build_rows
      freed = amounts_freed
      deployed = [ freed[LIQUIDITY], spendable ].min
      sold = freed.merge(LIQUIDITY => freed[LIQUIDITY] - deployed)

      rows_for(:deploy, LIQUIDITY => deployed) + rows_for(:sell, sold) + rows_for(:buy, amounts_bought(freed.values.sum + new_cash))
    end

    def rows_for(side, amounts)
      amounts.filter_map do |bucket, units|
        Row.new(bucket: bucket, side: side, amount: Money.new(units.to_d / units_per_whole, currency)) if units.positive?
      end
    end

    # Each class over its band gives up what is over. When that and the new
    # cash cannot lift every class into its band, classes above target but in
    # band give up more, cash before anything is sold.
    def amounts_freed
      short = required_buys.values.sum - new_cash - required_sales.values.sum
      return required_sales unless short.positive?

      room = sellable.merge(required_sales) { |_, most, required| most - required }
      from_cash = [ short, room[LIQUIDITY], [ spendable - required_sales[LIQUIDITY], 0 ].max ].min
      room[LIQUIDITY] -= from_cash
      extra = apportion([ short - from_cash, room.values.sum ].min, room)
      extra[LIQUIDITY] += from_cash

      required_sales.merge(extra) { |_, required, more| required + more }
    end

    # Classes below their band are lifted into it first; what is left goes to
    # every class still below target, in proportion to how far below it is.
    def amounts_bought(available)
      required = required_buys.values.sum
      return apportion(available, required_buys) if available < required

      room = shortfalls.merge(required_buys) { |_, most, needed| most - needed }
      required_buys.merge(apportion(available - required, room)) { |_, needed, more| needed + more }
    end

    def required_sales
      @required_sales ||= sellable.to_h { |bucket, most| [ bucket, (held[bucket] - share_at(bucket, band).floor).clamp(0, most) ] }
    end

    def required_buys
      @required_buys ||= shortfalls.to_h { |bucket, most| [ bucket, (share_at(bucket, -band).ceil - held[bucket]).clamp(0, most) ] }
    end

    # The most each class may give up: down to its target, and only cash when
    # the strategy never sells. Liquidity gives up whole units of its cash and of
    # its fund: the fractions of both can make one more, which neither holds.
    def sellable
      @sellable ||= begin
        excess = held.to_h { |bucket, units| [ bucket, [ units - goals[bucket], 0 ].max ] }
        if strategy == "cash_flow"
          { LIQUIDITY => [ excess[LIQUIDITY], spendable ].min }
        else
          excess.merge(LIQUIDITY => [ excess[LIQUIDITY], spendable + to_units(fund_held) ].min)
        end
      end
    end

    def shortfalls
      @shortfalls ||= held.to_h { |bucket, units| [ bucket, [ goals[bucket] - units, 0 ].max ] }
    end

    # Each class's target in units, adding up to the total exactly.
    def goals
      @goals ||= apportion(total, weights)
    end

    # The class's share of the total at `points` from its target weight.
    def share_at(bucket, points)
      total * (weights[bucket] + points) / 100
    end

    def total
      held.values.sum + new_cash
    end

    def band
      stop_at == "band_edge" ? drift.targets.band.to_r : 0
    end

    # Every class targeted or held, at its target weight. Drift has no rows
    # while nothing classified is held, so then the targets answer. Liquidity
    # is always there, at 0 when neither.
    def weights
      @weights ||= begin
        rows = drift.rows.to_h { |row| [ row.bucket, row.target ] }.presence || drift.targets.weights.select { |_, weight| weight.positive? }
        rows.transform_values(&:to_r).tap { |weights| weights[LIQUIDITY] ||= 0 }
      end
    end

    def held
      @held ||= weights.to_h { |bucket, _| [ bucket, to_units(amount_held(drift.targets.grouping, bucket)) ] }
    end

    # The fund in the liquidity class, if any: what it holds beside the cash.
    def fund_held
      amount_held(drift.targets.grouping, LIQUIDITY) - cash_held
    end

    def cash_held
      amount_held("kind", "cash")
    end

    # Cash that is spent without selling a security, as the statement counts it
    # (InvestmentStatement#allocation_by_kind): what accounts hold beside their
    # positions, and positions in a currency itself, which need only exchanging.
    def spendable
      @spendable ||= to_units(cash_held)
    end

    def amount_held(grouping, id)
      segment = drift.statement.allocation_by(grouping).find { |candidate| candidate.id == id }
      segment ? segment.amount.amount : 0
    end

    # Splits whole units in proportion to `shares` without losing any: each
    # part is rounded down and the units left over go to the largest
    # remainders. A tie goes to the class holding more, so a portfolio already
    # as close as whole units allow is not told to trade one.
    def apportion(units, shares)
      whole = shares.values.sum
      return shares.transform_values { 0 } unless whole.positive?

      exact = shares.transform_values { |share| units * share.to_r / whole }
      parts = exact.transform_values(&:floor)
      exact.keys.sort_by { |bucket| [ parts[bucket] - exact[bucket], -held[bucket], bucket ] }
           .first(units - parts.values.sum)
           .each { |bucket| parts[bucket] += 1 }
      parts
    end

    def new_cash
      to_units(cash)
    end

    def to_units(amount)
      (amount * units_per_whole).floor
    end

    def units_per_whole
      10**currency.default_precision
    end

    def currency
      Money::Currency.new(drift.statement.family.currency)
    end
end
