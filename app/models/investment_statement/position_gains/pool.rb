# The units a position holds and what they cost, under its account's cost basis
# method. The average method keeps running totals, so that replaying a long
# history while rendering a page does not go through every lot at every sale.
# Under fifo, Holding::LotBook says which lots a sale takes.
#
# As there, units removed beyond those held are a shortfall that the next ones
# added fill before any is held.
class InvestmentStatement::PositionGains::Pool
  # As many decimals as a quantity is stored with. Without rounding, each sale
  # would add digits to the figures of the next.
  SCALE = Security::Split::QTY_SCALE

  # `known_cost` is that of the units whose cost is known; `unknown_units` are the
  # rest.
  attr_reader :units, :known_cost, :unknown_units

  def initialize(method:)
    @book = Holding::LotBook.new(method: method) if method.to_s == "fifo"
    @units = @known_cost = @unknown_units = @shortfall = BigDecimal("0")
  end

  # `unit_cost` is nil when it is not known.
  def add(units, unit_cost, source_id: nil)
    held = units - [ units, @shortfall ].min
    @shortfall -= units - held
    @units += held
    unit_cost ? @known_cost += held * unit_cost : @unknown_units += held
    return unless @book

    unit_cost ? @book.buy(unit_cost, units, source_id: source_id) : @book.add_unknown(units, source_id: source_id)
  end

  def remove(units, lot_source_id: nil)
    taken = [ units, @units ].min
    @shortfall += units - taken

    if @book
      remove_lots(units, lot_source_id)
    elsif taken.positive?
      remove_share(taken)
    end
  end

  private
    def remove_lots(units, lot_source_id)
      @book.sell(units, lot_source_id: lot_source_id)
      known, unknown = @book.lots.partition(&:unit_cost)
      @units = @book.open_qty
      @known_cost = known.sum(BigDecimal("0")) { |lot| lot.qty * lot.unit_cost }
      @unknown_units = unknown.sum(BigDecimal("0"), &:qty)
    end

    def remove_share(taken)
      kept = @units - taken
      @known_cost = (@known_cost * kept / @units).round(SCALE)
      @unknown_units = (@unknown_units * kept / @units).round(SCALE)
      @units = kept
    end
end
