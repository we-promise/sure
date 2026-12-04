# The Umm al-Qura calendar, from a table of month start dates
# (config/zakah/umm_al_qura.yml, written by bin/zakah-umm-al-qura.mjs from
# ICU). A table instead of a formula: Umm al-Qura months follow the Saudi
# authorities' published dates, which no arithmetic rule reproduces.
class Zakah::Calendars::UmmAlQura < Zakah::Calendars::Base
  Table = Data.define(:first_year, :starts, :end_on)

  def self.load_table(path)
    data = YAML.safe_load_file(path)
    months = data.fetch("months")
    starts = months.sort.flat_map { |_year, dates| dates.map { |date| Date.iso8601(date) } }.freeze
    Table.new(first_year: months.keys.min, starts: starts, end_on: Date.iso8601(data.fetch("end_on")))
  end

  TABLE = load_table(Rails.root.join("config/zakah/umm_al_qura.yml"))

  def from_date(date)
    return unless covers?(date)

    index = (table.starts.bsearch_index { |start| start > date } || table.starts.size) - 1
    year, month = (table.first_year * 12 + index).divmod(12)
    Zakah::HijriDate.new(year: year, month: month + 1, day: (date - table.starts[index]).to_i + 1)
  end

  def to_date(hijri)
    length = month_length(hijri.year, hijri.month)
    return unless length && hijri.day.between?(1, length)

    table.starts[index_of(hijri.year, hijri.month)] + (hijri.day - 1)
  end

  def month_length(year, month)
    return unless month.between?(1, 12)

    index = index_of(year, month)
    return unless index.between?(0, table.starts.size - 1)

    ((table.starts[index + 1] || table.end_on) - table.starts[index]).to_i
  end

  # The first and last Gregorian days the table covers.
  def first_on = table.starts.first
  def last_on = table.end_on - 1

  private
    def table = TABLE

    def covers?(date) = date >= first_on && date <= last_on

    def index_of(year, month) = (year - table.first_year) * 12 + (month - 1)
end
