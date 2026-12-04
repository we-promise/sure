# Hijri dates by the tabular (arithmetic) Islamic calendar, with no gem and no
# network call. A hawl ends on the same Hijri date one year later, which is
# 354 or 355 days, so this is used instead of a fixed day count.
#
# The tabular calendar can differ from Umm al-Qura or local moon sighting by a
# day or two. Pages show these tabular dates in English with a note that local sighting may
# differ by a day or two; the engine only needs consistent anniversaries.
module Zakat::Hijri
  EPOCH = 1_948_439.5
  # The zakat pages are English-only, so months use English transliterations.
  MONTH_NAMES = {
    "en" => %w[Muharram Safar Rabi\ al-Awwal Rabi\ al-Thani Jumada\ al-Ula Jumada\ al-Akhirah Rajab Shaban Ramadan Shawwal Dhu\ al-Qadah Dhu\ al-Hijjah]
  }.freeze

  HijriDate = Data.define(:year, :month, :day) do
    def to_s = format("%04d-%02d-%02d", year, month, day)

    def label(_locale = "en")
      names = MONTH_NAMES.fetch("en")
      "#{day} #{names[month - 1]} #{year}"
    end
  end

  module_function

  def from_date(date)
    jd = date.jd - 0.5
    year = (((30 * (jd - EPOCH)) + 10_646) / 10_631).floor
    month = [ 12, ((jd - (29 + to_jd(year, 1, 1))) / 29.5).ceil + 1 ].min
    day = (jd - to_jd(year, month, 1)).to_i + 1
    HijriDate.new(year: year, month: month, day: day)
  end

  def to_date(year, month, day)
    Date.jd((to_jd(year, month, day) + 0.5).to_i)
  end

  # Same Hijri day `years` later; day 30 falls back to 29 in a short month.
  def add_years(date, years = 1)
    h = from_date(date)
    target_year = h.year + years
    day = [ h.day, month_length(target_year, h.month) ].min
    to_date(target_year, h.month, day)
  end

  def month_length(year, month)
    (to_jd(month == 12 ? year + 1 : year, month == 12 ? 1 : month + 1, 1) - to_jd(year, month, 1)).to_i
  end

  def to_jd(year, month, day)
    day + (29.5 * (month - 1)).ceil + (year - 1) * 354 + ((3 + (11 * year)) / 30.0).floor + EPOCH - 1
  end
end
