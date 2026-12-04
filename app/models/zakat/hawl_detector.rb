# Finds zakat years (hawls) from a daily wealth series and a daily nisab
# series, following the profile's rule for a mid-year dip below nisab:
#
# * full_year_reset (Maliki, Shafi'i, Hanbali, contemporary): the year starts
#   on the first day wealth reaches nisab and breaks on any day it falls below;
#   a new year starts when nisab is reached again.
# * start_end (Hanafi): only the first and last day matter. Dips are recorded
#   but ignored; the year breaks only if the wealth is lost entirely. At the
#   end, zakat is due only if wealth is at nisab on that day.
#
# A completed year is followed immediately by the next one while wealth stays
# at nisab. Days without a nisab price are skipped, never guessed.
class Zakat::HawlDetector
  Hawl = Data.define(:started_on, :due_on, :status, :ended_on, :zakat_due) do
    # status: :in_progress, :completed (zakat due), :lapsed (ended below nisab), :broken
    def in_progress? = status == :in_progress
    def completed? = status == :completed
    def days_elapsed(as_of) = ([ as_of, due_on ].min - started_on).to_i
  end

  Event = Data.define(:date, :kind, :wealth, :nisab)
  # kind: :nisab_reached, :dipped_below, :recovered, :hawl_broken, :hawl_completed, :hawl_lapsed, :wealth_lost

  attr_reader :wealth, :nisab, :profile, :start_override

  # wealth: { date => BigDecimal }, nisab: { date => BigDecimal or nil }
  def initialize(wealth:, nisab:, profile:, start_override: nil)
    @wealth = wealth
    @nisab = nisab
    @profile = profile
    @start_override = start_override
  end

  def hawls
    run unless @hawls
    @hawls
  end

  def events
    run unless @events
    @events
  end

  def current
    hawls.reverse.find(&:in_progress?)
  end

  def last_completed
    hawls.reverse.find(&:completed?)
  end

  def completed
    hawls.select(&:completed?)
  end

  private
    def run
      @hawls = []
      @events = []
      start = nil
      below_since = nil
      days = wealth.keys.sort

      # A start date the user knows is taken as given: detection begins there,
      # or at the first recorded balance if the history starts later.
      if start_override
        start = start_override
        first_balance = days.find { |day| wealth[day].positive? }
        skip_until = [ start_override, first_balance ].compact.max
        event(start_override, :nisab_reached, wealth.fetch(start_override, BigDecimal("0")), nisab[start_override] || BigDecimal("0"))
      end

      days.each do |day|
        next if skip_until && day < skip_until

        w = wealth[day]
        n = nisab[day]
        next if n.nil?

        above = w >= n

        if start.nil?
          if above
            start = day
            event(day, :nisab_reached, w, n)
          end
          next
        end

        if w <= 0
          event(day, :wealth_lost, w, n)
          close(start, day, :broken)
          start = nil
          below_since = nil
          next
        end

        if !above
          if profile.hawl_resets_on_dip?
            event(day, :hawl_broken, w, n)
            close(start, day, :broken)
            start = nil
            next
          elsif below_since.nil?
            below_since = day
            event(day, :dipped_below, w, n)
          end
        elsif below_since
          event(day, :recovered, w, n)
          below_since = nil
        end

        due = profile.hawl_due_on(start)
        next unless day >= due

        if above
          @hawls << Hawl.new(started_on: start, due_on: due, status: :completed, ended_on: day, zakat_due: true)
          event(day, :hawl_completed, w, n)
          start = day
        else
          @hawls << Hawl.new(started_on: start, due_on: due, status: :lapsed, ended_on: day, zakat_due: false)
          event(day, :hawl_lapsed, w, n)
          start = nil
        end
        below_since = nil
      end

      if start
        @hawls << Hawl.new(started_on: start, due_on: profile.hawl_due_on(start), status: :in_progress, ended_on: nil, zakat_due: false)
      end
    end

    def close(start, day, status)
      @hawls << Hawl.new(started_on: start, due_on: profile.hawl_due_on(start), status: status, ended_on: day, zakat_due: false)
    end

    def event(day, kind, w, n)
      @events << Event.new(date: day, kind: kind, wealth: w, nisab: n)
    end
end
