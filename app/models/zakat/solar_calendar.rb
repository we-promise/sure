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

    # The first anniversary of `anchor` after `start_date`. A hawl that follows
    # a completed one keeps the first hawl's start as its anchor, so the
    # anniversary does not drift (a 29 February start returns to the 29th).
    def hawl_end_for(start_date, anchor: start_date)
      next_anniversary(from: start_date + 1, anchor: anchor)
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
