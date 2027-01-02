# A rebalance plan as trades: each class's amount split over the securities
# held in it, by their value, and turned into shares.
#
# A share is priced at what the position itself is worth per share, in the
# family's currency: the value the plan was made from. A quote fetched here could
# differ from it, or be per share for an option contract held by the hundred.
#
# Quantities are rounded down, so sales can free less than the plan expects.
# The buys are then cut to the cash there really is, and never pass it: the new
# cash, the cash deployed and what the sales free equal the buys plus #residual,
# to the currency's smallest unit.
class Portfolio::RebalancePlan::Trades
  include ActiveModel::Validations

  # Places a part of a share is given to.
  FRACTION_DIGITS = 8

  # Significant digits a price is shown from: it is an exact fraction until then.
  PRICE_DIGITS = 20

  Row = Data.define(:security, :side, :quantity, :price, :amount)
  # An amount that did not become a trade. reason is :too_small (under one share
  # or under the minimum) or :nothing_held (a class to buy with no security in
  # it, so security is nil).
  Skipped = Data.define(:bucket, :security, :side, :amount, :reason)

  Position = Data.define(:security, :qty, :value)
  private_constant :Position

  attr_reader :plan, :whole_shares, :minimum

  validates :minimum, numericality: { greater_than_or_equal_to: 0, less_than: Portfolio::RebalancePlan::CASH_CEILING }
  validate :plan_is_valid

  # whole_shares does not apply to crypto, which is held and traded in parts.
  # `minimum` is the smallest trade worth making. Like the plan's cash it may
  # arrive as a form string, and is nil when it is not a number.
  def initialize(plan, whole_shares: true, minimum: 0)
    @plan = plan
    @whole_shares = whole_shares
    @minimum = BigDecimal(minimum.to_s, exception: false)
  end

  # Sales first, then buys. None when the plan or the minimum is not valid.
  def rows
    sales + buys
  end

  def skipped
    rows
    @skipped
  end

  # The cash left once the trades are made: what the plan keeps as cash, what
  # rounding down leaves, and what was skipped or too small to buy.
  def residual
    Money.new(deployable - total(buys), currency)
  end

  private
    def plan_is_valid
      errors.merge!(plan.errors) unless plan.valid?
    end

    def sales
      @sales ||= amounts(:sell).flat_map { |bucket, amount| trades_in(bucket, :sell, amount) }
    end

    # Classes in proportion to the plan. The liquidity the plan keeps has its
    # share too, and buys nothing with it.
    def buys
      @buys ||= split(deployable, amounts(:buy)).except(Portfolio::RebalancePlan::LIQUIDITY)
                                                 .flat_map { |bucket, amount| trades_in(bucket, :buy, amount) }
    end

    def deployable
      return 0 unless tradable?

      @deployable ||= plan.cash.floor(precision) + amounts(:deploy).values.sum + total(sales)
    end

    # { class => amount } of the plan's rows on one side.
    def amounts(side)
      return {} unless tradable?

      plan.rows.select { |row| row.side == side }.to_h { |row| [ row.bucket, row.amount.amount ] }
    end

    def tradable?
      return @tradable if defined?(@tradable)

      @skipped = []
      @tradable = valid?
    end

    def trades_in(bucket, side, amount)
      held = positions[bucket]
      if held.blank?
        skip(bucket, nil, side, amount, :nothing_held)
        return []
      end

      # A plan sells whole units, so a class it leaves is sold for its value
      # rounded down. Split, that can put a position short of its own value,
      # which would keep back a whole share.
      leaving = side == :sell && amount >= round_down(held.sum(&:value), precision)

      split(amount, held.to_h { |position| [ position, position.value ] })
        .filter_map { |position, share| trade(bucket, position, side, share, all: leaving) }
    end

    def trade(bucket, position, side, share, all:)
      security = position.security
      price = position.value.to_r / position.qty.to_r
      quantity = all ? position.qty.to_r : share.to_r / price
      # A unit left over by the split can be more than a small position is worth.
      quantity = [ quantity, position.qty.to_r ].min if side == :sell
      quantity = round_down(quantity, whole_shares && !security.crypto_listing? ? 0 : FRACTION_DIGITS)
      # Rounded against the user. The share is a whole number of units, so a
      # buy rounded up still fits in it.
      amount = side == :sell ? round_down(quantity.to_r * price, precision) : -round_down(-quantity.to_r * price, precision)
      return skip(bucket, security, side, share, :too_small) if amount.zero? || amount < minimum

      Row.new(security: security, side: side, quantity: quantity, price: Money.new(price.to_d(PRICE_DIGITS), currency), amount: Money.new(amount, currency))
    end

    def skip(bucket, security, side, amount, reason)
      return if amount.zero?

      @skipped << Skipped.new(bucket: bucket, security: security, side: side, amount: Money.new(amount, currency), reason: reason)
      nil
    end

    # What the plan's classes hold, by class and largest first. Cash held as a
    # position is money already, not something to trade.
    def positions
      @positions ||= plan.drift.statement.holdings_table_rows.filter_map do |row|
        next if row.security.cash? || !row.amount&.amount&.positive?

        qty = row.positions.select { |holding| holding.amount.positive? }.sum(&:qty)
        Position.new(security: row.security, qty: qty, value: row.amount.amount) if qty.positive?
      end.group_by { |position| position.security.asset_class }
    end

    # Splits an amount in proportion to `shares`, in whole units of the
    # currency. Each part is taken from what the ones before it left, so the
    # parts add up to the amount exactly.
    def split(amount, shares)
      left = shares.values.sum
      shares.transform_values do |share|
        part = left.positive? ? round_down(amount.to_r * share.to_r / left.to_r, precision) : 0.to_d
        amount -= part
        left -= share
        part
      end
    end

    def round_down(number, digits)
      (number * 10**digits).floor.to_d / 10**digits
    end

    def total(rows)
      rows.sum { |row| row.amount.amount }
    end

    def precision
      currency.default_precision
    end

    def currency
      @currency ||= Money::Currency.new(plan.drift.statement.family.currency)
    end
end
