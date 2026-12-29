# The retirement planner's year-by-year projection.
#
# Pure, like RetirementPlan::Projection: every input is handed in, the
# reference date among them, and nothing here reads the clock, the database or
# the current request.
#
# One row per calendar year, from the reference date's year to the year the
# plan's owner reaches the end age. Within a year the withdrawal comes out
# first and the contribution goes in last:
#
#   V(n + 1) = (V(n) - W(n)) * (1 + r) + C(n)
#
# The first year counts only the part of it left from the reference date,
# the date itself included: its growth compounds over that fraction of a year,
# and its contribution and recurring flows are that fraction of a year's. A
# one-off is a single payment and comes out whole. Without this, a plan read
# on 31 December would count a whole year that has a day left.
#
# Before retirement the contribution is what the user saves after today's
# spending, so the seeded streams (today's living costs and loan repayments)
# stay out of it, while streams the user adds move it: an expense comes off
# it, income adds to it, and what the contribution cannot cover comes out of
# the portfolio. From the retirement year, W is spending less income, never
# below zero, and income beyond spending is reinvested as C.
#
# Retirement starts on 1 January of `retirement_year`, or on `retirement_on`
# when given. The retirement-year row is then split at that date: the days
# before it save, as a saving year does, and the days from it on are retired,
# each part its share of the year's days (counted from the reference date in
# the reference year), and the row's flows are the two parts' sum.
#
# `expected_annual_return` is the compound annual return before inflation.
# Amounts are in the money of a date: the contribution in the reference
# date's, a stream in its `valued_on` date's (the reference date when nil).
# Those marked `indexed` grow with `inflation_rate` from that date.
# `end_value_real` is the end value in money of the reference date.
class RetirementPlan::Simulation
  # A calendar-year span of spending or income. `start_year` nil runs from the
  # reference year; `end_year` nil runs to the end age. A one-off is paid once,
  # in its start year. `seeded` marks a stream seeded from today's spending
  # and loans, which the contribution already pays for until retirement.
  Stream = Data.define(:kind, :annual_amount, :start_year, :end_year, :indexed, :valued_on, :seeded) do
    def initialize(kind:, annual_amount:, start_year: nil, end_year: nil, indexed: true, valued_on: nil, seeded: false)
      super(kind: kind.to_s, annual_amount: annual_amount.to_d, start_year:, end_year:, indexed:, valued_on:, seeded:)
    end

    def active_in?(year, first_year)
      if kind == "one_off"
        year == (start_year || first_year)
      else
        (start_year.nil? || year >= start_year) && (end_year.nil? || year <= end_year)
      end
    end
  end

  # The last year from `first_year` up to `last_year` with spending: an
  # expense counted in it, or a one-off paid in it. Nil when there is none.
  # Spending before `first_year` is behind the plan and funds nothing.
  # Retiring after this year there is nothing to fund, so any such retirement
  # would last on no money at all.
  def self.last_spending_year(streams, last_year, first_year:)
    streams.filter_map do |stream|
      year = case stream.kind
      when "expense"
        [ stream.end_year || last_year, last_year ].min if stream.start_year.nil? || stream.start_year <= last_year
      when "one_off"
        stream.start_year if stream.start_year && stream.start_year <= last_year
      end
      year if year && year >= first_year
    end.max
  end

  # The streams with each indexed amount carried from its valuation date to
  # `as_of`, so the many simulations the solver and Monte Carlo build from
  # one set of streams skip that step.
  def self.value_streams_on(streams, as_of:, inflation_rate:)
    factors = {}
    streams.map do |stream|
      next stream if !stream.indexed || stream.valued_on.nil? || stream.valued_on == as_of

      factor = factors[stream.valued_on] ||= inflation_between(stream.valued_on, as_of, inflation_rate.to_d)
      stream.with(annual_amount: stream.annual_amount * factor, valued_on: as_of)
    end
  end

  # Inflation from one date to another, counting each year's days against
  # that year's length, as #first_year_fraction does, so that 31 December
  # to 1 January is a day either way.
  def self.inflation_between(from, to, inflation_rate)
    years = year_position(to) - year_position(from)
    years.frac.zero? ? (1 + inflation_rate)**years.to_i : (1 + inflation_rate).power(years, 20)
  end

  def self.year_position(date)
    date.year + BigDecimal(date.yday - 1) / date.end_of_year.yday
  end

  Row = Data.define(:year, :age, :start_value, :contribution, :withdrawal, :growth, :end_value, :end_value_real)

  attr_reader :as_of, :retirement_year, :retirement_on, :birth_year, :end_age

  def initialize(as_of:, current_assets:, annual_contribution:, expected_annual_return:, inflation_rate:, streams:, retirement_year:, birth_year:, end_age:, retirement_on: nil)
    @as_of = as_of.to_date
    @current_assets = current_assets.to_d
    @annual_contribution = annual_contribution.to_d
    @return_rate = expected_annual_return.to_d
    @inflation_rate = inflation_rate.to_d
    @streams = streams
    @retirement_year = retirement_year
    @retirement_on = retirement_on
    raise ArgumentError, "the retirement date #{retirement_on} is not in the retirement year #{retirement_year}" if retirement_on && retirement_on.year != retirement_year
    @birth_year = birth_year
    @end_age = end_age
    raise ArgumentError, "the end-age year #{last_year} is before the reference year #{first_year}" if last_year < first_year
  end

  def first_year
    as_of.year
  end

  def last_year
    birth_year + end_age
  end

  def rows
    @rows ||= build_rows
  end

  def survives?
    depletion_year.nil?
  end

  # The first year whose withdrawal the portfolio cannot meet.
  def depletion_year
    rows
    @depletion_year
  end

  def depletion_age
    depletion_year && depletion_year - birth_year
  end

  # Each year's [contribution, withdrawal], which do not depend on returns.
  # RetirementPlan::MonteCarlo replays them under varying returns.
  def yearly_flows
    @yearly_flows ||= (first_year..last_year).map { |year| flows_for(year, year - first_year) }
  end

  def inflation_rate
    @inflation_rate
  end

  def current_assets
    @current_assets
  end

  def return_rate
    @return_rate
  end

  # The part of the first year left from the reference date, that day
  # included: 1 from 1 January, 1/365 from 31 December.
  def first_year_fraction
    @first_year_fraction ||= BigDecimal((as_of.end_of_year - as_of).to_i + 1) / as_of.end_of_year.yday
  end

  # Whether none of a year's row saves: every year from the retirement year
  # when retiring on 1 January, otherwise every year after it, and the
  # retirement year itself once the reference date is past the date.
  def retired_in?(year)
    return year >= retirement_year if retirement_on.nil?

    year > retirement_year || (year == retirement_year && retirement_shares.first.zero?)
  end

  # The portfolio on the retirement date, in today's money, before it pays
  # anything in retirement: nil when no day of the retirement year saves.
  # A year's one-offs have no date, and come out first as they do in its row.
  # Rounded, as a share of a year has no exact decimal.
  def value_at_retirement
    return if retirement_on.nil? || (share = retirement_shares.first).zero?

    n = retirement_year - first_year
    net = saving_net(retirement_year, n, share)
    spent = [ -net, 0 ].max + total(retirement_year, "one_off", 1)
    value = [ rows.fetch(n).start_value - spent, 0 ].max * (1 + @return_rate).power(share, 20) + [ net, 0 ].max
    (value / ((n.zero? ? 1 : inflation_factor(years_elapsed(n - 1))) * (1 + @inflation_rate).power(share, 20))).round(10)
  end

  private
    def build_rows
      value = @current_assets
      @depletion_year = nil

      (first_year..last_year).map do |year|
        n = year - first_year
        contribution, withdrawal = flows_for(year, n)
        start_value = value

        if @depletion_year.nil? && withdrawal > value
          @depletion_year = year
        end

        after_withdrawal = [ value - withdrawal, 0 ].max
        growth = after_withdrawal * (growth_factor(n) - 1)
        value = after_withdrawal + growth + contribution

        Row.new(
          year: year, age: year - birth_year, start_value: start_value,
          contribution: contribution, withdrawal: withdrawal, growth: growth,
          end_value: value, end_value_real: value / inflation_factor(years_elapsed(n))
        )
      end
    end

    # Before retirement: the contribution, less manual spending and plus
    # manual income, goes in; what it cannot cover comes out, with one-offs.
    # From the retirement year: spending less income comes out, and income
    # beyond spending goes back in. A retirement year split at a date nets
    # its saving and retired parts.
    def flows_for(year, n)
      one_offs = total(year, "one_off", 1)

      net = if year == retirement_year && @retirement_on
        # A manual stream runs through both parts, so it is counted once over
        # the year: its two shares can add up to a hair over the whole.
        saving_share, retired_share = retirement_shares
        contribution_for(n, saving_share) + net_income(year, part_of_year(n), seeded: false) + net_income(year, retired_share, seeded: true)
      elsif year < retirement_year
        saving_net(year, n, part_of_year(n))
      else
        net_income(year, part_of_year(n))
      end

      [ [ net, 0 ].max, [ -net, 0 ].max + one_offs ]
    end

    def saving_net(year, n, share)
      contribution_for(n, share) + net_income(year, share, seeded: false)
    end

    def contribution_for(n, share)
      @annual_contribution * contribution_inflation(n) * share
    end

    def net_income(year, share, **streams)
      total(year, "income", share, **streams) - total(year, "expense", share, **streams)
    end

    # The retirement year's saving days, before the date, and retired days,
    # from it, each over that year's own length. In the reference year both
    # count from the reference date, so together they make the first row's
    # fraction; a reference date after the retirement date leaves no saving
    # days.
    def retirement_shares
      year_end = @retirement_on.end_of_year
      counted_from = [ @retirement_on.beginning_of_year, as_of ].max
      saving_days = [ (@retirement_on - counted_from).to_i, 0 ].max
      retired_days = (year_end - [ @retirement_on, counted_from ].max).to_i + 1

      [ saving_days, retired_days ].map { |days| BigDecimal(days) / year_end.yday }
    end

    # A one-off is paid whole; a recurring stream only for its `share` of the
    # year: the part of the first year left, or a part of a split retirement
    # year. `seeded` keeps the seeded streams or the manual ones only.
    def total(year, kind, share, seeded: nil)
      share = 1 if kind == "one_off"

      @streams
        .select { |stream| stream.kind == kind && stream.active_in?(year, first_year) && (seeded.nil? || stream.seeded == seeded) }
        .sum(BigDecimal("0")) { |stream| amount_in(stream, year) * share }
    end

    def amount_in(stream, year)
      return stream.annual_amount unless stream.indexed

      stream.annual_amount * inflation_to_reference_date(stream.valued_on) * contribution_inflation(year - first_year)
    end

    # From the date a stream's amount is valued on to the reference date;
    # from there the stream grows as the contribution does.
    def inflation_to_reference_date(valued_on)
      return 1 if valued_on.nil? || valued_on == as_of

      @inflation_to_reference_date ||= {}
      @inflation_to_reference_date[valued_on] ||= self.class.inflation_between(valued_on, as_of, @inflation_rate)
    end

    # The contribution is today's money, so it grows from the reference date
    # to the start of row n, as end_value_real deflates from it: indexed by
    # calendar years instead, 31 December would save a year's inflation more
    # than 1 January did the next morning.
    def contribution_inflation(n)
      n.zero? ? 1 : inflation_factor(years_elapsed(n) - 1)
    end

    def part_of_year(n)
      n.zero? ? first_year_fraction : 1
    end

    # Years from the reference date to the end of row n.
    def years_elapsed(n)
      first_year_fraction + n
    end

    def growth_factor(n)
      n.zero? ? first_year_growth : 1 + @return_rate
    end

    # Whole years exactly; a fraction of a year (only ever f + n) through the
    # first year's inflation, computed once, as BigDecimal#power is costly and
    # the solver runs a simulation per candidate year.
    def inflation_factor(years)
      whole = years.floor
      factor = (1 + @inflation_rate)**whole
      years == whole ? factor : factor * first_year_inflation
    end

    def first_year_growth
      @first_year_growth ||= fractional_power(1 + @return_rate)
    end

    def first_year_inflation
      @first_year_inflation ||= fractional_power(1 + @inflation_rate)
    end

    # BigDecimal#** takes only whole exponents exactly; the first year's
    # fraction needs #power with a precision.
    def fractional_power(base)
      first_year_fraction == 1 ? base : base.power(first_year_fraction, 20)
    end
end
