class ZakatReview::HawlCalendar
  # The civil (tabular) Hijri calendar starts on 16 July 622 in the Julian calendar.
  EPOCH = Date.new(622, 7, 16, Date::JULIAN).jd

  def self.anniversary(date)
    day = date.jd
    year = (30 * (day - EPOCH) + 10_646) / 10_631
    month = (1..12).reverse_each.find { |month| month_start(year, month) <= day }
    offset = day - month_start(year, month)
    first = month_start(year + 1, month)
    following = month == 12 ? month_start(year + 2, 1) : month_start(year + 1, month + 1)
    Date.jd([ first + offset, following - 1 ].min, Date::GREGORIAN)
  end

  def self.maturity(date:, acquired_on:, verified_since:, last_below: nil, calendar_confirmed: false)
    return { status: :unknown } unless acquired_on

    earliest = [ acquired_on, last_below&.next_day ].compact.max
    start_on = [ earliest, verified_since ].max if verified_since
    maturity = anniversary(start_on || earliest)
    tolerance = calendar_confirmed ? 0 : 1
    status = if start_on && date >= maturity + tolerance
      :mature
    elsif date < anniversary(earliest) - tolerance
      :pending
    else
      :unknown
    end
    { status: status, start_on: start_on, matures_on: maturity }
  end

  private_class_method def self.month_start(year, month)
    EPOCH + (year - 1) * 354 + (3 + 11 * year) / 30 + (59 * (month - 1) + 1) / 2
  end
end
