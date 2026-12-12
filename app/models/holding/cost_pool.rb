# The running pool the average method's figure comes from: the cost and the
# quantity of the priced units held, shared by Holding::LotBook and
# Holding::AverageFigures so the two cannot drift apart.
#
# Buys add to the running cost and quantity. Sells relieve quantity at the
# current average cost (leaving the per-share average unchanged), and once the
# position is fully closed the pool resets so a later repurchase starts from a
# clean basis. A buy whose price is unknown makes the average unknown until the
# position is fully closed.
#
# A sale keeps the average itself rather than restating the cost left: under
# bigdecimal 3.3 the precision of a quotient grows with its operands', so
# restating the cost at every sale lengthened it by a dozen digits a sale, and
# thousands of sales made each step slower than the last. The next buy or
# split states the cost again, to COST_DIGITS significant digits. Between the
# two the pool holds its average and no cost, so nothing can read a cost the
# sale has left behind.
#
# Which units join the pool is the caller's business: transferred-in units
# and units that cover a sale beyond the position stay out of it.
class Holding::CostPool
  # The significant digits the pool's cost is stated to when a buy or split
  # follows a sale, so its precision stays bounded however many trades are
  # replayed. Significant digits rather than decimal places, so a position of
  # a few units of 10^-18 keeps its cost rather than rounding it to nothing.
  COST_DIGITS = 34

  def initialize
    reset
  end

  # Adds `qty` units bought at `price` per unit, or at a price nothing here
  # knows when `price` is nil.
  def add(price, qty)
    state_cost
    @unknown = true if price.nil?
    @total_cost += price.to_d * qty unless price.nil?
    @total_qty += qty
  end

  def relieve(qty)
    return if @total_qty.zero?

    # Relieve at the current average cost so the per-share average is unchanged.
    # Guard against over-selling more than is currently held.
    relieved_qty = [ qty, @total_qty ].min
    @average ||= @total_cost / @total_qty
    @total_cost = nil
    @total_qty -= relieved_qty

    # Coercing to BigDecimal keeps arithmetic exact, so a full liquidation lands
    # on exactly zero and the reset fires (Float math could leave a tiny remainder).
    reset if @total_qty <= 0
  end

  # A split changes the share count and not the money invested, so total cost
  # stays and the per-share average moves by the inverse of the ratio.
  def split(ratio)
    state_cost
    @total_qty = Security::Split.scale(@total_qty, ratio)
  end

  # Replaces the pool with `qty` units costing `cost` in total.
  def restate(cost:, qty:, unknown:)
    reset
    @total_cost = cost
    @total_qty = qty
    @unknown = unknown
  end

  # Current weighted-average cost per share, or nil when nothing is held or
  # the cost of what is held is unknown.
  def average_cost
    return nil if @total_qty.zero? || @unknown

    @average || @total_cost / @total_qty
  end

  # Whether the pool took a buy at a price nothing here knows (no rate for its
  # currency on the day), which leaves the average unknown until the position
  # closes.
  def unpriced?
    @unknown
  end

  private
    def reset
      @total_cost = BigDecimal("0")
      @total_qty = BigDecimal("0")
      @unknown = false
      @average = nil
    end

    # A sale left the pool at its average (see #relieve): states its cost
    # again before anything changes the quantity the average is spread over.
    def state_cost
      return unless @average

      @total_cost = @average.mult(@total_qty, COST_DIGITS)
      @average = nil
    end
end
