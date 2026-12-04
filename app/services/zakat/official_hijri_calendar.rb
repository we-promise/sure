require "date"

module Zakat
  class OfficialHijriCalendar
    # Supply records verified against the selected country's announcements.
    MonthStart = Struct.new(:country, :year, :month, :date, :source, keyword_init: true)
    Anniversary = Struct.new(:status, :date, :reason, :evidence, keyword_init: true)

    def initialize(country:, month_starts:)
      raise ArgumentError, "Expected a two-letter country code" unless country.is_a?(String) && /\A[A-Z]{2}\z/.match?(country)

      @months = {}
      month_starts.each do |record|
        next unless record.country == country

        unless record.year.is_a?(Integer) && record.year.positive? && record.month.is_a?(Integer) &&
            (1..12).cover?(record.month) && record.date.instance_of?(Date) &&
            record.source.is_a?(String) && !record.source.strip.empty?
          raise ArgumentError, "Invalid official Hijri month record"
        end

        key = [record.year, record.month]
        raise ArgumentError, "Duplicate official Hijri month" if @months.key?(key)
        @months[key] = MonthStart.new(country: country.dup.freeze, year: record.year, month: record.month,
          date: record.date, source: record.source.dup.freeze).freeze
      end
    end

    def anniversary(start_date)
      origin = @months.values.select do |record|
        following = next_month(record)
        following && valid_month?(record, following) && start_date >= record.date && start_date < following.date
      end
      return unavailable(:official_calendar_unavailable) unless origin.one?

      first = origin.first
      target = @months[[first.year + 1, first.month]]
      following = next_month(target) if target
      return unavailable(:official_calendar_unavailable) unless following && valid_month?(target, following)

      offset = (start_date - first.date).to_i
      date = target.date + offset
      return unavailable(:anniversary_day_requires_policy) if date >= following.date

      Anniversary.new(status: :confirmed, date: date,
        evidence: [first, next_month(first), target, following].uniq.freeze).freeze
    end

    private

      def next_month(record)
        @months[record.month == 12 ? [record.year + 1, 1] : [record.year, record.month + 1]]
      end

      def valid_month?(first, following)
        (29..30).cover?(following.date - first.date)
      end

      def unavailable(reason)
        Anniversary.new(status: :official_data_unavailable, reason: reason).freeze
      end
  end
end
