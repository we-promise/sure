# Zakat anniversaries on the Gregorian calendar, for users who pay on a fixed
# solar date at the scaled rate (R1b). An anchor of 29 February falls on
# 28 February in years that have no leap day.
module Zakat::SolarCalendar
  class << self
    def kind
      :solar
    end

    def hawl_start_for(anniversary_date)
      anniversary_date.advance(years: -1)
    end

    def hawl_end_for(start_date)
      start_date.advance(years: 1)
    end

    def next_anniversary(from:, anchor:)
      candidate = anniversary_in(from.year, anchor)
      candidate < from ? anniversary_in(from.year + 1, anchor) : candidate
    end

    def previous_anniversary(from:, anchor:)
      candidate = anniversary_in(from.year, anchor)
      candidate > from ? anniversary_in(from.year - 1, anchor) : candidate
    end

    private
      # Always counted from the anchor, so a 29 February anchor returns to the
      # 29th in leap years instead of drifting to the 28th for good.
      def anniversary_in(year, anchor)
        anchor.advance(years: year - anchor.year)
      end
  end
end
