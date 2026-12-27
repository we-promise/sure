# The milestones on the way to financial independence: the years
# the portfolio reaches a quarter, a half, three quarters and all of the FI
# number, and Coast FI.
#
# Pure, like RetirementPlan::Simulation: it reads the simulation's rows and is
# handed everything else, and nothing here reads the clock, the database or
# the current request.
#
# Everything is compared in today's money: the FI number is today's spending
# over the withdrawal rate, so each year's `end_value_real` is set against it
# rather than the nominal value.
#
# Coast FI is the first year from which the portfolio, with no further saving,
# would grow at the real return to the FI number by retirement:
#
#   end_value_real(t) >= FI / (1 + real)^(retirement_year - t - 1 + q)
#
# where real = (1 + r) / (1 + i) - 1. A year's end value has the years after it,
# up to the one before retirement, left to grow, and the saving part q of the
# retirement year: 0 retiring on 1 January, 181/365 on 1 July 2030.
class RetirementPlan::Milestones
  FRACTIONS = { "fi_25" => BigDecimal("0.25"), "fi_50" => BigDecimal("0.5"), "fi_75" => BigDecimal("0.75"), "fi_100" => BigDecimal("1") }.freeze

  # `year` is nil when the milestone was already passed or is never reached
  # within the plan; `reached_already` tells the two apart.
  #
  # The four FI milestones are always present. Coast FI is left out entirely,
  # not given a nil year, when there is no retirement year or it is already
  # past: there is no saving year to coast from. A caller must read a missing
  # `coast` as "not applicable", never as reached.
  Milestone = Data.define(:key, :year, :age, :reached_already)

  def initialize(rows:, current_assets:, fi_number:, expected_annual_return:, inflation_rate:, retirement_year:, first_year:, first_year_fraction:, birth_year:, path_retirement_year: nil, retirement_fraction: 0)
    @rows = rows
    @current_assets = current_assets.to_d
    @fi_number = fi_number&.to_d
    @real_growth = (1 + expected_annual_return.to_d) / (1 + inflation_rate.to_d)
    @retirement_year = retirement_year
    # The rows stop saving when their own path retires, which in FIRE mode can
    # be before the plan's date. The Coast target still runs to the plan's.
    @saving_until = [ retirement_year, path_retirement_year ].compact.min
    @first_year = first_year
    # Today's assets have only the part of this year left to grow before the
    # whole years after it, as the Simulation's first row does.
    @first_year_fraction = first_year_fraction.to_d
    @retirement_fraction = retirement_fraction.to_d
    # Required: every milestone reached in a year carries the age it is
    # reached at. RetirementPlan#milestones only calls this for a plannable
    # plan, which has one.
    raise ArgumentError, "birth_year is required" if birth_year.nil?

    @birth_year = birth_year
  end

  def all
    return [] if @fi_number.nil? || !@fi_number.positive?

    FRACTIONS.map { |key, fraction| fi_milestone(key, @fi_number * fraction) } + [ coast ].compact
  end

  private
    def fi_milestone(key, amount)
      return milestone(key, nil, reached_already: true) if @current_assets >= amount

      row = @rows.detect { |r| r.end_value_real >= amount }
      milestone(key, row&.year, reached_already: false)
    end

    # Only the saving years count: once retired, on the plan's date or on the
    # path's if earlier, there is nothing left to coast on. A retirement year
    # already past leaves none at all.
    def coast
      return nil if @retirement_year.nil? || @retirement_year < @first_year
      return milestone("coast", nil, reached_already: true) if @current_assets >= today_coast_target

      row = @rows.detect { |r| saves_in?(r.year) && r.end_value_real >= coast_target(r.year) }
      milestone("coast", row&.year, reached_already: false)
    end

    # The retirement year saves too when the plan retires partway through it.
    def saves_in?(year)
      year < @saving_until || (year == @retirement_year && year == @saving_until && retirement_year_saving_fraction.positive?)
    end

    # The part of the retirement year that still saves: when that is this year,
    # only the days from the reference date to the retirement date, and not
    # above zero once it has passed. Rounded, as the parts of a year can add up
    # to a hair over one.
    def retirement_year_saving_fraction
      return @retirement_fraction if @retirement_year > @first_year

      (@retirement_fraction + @first_year_fraction - 1).round(10)
    end

    # The value at the end of `year` that grows to the FI number by
    # retirement: the whole number once the plan has retired.
    def coast_target(year)
      return @fi_number if year == @retirement_year

      @fi_number / (@real_growth**[ @retirement_year - year - 1, 0 ].max * retirement_year_real_growth)
    end

    # Today's assets have the rest of this year to grow as well as the whole
    # years before retirement and the saving part of the retirement year.
    # Retiring this year, they have only the days from the reference date to
    # the retirement date, none once it has passed.
    def today_coast_target
      return @fi_number / real_growth_over(retirement_year_saving_fraction) if @retirement_year == @first_year

      growth = @real_growth**[ @retirement_year - @first_year - 1, 0 ].max
      growth *= first_year_real_growth * retirement_year_real_growth if @retirement_year > @first_year
      @fi_number / growth
    end

    def real_growth_over(fraction)
      fraction.positive? ? @real_growth.power(fraction, 20) : 1
    end

    def retirement_year_real_growth
      @retirement_fraction.zero? ? 1 : @real_growth.power(@retirement_fraction, 20)
    end

    # BigDecimal#** takes only whole exponents exactly; a part year needs
    # #power with a precision.
    def first_year_real_growth
      @first_year_fraction == 1 ? @real_growth : @real_growth.power(@first_year_fraction, 20)
    end

    def milestone(key, year, reached_already:)
      Milestone.new(key: key, year: year, age: year && year - @birth_year, reached_already: reached_already)
    end
end
