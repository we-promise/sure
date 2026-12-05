# The expected 1 Shawwal, read from the Umm al-Qura table Zakat al-Mal uses.
# Read-only: years outside the table give nil, never a guess. The actual Eid
# may differ with local moon sighting, and the page says so.
class Fitr::EidDate
  SHAWWAL = 10

  def initialize(calendar: Zakah::Calendar.for(:umm_al_qura))
    @calendar = calendar
  end

  def expected_on(hijri_year)
    calendar.to_date(Zakah::HijriDate.new(year: hijri_year, month: SHAWWAL, day: 1))
  end

  # The Hijri year a date falls in, or nil outside the table.
  def hijri_year(on: Date.current)
    calendar.from_date(on)&.year
  end

  private
    attr_reader :calendar
end
