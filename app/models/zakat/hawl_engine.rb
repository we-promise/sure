# Works out where the user's zakat year stands from a daily series of
# zakatable base and nisab values. Pure Ruby: no database, no Rails models,
# so every fiqh case can be tested with plain arrays.
#
#   :endpoints  (Hanafi)  nisab is checked when the year starts and ends; a dip
#                         in between is ignored unless wealth reaches zero.
#   :continuous (Shafi'i) nisab must hold every day; any day below it restarts
#                         the year. Zakat is due on the lowest base of the year
#                         and the rest is an optional early payment.
class Zakat::HawlEngine
  Day = Data.define(:date, :base, :nisab)
  Completed = Data.define(:start, :end_date, :base_at_end, :min_base)
  Running = Data.define(:start, :end_date, :days_remaining, :base_now, :min_base)
  Outcome = Data.define(:status, :completed, :running, :due_amount, :advance_amount,
                        :projected_due, :projected_advance, :restarts, :warnings)

  MODES = %i[endpoints continuous].freeze

  def initialize(days:, mode:, rate:, hawl_length:, as_of: nil, anchor: nil)
    raise ArgumentError, "unknown hawl mode #{mode}" unless MODES.include?(mode)

    @days = days.sort_by(&:date)
    @as_of = as_of || @days.last&.date
    @days = @days.select { |d| d.date <= @as_of } if @as_of
    @mode = mode
    @rate = BigDecimal(rate.to_s)
    @hawl_length = hawl_length
    @anchor = anchor
  end

  def call
    return empty_outcome if @days.empty?

    start = nil
    min_base = nil
    completed = nil
    restarts = []
    # First day of the unbroken run of years the current state belongs to.
    chain_start = nil
    completed_chain_start = nil

    @days.each do |day|
      next if @anchor && day.date < @anchor

      if start.nil?
        if day.base >= day.nisab
          start = day.date
          chain_start = day.date
          min_base = day.base
        end
        next
      end

      if day.date >= start + @hawl_length
        min_base = [ min_base, day.base ].min
        if day.base >= day.nisab
          completed = Completed.new(start: start, end_date: start + @hawl_length,
                                    base_at_end: day.base, min_base: min_base)
          completed_chain_start = chain_start
          start = day.date
          min_base = day.base
        else
          restarts << day.date
          start = nil
          min_base = nil
        end
        next
      end

      if breaks_hawl?(day)
        restarts << day.date
        start = nil
        min_base = nil
      else
        min_base = [ min_base, day.base ].min
      end
    end

    build_outcome(start, min_base, completed, restarts, start ? chain_start : completed_chain_start)
  end

  private
    def breaks_hawl?(day)
      case @mode
      when :endpoints then day.base <= 0
      when :continuous then day.base < day.nisab
      end
    end

    def build_outcome(start, min_base, completed, restarts, chain_start)
      warnings = []
      warnings << :missing_history if @anchor.nil? && chain_start == @days.first.date

      running = nil
      if start
        base_now = @days.last.base
        running = Running.new(start: start, end_date: start + @hawl_length,
                              days_remaining: (start + @hawl_length - @as_of).to_i,
                              base_now: base_now, min_base: min_base)
      end

      due, advance = completed ? amounts_for(completed.base_at_end, completed.min_base) : [ zero, zero ]
      projected_due, projected_advance = running ? amounts_for(running.base_now, running.min_base) : [ zero, zero ]

      status = if completed then :due
      elsif running then :hawl_running
      else :below_nisab
      end

      Outcome.new(status: status, completed: completed, running: running,
                  due_amount: due, advance_amount: advance,
                  projected_due: projected_due, projected_advance: projected_advance,
                  restarts: restarts, warnings: warnings)
    end

    # Hanafi pays on the base at the end of the year. Shafi'i pays on the
    # lowest base held all year; the money gained since is an optional advance.
    def amounts_for(base_at_end, min_base)
      case @mode
      when :endpoints
        [ round(base_at_end * @rate), zero ]
      when :continuous
        [ round(min_base * @rate), round((base_at_end - min_base) * @rate) ]
      end
    end

    def round(value)
      BigDecimal(value.to_s).round(2)
    end

    def zero
      BigDecimal("0")
    end

    def empty_outcome
      Outcome.new(status: :below_nisab, completed: nil, running: nil,
                  due_amount: zero, advance_amount: zero,
                  projected_due: zero, projected_advance: zero,
                  restarts: [], warnings: [ :missing_history ])
    end
end
