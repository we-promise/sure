# What the Add vests form enters: one vest, or several a fixed number of months
# apart. Dates that already have a vest are skipped, so the units withheld and
# proceeds recorded on one are never overwritten.
class EquityVest::Schedule
  include ActiveModel::Model
  include ActiveModel::Attributes

  MAX_VESTS = 120

  attr_accessor :account
  attr_reader :added, :skipped

  attribute :equity_grant_id, :string
  attribute :vest_date, :date
  attribute :units, :decimal
  attribute :every_months, :integer
  attribute :count, :integer

  validates :grant, :vest_date, presence: true
  validates :units, numericality: { greater_than: 0, less_than: EquityGrant::AMOUNT_LIMIT }
  validates :count, numericality: { in: 1..MAX_VESTS }, allow_nil: true
  validates :every_months, numericality: { in: 1..MAX_VESTS }, if: :repeating?

  def grant
    @grant ||= account.equity_grants.find_by(id: equity_grant_id)
  end

  def save
    return false unless valid?

    # Locked, so the same form sent twice skips the dates the first one added.
    grant.with_lock do
      taken = grant.vests.where(vest_date: dates).pluck(:vest_date)
      (dates - taken).each { |date| grant.vests.create!(vest_date: date, units: units) }
      @skipped = taken.size
      @added = dates.size - taken.size
    end
    true
  end

  private
    def repeating?
      count.to_i > 1
    end

    # Counted from the first date, so a schedule from the 31st returns to it
    # after a shorter month.
    def dates
      return [ vest_date ] unless repeating?

      Array.new(count) { |index| vest_date >> (every_months * index) }
    end
end
