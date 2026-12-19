# The lots of a single security in one account, built as its trades are applied
# in chronological order.
#
# Every acquisition is one lot, keyed by its source entry, with its own
# quantity, acquisition date and per-unit cost. A transfer-in is a lot whose
# cost nothing here knows. Under the average method a disposal relieves every
# open lot pro rata, so each lot keeps its own cost and only its quantity
# shrinks. Under fifo it consumes the oldest lot first, and each sale records
# what it took from which lot as a disposal.
#
# The figure the calculators report, #average_cost, comes from a running pool
# of priced acquisitions rather than from the lots. The two agree, but pro-rata
# lot quantities carry BigDecimal rounding the pool does not, and the pool is
# what every stored figure is computed from. A transfer-in stays outside the
# pool; the calculators report a position holding one as unknown.
#
# Lot quantities are kept at the precision they are stored at, and a sale
# beyond the open lots is a shortfall the next acquisitions fill before they
# open a lot, so the open lots always sum to the position. Units that fill a
# shortfall stay out of the pool, and under fifo they price the part of the
# sale that went beyond the lots, oldest sale first.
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
# split states the cost again, to COST_DIGITS significant digits.
#
# Prices are expected in the account's currency (callers convert before
# applying), so the book itself is currency-agnostic.
#
# Under fifo the figure is the mean of the open lots a trade acquired rather
# than the pool, since what remains is no longer a pro-rata share of what was
# bought. The opening lot stays out of it, as it stays out of the pool.
#
# A sale under fifo can name the lot it sold from: that lot is consumed first,
# and the rest oldest first. A name that matches no open lot is ignored, and
# under average there is no per-lot consumption to direct.
#
# A caller that reads only the figures (#average_cost, #open_qty, #shortfall,
# #unpriced?) can build the book with `track_lots: false`. A pro-rata relief
# restates every open lot, so replaying many trades through the lots costs the
# square of their number. Without lots the book keeps the open quantity as one
# figure instead: the exact total the lots are settled to after every relief
# and split. Only the average method can drop its lots, since fifo figures are
# read from them.
#
# An average book that keeps its lots restates them only when they are read.
# A relief multiplies one running factor instead of every open lot, the open
# quantity stays the exact figure above, and reading the lots applies the
# factor to each lot once, rounds it to the stored precision and settles the
# rounding from the last lot back, so they still add up to exactly the open
# quantity. The calculators read the lots at the end, at a split and at a
# user's figure, so a replay of many reliefs over many lots (daily interest
# credits, each a lot) no longer restates every lot at every sale. Each lot is
# rounded once rather than at every relief, so its quantity is the pro-rata
# share to the stored precision.
class Holding::LotBook
  Lot = Data.define(:source_id, :acquired_on, :qty, :unit_cost)
  # `lot_source_id` and `unit_cost` are nil for the opening lot and for units
  # sold beyond what was held until an acquisition covers them.
  Disposal = Data.define(:sale_id, :lot_source_id, :qty, :unit_cost)

  # A drift this small is the 18-place rounding of a split that does not
  # divide evenly; anything wider is a real difference.
  OPENING_RESIDUAL_BOUND = BigDecimal("1e-12")

  # The significant digits the pool's cost is stated to when a buy or split
  # follows a sale, so its precision stays bounded however many trades are
  # replayed. Significant digits rather than decimal places, so a position of
  # a few units of 10^-18 keeps its cost rather than rounding it to nothing.
  COST_DIGITS = 34

  # Significant digits of the running relief factor and of a lot's quantity
  # expressed in it: far past the stored 18 places, so applying the factor
  # once rounds as an exact pro-rata share would.
  SCALE_DIGITS = 60

  attr_reader :shortfall

  def initialize(method: "average", track_lots: true)
    @fifo = method.to_s == "fifo"
    raise ArgumentError, "a fifo book reads its figures from its lots" if @fifo && !track_lots

    @track_lots = track_lots
    # The reliefs an average book's lots have yet to take (see
    # #restate_deferred_lots): each open lot is held at its quantity divided
    # by it until they are read.
    @scale = BigDecimal("1")
    @lots = []
    @open_qty = BigDecimal("0")
    @disposals = []
    @closed = []
    @shortfall = BigDecimal("0")
    @uncovered = []
    reset
  end

  def lots
    require_lots!
    restate_deferred_lots
    @lots
  end

  def disposals
    @disposals.select { |disposal| disposal.qty.positive? }
  end

  # Applies a trade by its signed quantity: positive is a buy, negative a sell.
  def apply(price, qty, source_id: nil, acquired_on: nil, lot_source_id: nil)
    return if qty.nil?

    qty = qty.to_d
    return if qty.zero?

    if qty.positive?
      buy(price, qty, source_id: source_id, acquired_on: acquired_on)
    else
      sell(qty, sale_id: source_id, lot_source_id: lot_source_id)
    end
  end

  def buy(price, qty, source_id: nil, acquired_on: nil)
    qty = qty&.to_d
    return if qty.nil? || !qty.positive?

    # Units that cover a sale beyond what was held close that position; only
    # the rest is held, so only the rest joins the pool.
    held = qty - [ qty, @shortfall ].min
    add_lot(source_id, acquired_on, qty, price&.to_d)
    return unless held.positive?

    state_cost
    @unknown = true if price.nil?
    @total_cost += price.to_d * held unless price.nil?
    @total_qty += held
  end

  # Units that arrived by internal movement, at a cost nothing here knows.
  def add_unknown(qty, source_id: nil, acquired_on: nil)
    qty = qty&.to_d
    return if qty.nil? || !qty.positive?

    add_lot(source_id, acquired_on, qty, nil)
  end

  # A sale with no `sale_id` (a transfer out) consumes lots without recording
  # a disposal: it realises nothing.
  def sell(qty, sale_id: nil, lot_source_id: nil)
    qty = qty&.to_d
    return if qty.nil? || qty.zero?

    @fifo ? consume_oldest(qty.abs, sale_id, lot_source_id) : relieve_lots(qty.abs)
    return if @total_qty.zero?

    # Relieve at the current average cost so the per-share average is unchanged.
    # Guard against over-selling more than is currently held.
    relieved_qty = [ qty.abs, @total_qty ].min
    @average ||= @total_cost / @total_qty
    @total_qty -= relieved_qty

    # Coercing to BigDecimal keeps arithmetic exact, so a full liquidation lands
    # on exactly zero and the reset fires (Float math could leave a tiny remainder).
    reset if @total_qty <= 0
  end

  # A split changes the share count and not the money invested, so total cost
  # stays and the per-share average moves by the inverse of the ratio. Each lot
  # is restated the same way.
  def split(ratio)
    state_cost
    @total_qty = Security::Split.scale(@total_qty, ratio)
    # A cover after the split is in other shares than the sale it would price,
    # so a sale short across a split keeps its unknown cost. Its scaled
    # shortfall keeps its place in the queue, with no disposal to price, so a
    # later acquisition still fills the older shortfall before a newer sale's.
    # Each entry is scaled as the difference of its scaled running totals, so
    # the queue adds up to exactly the scaled shortfall, as the calculators
    # scale the position once: a cover of the whole shortfall leaves no sliver
    # of an entry queued. An entry that scales to nothing is passed over by
    # #cover without filling anything.
    scaled_total = BigDecimal("0")
    total = BigDecimal("0")
    @uncovered.map! do |_index, short|
      total += short
      before = scaled_total
      scaled_total = Security::Split.scale(total, ratio)
      [ nil, scaled_total - before ]
    end
    # Under fifo every shortfall is queued, so the queue's total is the
    # shortfall; under average nothing is queued.
    @shortfall = @fifo ? scaled_total : Security::Split.scale(@shortfall, ratio)
    restate_deferred_lots
    target = Security::Split.scale(open_qty, ratio)
    @open_qty = target
    return unless @track_lots

    rescale_lots(target) do |lot|
      lot.with(
        qty: Security::Split.scale(lot.qty, ratio),
        unit_cost: lot.unit_cost && lot.unit_cost * ratio.denominator / ratio.numerator
      )
    end
  end

  # Sets the cost of the units a user's per-unit figure covers. Of the
  # `held_qty` units held, `covered_qty` take `unit_cost`, whatever their lots
  # cost before, transferred-in lots included. The rest are the latest
  # entered, ranked by the block (higher is later; equal ranks by place in
  # the book), and keep their own lot cost beside the figure. `held_qty` can
  # exceed the lots when units were held before the first trade the book was
  # given; those are covered too.
  def restate(unit_cost, held_qty:, covered_qty: held_qty, &entered)
    require_lots!
    restate_deferred_lots
    unit_cost = unit_cost.to_d
    held = held_qty.to_d
    uncovered = held - [ covered_qty.to_d, held ].min

    kept = Hash.new(BigDecimal("0"))
    order = @lots.each_index.to_a
    order = order.sort_by { |index| [ entered.call(@lots[index]) || -1, index ] } if entered
    order.reverse_each do |index|
      break unless uncovered.positive?

      kept[index] = [ @lots[index].qty, uncovered ].min
      uncovered -= kept[index]
    end
    kept_lots = kept.map { |index, qty| @lots[index].with(qty: qty) }

    @lots = @lots.each_with_index.flat_map do |lot, index|
      [
        (lot.with(qty: lot.qty - kept[index], unit_cost: unit_cost) if lot.qty > kept[index]),
        (lot.with(qty: kept[index]) if kept[index].positive?)
      ].compact
    end

    priced = kept_lots.select(&:unit_cost)
    covered = held - kept_lots.sum(BigDecimal("0"), &:qty)
    reset
    @unknown = priced.size < kept_lots.size
    @total_qty = covered + priced.sum(BigDecimal("0"), &:qty)
    @total_cost = unit_cost * covered + priced.sum(BigDecimal("0")) { |lot| lot.qty * lot.unit_cost }
  end

  # Current weighted-average cost per share, or nil when nothing is held or
  # the cost of what is held is unknown.
  def average_cost
    return lot_average_cost if @fifo
    return nil if @total_qty.zero? || @unknown

    @average || @total_cost / @total_qty
  end

  # Whether the pool took a buy at a price nothing here knows (no rate for its
  # currency on the day), which leaves the average unknown until the position
  # closes.
  def unpriced?
    @unknown
  end

  # An open lot a trade brought in at a cost nothing here knows.
  def unknown_cost?
    require_lots!
    restate_deferred_lots
    @lots.any? { |lot| lot.source_id && lot.unit_cost.nil? }
  end

  # Gives an open lot the drift between the open lots and `target`, the
  # quantity they must add up to, when it is no more than `bound`: the opening
  # lot, whose split round trip made it, or the last open lot once a sale has
  # taken the opening one. The lot's quantity is restated, as #rescale_lots
  # does, so no sale or disposal is recorded and no other lot moves; a
  # disposal already taken from it stays as recorded, under 10^-12 apart.
  def settle_opening(target, bound:)
    require_lots!
    restate_deferred_lots
    drift = target.to_d - open_qty
    return if drift.zero? || drift.abs > bound

    index = @lots.index { |lot| lot.source_id.nil? } || (@lots.size - 1)
    return if index.negative? || (@lots[index].qty + drift) <= 0

    @lots[index] = @lots[index].with(qty: @lots[index].qty + drift)
    @open_qty += drift
  end

  # Kept as a figure under both methods: the average method's lots wait for
  # their reliefs until they are read, so they cannot be added up meanwhile.
  attr_reader :open_qty

  # Every lot booked, open or closed; a closed lot is at qty 0.
  def ledger
    require_lots!
    restate_deferred_lots
    @closed + @lots
  end

  private
    def require_lots!
      raise ArgumentError, "this book was built without lots (track_lots: false)" unless @track_lots
    end

    def reset
      @total_cost = BigDecimal("0")
      @total_qty = BigDecimal("0")
      @unknown = false
      @average = nil
    end

    # A sale left the pool at its average (see #sell): states its cost again
    # before anything changes the quantity the average is spread over.
    def state_cost
      return unless @average

      @total_cost = @average.mult(@total_qty, COST_DIGITS)
      @average = nil
    end

    def add_lot(source_id, acquired_on, qty, unit_cost)
      filled = [ qty, @shortfall ].min
      @shortfall -= filled
      cover(filled, source_id, unit_cost) if filled.positive?
      @open_qty += qty - filled
      return unless @track_lots

      lot = Lot.new(source_id: source_id, acquired_on: acquired_on, qty: qty - filled, unit_cost: unit_cost)
      return @closed << lot unless lot.qty.positive?

      @lots << (@scale == 1 ? lot : lot.with(qty: lot.qty.div(@scale, SCALE_DIGITS)))
    end

    def lot_average_cost
      acquired = @lots.select(&:source_id)
      return nil if acquired.empty? || unknown_cost?

      acquired.sum(BigDecimal("0")) { |lot| lot.qty * lot.unit_cost } / acquired.sum(BigDecimal("0"), &:qty)
    end

    # Lots are booked in the order they were acquired, the opening lot first,
    # so the oldest is the first open one. A named lot is taken out of turn,
    # and what is left of it keeps its place.
    def consume_oldest(qty, sale_id, named = nil)
      named_index = named && @lots.index { |lot| lot.source_id == named }
      order = [ named_index, *@lots.each_index.reject { |i| i == named_index } ].compact
      left = qty
      taken = Array.new(@lots.size, BigDecimal("0"))
      order.each do |i|
        lot = @lots[i]
        taken[i] = [ left, lot.qty ].min
        left -= taken[i]
        record_disposal(sale_id, lot.source_id, taken[i], lot.unit_cost) if taken[i].positive?
      end

      open = []
      @lots.each_with_index do |lot, i|
        rest = lot.with(qty: lot.qty - taken[i])
        rest.qty.positive? ? open << rest : @closed << rest
      end
      @lots = open
      @open_qty -= qty - left
      return unless left.positive?

      @shortfall += left
      @uncovered << [ record_disposal(sale_id, nil, left, nil), left ]
    end

    # Returns the disposal's index, or nil when nothing was recorded.
    def record_disposal(sale_id, lot_source_id, qty, unit_cost)
      return unless sale_id

      @disposals << Disposal.new(sale_id: sale_id, lot_source_id: lot_source_id, qty: qty, unit_cost: unit_cost)
      @disposals.size - 1
    end

    # Moves `qty` of the oldest shortfall onto the acquisition that filled it,
    # at its cost. Each shortfall is queued with its disposal's index, or nil
    # when there is nothing to price: a transfer out, which recorded no
    # disposal, or a sale whose shortfall was carried across a split, which
    # keeps its unknown cost. Both are still filled in turn. A
    # covered part leaves its disposal at a lower quantity, which #disposals
    # drops once it reaches zero.
    def cover(qty, source_id, unit_cost)
      left = qty
      while left.positive? && (pending = @uncovered.first)
        index, short = pending
        taken = [ left, short ].min
        if index
          @disposals[index] = @disposals[index].with(qty: @disposals[index].qty - taken)
          @disposals << @disposals[index].with(lot_source_id: source_id, qty: taken, unit_cost: unit_cost)
        end
        short -= taken
        short.positive? ? pending[1] = short : @uncovered.shift
        left -= taken
      end
    end

    # Pro-rata relief across every open lot (the average method); an oversell
    # closes them all and leaves the excess as a shortfall. The lots take the
    # relief when they are next read (#restate_deferred_lots).
    def relieve_lots(qty)
      open = open_qty
      @shortfall += qty - open if qty > open
      return if open.zero?

      remaining = open - [ qty, open ].min
      @open_qty = remaining
      return unless @track_lots

      if remaining.zero?
        rescale_lots(remaining)
        @scale = BigDecimal("1")
      else
        @scale = (@scale * remaining).div(open, SCALE_DIGITS)
      end
    end

    # Applies the running relief factor to every open lot (see the class
    # comment), as a relief of each would, and starts the factor again.
    def restate_deferred_lots
      return if @scale == 1

      scale = @scale
      @scale = BigDecimal("1")
      rescale_lots(@open_qty) { |lot| lot.with(qty: (lot.qty * scale).round(Security::Split::QTY_SCALE)) }
    end

    # Restates each lot, then settles whatever rounding is left from the last
    # lot back, so the lots always sum to exactly `target`.
    def rescale_lots(target)
      scaled = @lots.map { |lot| target.zero? ? lot.with(qty: BigDecimal("0")) : yield(lot) }
      settle_drift(scaled, target - scaled.sum(BigDecimal("0"), &:qty)) if target.positive?
      @lots, closed = scaled.partition { |lot| lot.qty.positive? }
      @closed.concat(closed.map { |lot| lot.with(qty: BigDecimal("0")) })
    end

    # A negative drift can exceed the last lot, which may have rounded to zero,
    # so no lot gives up more than it holds.
    def settle_drift(lots, drift)
      lots.each_index.reverse_each do |index|
        break if drift.zero?

        correction = drift.positive? ? drift : -[ lots[index].qty, -drift ].min
        lots[index] = lots[index].with(qty: lots[index].qty + correction)
        drift -= correction
      end
    end
end
