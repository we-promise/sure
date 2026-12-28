# Accrues interest on a bond from its purchase date to its maturity date.
#
# Interest accrues period by period, a period being the coupon interval (12
# months for bonds that pay at maturity). Following actual/actual (ICMA), a
# full period earns value x rate / periods-per-year, so every coupon of a bond
# is the same; a period cut short earns that share of it by its days
# elapsed / days in the period. A bond that pays at maturity compounds: each
# full period's interest joins the value the next period earns on. A coupon
# bond earns simple interest: its coupons are kept in its value until it
# settles, as no coupon cash entry is booked.
#
# Valuation and the bond's period history read the same steps, so they can't
# disagree. Valuing a bond for every day of a balance sync resumes from the
# last period boundary reached instead of replaying every period.
class BondPosition::Accrual
  PERIOD_MONTHS = {
    "monthly" => 1,
    "quarterly" => 3,
    "semi_annual" => 6,
    "annual" => 12,
    "at_maturity" => 12
  }.freeze

  Period = Data.define(:number, :start_on, :end_on, :annual_rate, :opening_value, :interest, :closing_value, :partial) do
    def partial?
      partial
    end
  end

  State = Data.define(:index, :cursor, :value, :unpaid_coupons)

  attr_reader :principal, :annual_rate, :start_on, :end_on, :coupon_frequency

  # @param principal [BigDecimal] the amount paid
  # @param annual_rate [BigDecimal] the yearly rate as a fraction (0.0425 for 4.25%)
  # @param start_on [Date] the purchase date
  # @param end_on [Date] the maturity date; nothing accrues after it
  # @param coupon_frequency [String] one of PERIOD_MONTHS' keys
  def initialize(principal:, annual_rate:, start_on:, end_on:, coupon_frequency:)
    @principal = principal.to_d
    @annual_rate = annual_rate.to_d
    @start_on = start_on
    @end_on = end_on
    @coupon_frequency = coupon_frequency.to_s
    @period_months = PERIOD_MONTHS.fetch(@coupon_frequency, 12)
    @checkpoints = [ State.new(index: 0, cursor: start_on, value: @principal, unpaid_coupons: 0.to_d) ]
  end

  def compounding?
    coupon_frequency == "at_maturity"
  end

  # The bond's value on `date`: principal plus interest accrued so far.
  def value_on(date)
    target = [ date, end_on ].min
    return principal if target <= start_on

    state = @checkpoints[(@checkpoints.bsearch_index { |checkpoint| checkpoint.cursor > target } || @checkpoints.size) - 1]
    while state.cursor < target
      state, _period = step(state, target)
    end

    state.value + state.unpaid_coupons
  end

  # Each period from the purchase date through `date` (or maturity), the last
  # one cut short when it hasn't ended yet.
  def periods(through:)
    target = [ through, end_on ].min
    state = @checkpoints.first
    periods = []

    while state.cursor < target
      state, period = step(state, target)
      periods << period
    end

    periods
  end

  private
    # Advances from `state` to the next period boundary, or to `target` when
    # that comes first. Remembers each boundary reached for value_on.
    def step(state, target)
      # Steps start on a period boundary, so a full period's share is exactly 1.
      boundary = boundary_on(state.index + 1)
      next_cursor = [ boundary, target ].min
      full_period = next_cursor == boundary
      share = (next_cursor - state.cursor).to_i.to_d / (boundary - state.cursor).to_i
      interest = state.value * annual_rate * @period_months / 12 * share

      closing_value = compounding? && full_period ? state.value + interest : state.value
      unpaid_coupons = compounding? && full_period ? state.unpaid_coupons : state.unpaid_coupons + interest
      next_state = State.new(index: full_period ? state.index + 1 : state.index, cursor: next_cursor, value: closing_value, unpaid_coupons:)

      if full_period && next_cursor > @checkpoints.last.cursor
        @checkpoints << next_state
      end

      period = Period.new(
        number: state.index + 1,
        start_on: state.cursor,
        end_on: next_cursor,
        annual_rate:,
        opening_value: state.value + state.unpaid_coupons,
        interest:,
        closing_value: next_state.value + next_state.unpaid_coupons,
        partial: !full_period
      )

      [ next_state, period ]
    end

    def boundary_on(index)
      boundary_on_month(index * @period_months)
    end

    # Counted from the purchase date each time, so a month-end purchase keeps
    # its day where the month has one (31 Jan -> 28 Feb -> 31 Mar).
    def boundary_on_month(months)
      start_on + months.months
    end
end
