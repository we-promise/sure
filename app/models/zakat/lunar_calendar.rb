# Zakat anniversaries on a lunar year of 354 whole days (R1). Moon sighting is
# not modelled, so dates may differ by a day or two from a Hijri calendar.
module Zakat::LunarCalendar
  YEAR_DAYS = Zakat::Rules::LUNAR_YEAR_DAYS

  class << self
    def kind
      :lunar
    end

    def hawl_start_for(anniversary_date)
      anniversary_date - YEAR_DAYS
    end

    def hawl_end_for(start_date)
      start_date + YEAR_DAYS
    end

    # First anniversary on or after `from`, counted in whole lunar years from `anchor`.
    def next_anniversary(from:, anchor:)
      anchor + (years_between(anchor, from).ceil * YEAR_DAYS)
    end

    # Last anniversary on or before `from`.
    def previous_anniversary(from:, anchor:)
      anchor + (years_between(anchor, from).floor * YEAR_DAYS)
    end

    private
      def years_between(anchor, date)
        Rational(date - anchor, YEAR_DAYS)
      end
  end
end
