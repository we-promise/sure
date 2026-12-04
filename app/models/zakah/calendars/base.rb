# The calendar interface. Subclasses implement from_date, to_date and
# month_length; each returns nil for a date the calendar doesn't cover, and
# the caller records that as an outside_calendar_range gap.
#
# A Hijri day begins at sunset, but these calendars map whole Gregorian dates:
# the date a user enters has no time of day. That is an app convention; a
# start after maghrib may count from the day before.
class Zakah::Calendars::Base
  # Date -> Zakah::HijriDate, or nil.
  def from_date(date)
    raise NotImplementedError
  end

  # Zakah::HijriDate -> Date, or nil when the calendar doesn't cover it or
  # the day doesn't exist in that month.
  def to_date(hijri)
    raise NotImplementedError
  end

  # Days in a Hijri month (29 or 30), or nil.
  def month_length(year, month)
    raise NotImplementedError
  end

  # The same Hijri date one year later. missing_day (the madhab's
  # hawl[:missing_day]) says what to do when that month is a day shorter.
  def anniversary(date, missing_day:)
    start = from_date(date)
    return if start.nil?

    length = month_length(start.year + 1, start.month)
    return if length.nil?

    to_date(Zakah::HijriDate.new(year: start.year + 1, month: start.month,
                                 day: existing_day(start.day, length, missing_day)))
  end

  private
    def existing_day(day, length, missing_day)
      case missing_day
      when :last_day_of_month then [ day, length ].min
      else raise ArgumentError, "unknown missing_day: #{missing_day.inspect}"
      end
    end
end
