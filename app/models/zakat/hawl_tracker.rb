# Follows the hawl (R1, R1c) over a daily series of net zakatable wealth.
#
# Each day's nisab is the nisab weight of the metal times that day's price per
# gram (R1a), in the same currency as the wealth series. A hawl starts on the
# first day net wealth is at or above nisab and completes one year later. What
# stops a hawl early depends on the method:
#
# - Majority: any day below nisab. A new hawl starts on the first day wealth is
#   at or above nisab again.
# - Hanafi: only the first and last day are compared with nisab, but a fall to
#   zero or below stops the hawl.
#
# When a hawl completes, the next one starts on the same day and ends on the
# next anniversary of the first hawl's start, so wealth that stays above nisab
# is assessed on the same date every year.
#
# Days missing from either series carry the last known value forward, the same
# way Sure's balance sheet treats days without a balance row. If a day has no
# usable price on or before it (none at all, or zero or below), tracking stops
# there and the result is withheld: see #withheld_on and #withheld_reason.
class Zakat::HawlTracker
  # stopped_on is the day the hawl was broken or tracking was withheld; nil for
  # a hawl that completed or is still running.
  Hawl = Data.define(:start_date, :end_date, :stopped_on) do
    def initialize(start_date:, end_date:, stopped_on: nil)
      super
    end

    def days_left(as_of)
      [ (end_date - as_of).to_i, 0 ].max
    end

    def running_on?(date)
      start_date <= date && date < (stopped_on || end_date)
    end
  end

  # kind: :started, :broken, :completed or :withheld. reason explains why, as a
  # key the explanation panel translates. nisab is nil on a :withheld event.
  Event = Data.define(:date, :kind, :reason, :wealth, :nisab)

  attr_reader :method, :calendar, :nisab_metal

  # price_by_date: { date => Money price per gram } or one Money for every day.
  def initialize(wealth_by_date:, price_by_date:, method: Zakat::Rules::DEFAULT_OPTIONS[:hawl_method],
                 calendar: Zakat::LunarCalendar, nisab_metal: Zakat::Rules::DEFAULT_OPTIONS[:nisab_metal])
    @method = Zakat::Rules.validate_option!(:hawl_method, method)
    Zakat::Rules.validate_option!(:calendar, calendar.kind)
    @nisab_metal = Zakat::Rules.validate_option!(:nisab_metal, nisab_metal)

    @wealth_by_date = wealth_by_date
    @price_by_date = price_by_date
    @calendar = calendar
  end

  # Every hawl in order: completed, stopped and the one still running.
  def hawls
    result.hawls
  end

  def events
    result.events
  end

  def completed_hawls
    result.completed_hawls
  end

  # The hawl still running on the last day of the series, if any.
  def current_hawl
    result.current_hawl
  end

  # The first day without a usable price, when tracking stopped there.
  def withheld_on
    result.withheld_on
  end

  # :missing_gold_price, :invalid_gold_price (or the silver equivalents), or nil.
  def withheld_reason
    result.withheld_reason
  end

  def withheld?
    withheld_on.present?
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

  # The hawl to assess on `date`: one that completed on that day, otherwise
  # the one running on it, even if it was broken later; otherwise nil.
  def hawl_on(date)
    completed_hawls.find { |hawl| hawl.end_date == date } || hawls.find { |hawl| hawl.running_on?(date) }
  end

  def hawl_start_date
    (current_hawl || last_completed_hawl)&.start_date
  end

  def due_date
    (current_hawl || last_completed_hawl)&.end_date
  end

  private
    attr_reader :wealth_by_date, :price_by_date

    # Built in one go and kept only when it finishes, so a failure part-way
    # raises again on the next read instead of leaving a partial result.
    def result
      @result ||= begin
        walk = Walk.new(method: method, calendar: calendar, nisab_metal: nisab_metal)
        each_day { |date, wealth, price| break unless walk.step(date, wealth, price) }
        walk.freeze
      end
    end

    def each_day
      return if wealth_by_date.empty?

      first_date, last_date = wealth_by_date.keys.minmax
      wealth = nil
      price = latest_price_before(first_date)

      (first_date..last_date).each do |date|
        wealth = wealth_by_date.fetch(date, wealth)
        price = price_on(date) || price

        yield date, wealth, price
      end
    end

    def price_on(date)
      price_by_date.is_a?(Money) ? price_by_date : price_by_date[date]
    end

    def latest_price_before(date)
      return price_by_date if price_by_date.is_a?(Money)

      earlier = price_by_date.keys.select { |key| key < date }.max
      earlier && price_by_date[earlier]
    end

    # The day-by-day state of one tracking run.
    class Walk
      attr_reader :hawls, :completed_hawls, :events, :current_hawl, :withheld_on, :withheld_reason

      def initialize(method:, calendar:, nisab_metal:)
        @method = method
        @calendar = calendar
        @nisab_metal = nisab_metal
        @hawls = []
        @completed_hawls = []
        @events = []
        @current_hawl = nil
        @anchor = nil
      end

      # Returns false once tracking has to stop.
      def step(date, wealth, price)
        price_status = Zakat::Nisab.price_status(price)
        unless price_status == :ok
          withhold(date, wealth, :"#{price_status}_#{@nisab_metal}_price")
          return false
        end

        nisab = Zakat::Nisab.new(metal: @nisab_metal, price_per_gram: price).amount

        if @current_hawl.nil?
          start_hawl(date, wealth, nisab, :reached_nisab) if wealth >= nisab
        elsif date >= @current_hawl.end_date
          finish_hawl(date, wealth, nisab)
        elsif (reason = break_reason(wealth, nisab))
          break_hawl(date, wealth, nisab, reason)
        end

        true
      end

      def freeze
        [ @hawls, @completed_hawls, @events ].each(&:freeze)
        super
      end

      private
        def break_reason(wealth, nisab)
          case @method
          when :majority then :below_nisab if wealth < nisab
          when :hanafi then :fell_to_zero unless wealth.positive?
          end
        end

        def finish_hawl(date, wealth, nisab)
          if wealth < nisab
            break_hawl(date, wealth, nisab, @method == :hanafi ? :below_nisab_at_end : :below_nisab)
          else
            @completed_hawls << @current_hawl
            record(date, :completed, :held_for_a_year, wealth, nisab)
            start_hawl(date, wealth, nisab, :previous_hawl_completed)
          end
        end

        def start_hawl(date, wealth, nisab, reason)
          @anchor = date unless reason == :previous_hawl_completed
          @current_hawl = Zakat::HawlTracker::Hawl.new(start_date: date, end_date: @calendar.hawl_end_for(date, anchor: @anchor))
          @hawls << @current_hawl
          record(date, :started, reason, wealth, nisab)
        end

        def break_hawl(date, wealth, nisab, reason)
          stop_current_hawl(date)
          record(date, :broken, reason, wealth, nisab)
        end

        def withhold(date, wealth, reason)
          stop_current_hawl(date)
          @withheld_on = date
          @withheld_reason = reason
          record(date, :withheld, reason, wealth, nil)
        end

        def stop_current_hawl(date)
          return if @current_hawl.nil?

          @hawls[-1] = @current_hawl.with(stopped_on: date)
          @current_hawl = nil
        end

        def record(date, kind, reason, wealth, nisab)
          @events << Zakat::HawlTracker::Event.new(date: date, kind: kind, reason: reason, wealth: wealth, nisab: nisab)
        end
    end
    private_constant :Walk
end
