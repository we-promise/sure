require "bigdecimal"
require "date"

module Zakat
  class HawlCalculator
    # The caller provides verified, comparable daily totals and thresholds in one currency.
    Observation = Struct.new(:date, :wealth, :nisab, :acquisition, keyword_init: true)
    Result = Struct.new(:status, :start_date, :due_date, :reason, :calendar_evidence, keyword_init: true)

    def initialize(rules:, calendar:)
      @rules = rules
      @calendar = calendar
    end

    def calculate(history:, as_of:, history_starts_at_crossing: false)
      unless @rules.hawl_calendar == :hijri && @rules.reset_hawl_below_nisab?
        return result(:needs_review, reason: :unsupported_hawl_policy)
      end

      unless as_of.instance_of?(Date) && history.any? && history.all? { |row| row.date.instance_of?(Date) } &&
          history.last.date == as_of && history.each_cons(2).all? { |left, right| left.date.next_day == right.date }
        return result(:needs_review, reason: :incomplete_daily_history)
      end

      if history.any? { |row| row.acquisition == :uncertain_transfer }
        return result(:needs_review, reason: :transfer_requires_review)
      end

      start_date = nil
      crossing_known = history_starts_at_crossing == true
      acquisition_review = false

      history.each do |row|
        wealth = decimal(row.wealth)
        nisab = decimal(row.nisab)
        return result(:needs_review, reason: :missing_balance_or_nisab) unless wealth && nisab&.positive?

        if wealth < nisab
          start_date = nil
          crossing_known = true
          acquisition_review = false
        elsif start_date
          acquisition_review ||= row.acquisition != :none
        elsif crossing_known
          start_date = row.date
        end
      end

      return result(:below_nisab) if decimal(history.last.wealth) < decimal(history.last.nisab)
      return result(:needs_review, reason: :unknown_crossing_date) unless start_date
      return result(:needs_review, start_date: start_date, reason: :acquisition_requires_review) if acquisition_review

      anniversary = @calendar.anniversary(start_date)
      if anniversary.status != :confirmed
        return result(:needs_review, start_date: start_date, reason: anniversary.reason)
      end

      result(as_of >= anniversary.date ? :completed : :tracking, start_date: start_date,
        due_date: anniversary.date, calendar_evidence: anniversary.evidence)
    end

    private

      def decimal(value)
        return unless value.is_a?(BigDecimal) || value.is_a?(Integer) || value.is_a?(String)
        number = BigDecimal(value.to_s)
        number if number.finite? && !number.negative?
      rescue ArgumentError
        nil
      end

      def result(status, **attributes)
        Result.new(status: status, **attributes).freeze
      end
  end
end
