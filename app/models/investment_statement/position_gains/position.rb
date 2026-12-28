# A position as its trades are replayed, every unit at a known cost.
class InvestmentStatement::PositionGains::Position
  # The position by the end of a day: the units its trades leave, the money in them
  # and what one of them cost on average.
  State = Data.define(:date, :units, :invested, :unit_cost)

  attr_accessor :invested
  attr_reader :unit_cost, :recorded_unit_cost

  def initialize(method:, units:, unit_cost:, recorded_unit_cost:)
    @pool = InvestmentStatement::PositionGains::Pool.new(method: method)
    @pool.add(units, unit_cost, source_id: :opening)
    @units = units
    @unit_cost = unit_cost
    @recorded_unit_cost = recorded_unit_cost
    @invested = units * unit_cost
  end

  def add(trade, cost)
    @pool.add(trade.units, cost / trade.units, source_id: trade.entry_id)
    @units += trade.units
    update_unit_cost
  end

  # Returns what the units had cost. Any beyond those held count at the average.
  def remove(trade)
    units_before, cost_before = @pool.units, @pool.known_cost
    @pool.remove(trade.units.abs, lot_source_id: trade.lot_source_id)
    @units += trade.units
    beyond = trade.units.abs - (units_before - @pool.units)
    removed = cost_before - @pool.known_cost + beyond * @unit_cost
    update_unit_cost
    removed
  end

  def state(date)
    State.new(date: date, units: @units, invested: @invested, unit_cost: @unit_cost)
  end

  private
    # A position with no units left keeps its last average.
    def update_unit_cost
      @unit_cost = @pool.known_cost / @pool.units if @pool.units > InvestmentStatement::PositionGains::NO_UNITS
    end
end
