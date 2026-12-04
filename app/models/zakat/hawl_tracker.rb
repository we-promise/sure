# Follows the hawl (R1, R1c) over a daily series of net zakatable wealth.
#
# A hawl starts on the first day net wealth is at or above nisab and completes
# one calendar year later. What stops a hawl early depends on the method:
#
# - Majority: any day below nisab. A new hawl starts the next day wealth is at
#   or above nisab again.
# - Hanafi: only the first and last day are compared with nisab, but a fall to
#   zero or below stops the hawl.
#
# When a hawl completes, the next one starts on the same day, so wealth that
# stays above nisab is assessed once a year on the same anniversary.
#
# Days missing from either series carry the last known value forward, the same
# way Sure's balance sheet treats days without a balance row.
class Zakat::HawlTracker
  Hawl = Data.define(:start_date, :end_date) do
    def days_left(as_of)
      [ (end_date - as_of).to_i, 0 ].max
    end
  end

  # kind: :started, :broken or :completed. reason explains why, as a key the
  # explanation panel translates.
  Event = Data.define(:date, :kind, :reason, :wealth, :nisab)

  attr_reader :method, :calendar

  def initialize(wealth_by_date:, nisab_by_date:, method: :majority, calendar: Zakat::LunarCalendar)
    @method = method.to_sym
    raise ArgumentError, "Unknown hawl method: #{method.inspect}" unless Zakat::Rules::HAWL_METHODS.include?(@method)

    @wealth_by_date = wealth_by_date
    @nisab_by_date = nisab_by_date
    @calendar = calendar
  end

  def events
    track! unless defined?(@events)
    @events
  end

  def completed_hawls
    track! unless defined?(@completed_hawls)
    @completed_hawls
  end

  # The hawl still running on the last day of the series, if any.
  def current_hawl
    track! unless defined?(@current_hawl)
    @current_hawl
  end

  def breaks
    events.select { |event| event.kind == :broken }
  end

  def last_completed_hawl
    completed_hawls.last
  end

  def completed?
    completed_hawls.any?
  end

  def hawl_start_date
    (current_hawl || last_completed_hawl)&.start_date
  end

  def due_date
    (current_hawl || last_completed_hawl)&.end_date
  end

  private
    attr_reader :wealth_by_date, :nisab_by_date

    def track!
      @events = []
      @completed_hawls = []
      @current_hawl = nil

      each_day do |date, wealth, nisab|
        if @current_hawl.nil?
          start_hawl(date, wealth, nisab, :reached_nisab) if wealth >= nisab
        elsif date >= @current_hawl.end_date
          finish_hawl(date, wealth, nisab)
        elsif (reason = break_reason(wealth, nisab))
          break_hawl(date, wealth, nisab, reason)
        end
      end
    end

    def break_reason(wealth, nisab)
      case method
      when :majority then :below_nisab if wealth < nisab
      when :hanafi then :fell_to_zero unless wealth.positive?
      end
    end

    def finish_hawl(date, wealth, nisab)
      if wealth < nisab
        break_hawl(date, wealth, nisab, method == :hanafi ? :below_nisab_at_end : :below_nisab)
      else
        @completed_hawls << @current_hawl
        record(date, :completed, :held_for_a_year, wealth, nisab)
        start_hawl(date, wealth, nisab, :previous_hawl_completed)
      end
    end

    def start_hawl(date, wealth, nisab, reason)
      @current_hawl = Hawl.new(start_date: date, end_date: calendar.hawl_end_for(date))
      record(date, :started, reason, wealth, nisab)
    end

    def break_hawl(date, wealth, nisab, reason)
      @current_hawl = nil
      record(date, :broken, reason, wealth, nisab)
    end

    def record(date, kind, reason, wealth, nisab)
      @events << Event.new(date: date, kind: kind, reason: reason, wealth: wealth, nisab: nisab)
    end

    def each_day
      return if wealth_by_date.empty?

      first_date, last_date = wealth_by_date.keys.minmax
      wealth = nil
      nisab = latest_nisab_before(first_date)

      (first_date..last_date).each do |date|
        wealth = wealth_by_date.fetch(date, wealth)
        nisab = nisab_on(date) || nisab
        raise ArgumentError, "No nisab is available on or before #{date}" if nisab.nil?

        yield date, wealth, nisab
      end
    end

    def nisab_on(date)
      nisab_by_date.is_a?(Money) ? nisab_by_date : nisab_by_date[date]
    end

    def latest_nisab_before(date)
      return nisab_by_date if nisab_by_date.is_a?(Money)

      earlier = nisab_by_date.keys.select { |key| key < date }.max
      earlier && nisab_by_date[earlier]
    end
end
