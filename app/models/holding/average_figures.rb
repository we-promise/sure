# The figures of a position under the average method, without its lots: the
# cost pool (Holding::CostPool), the open quantity and the shortfall, as
# Holding::LotBook reports them for the same trades.
#
# A pro-rata relief restates every open lot, so replaying many trades through
# a lot book costs the square of their number. A caller that reads only the
# figures (Holding.replay_avg_cost) replays here instead, in time linear in
# its trades: the open quantity is one figure, the exact total the lot book
# settles its lots to after every relief and split.
#
# It answers nothing about lots (#lots, #ledger, #disposals, #restate), so a
# caller that probes a book for them, as Holding::TradeCalculatorHelpers
# does, finds none rather than a method that raises.
class Holding::AverageFigures
  attr_reader :open_qty, :shortfall

  delegate :average_cost, :unpriced?, to: :@pool

  def initialize
    @pool = Holding::CostPool.new
    @open_qty = BigDecimal("0")
    @shortfall = BigDecimal("0")
  end

  # Applies a trade by its signed quantity: positive is a buy, negative a sell.
  # Takes the lot book's keywords, which name lots and mean nothing here.
  def apply(price, qty, **)
    return if qty.nil?

    qty = qty.to_d
    return if qty.zero?

    qty.positive? ? buy(price, qty) : sell(qty)
  end

  def buy(price, qty, **)
    held = acquire(qty)
    @pool.add(price&.to_d, held) if held&.positive?
  end

  # Units that arrived by internal movement, at a cost nothing here knows:
  # held, but outside the pool.
  def add_unknown(qty, **)
    acquire(qty)
  end

  # A sale beyond what is held leaves the excess as a shortfall.
  def sell(qty, **)
    qty = qty&.to_d&.abs
    return if qty.nil? || qty.zero?

    @shortfall += qty - @open_qty if qty > @open_qty
    @open_qty -= [ qty, @open_qty ].min
    @pool.relieve(qty)
  end

  def split(ratio)
    @pool.split(ratio)
    @shortfall = Security::Split.scale(@shortfall, ratio)
    @open_qty = Security::Split.scale(@open_qty, ratio)
  end

  private
    # Units that cover a sale beyond what was held close that position; only
    # the rest is held. Returns the units held.
    def acquire(qty)
      qty = qty&.to_d
      return if qty.nil? || !qty.positive?

      filled = [ qty, @shortfall ].min
      @shortfall -= filled
      @open_qty += qty - filled
      qty - filled
    end
end
