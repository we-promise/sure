# Which Hijri year a season is for, from the Umm al-Qura table. Until
# 1 Shawwal has passed, that is the current Hijri year; after it, the next
# year's season is suggested. Outside the table there is no year, never a guess.
class Fitr::SeasonYear
  attr_reader :today

  def initialize(today: Date.current, eid_date: Fitr::EidDate.new)
    @today = today
    @eid_date = eid_date
  end

  def current
    return @current if defined?(@current)

    @current = eid_date.hijri_year(on: today)
  end

  def expected_eid_on(hijri_year = current)
    eid_date.expected_on(hijri_year) if hijri_year
  end

  # 1 Shawwal of the current year is behind us; Eid day itself still counts.
  def eid_passed?
    eid = expected_eid_on
    !eid.nil? && today > eid
  end

  def next_year = current && current + 1

  # The year whose Eid comes next.
  def upcoming = eid_passed? ? next_year : current

  # A season can be started for the current year, and for the next one once
  # this year's Eid has passed.
  def startable?(hijri_year)
    !current.nil? && [ current, upcoming ].include?(hijri_year)
  end

  # A season whose Eid is behind us: any year before the upcoming one.
  # Outside the table nothing is known to be past.
  def past?(hijri_year)
    !upcoming.nil? && hijri_year < upcoming
  end

  private
    attr_reader :eid_date
end
