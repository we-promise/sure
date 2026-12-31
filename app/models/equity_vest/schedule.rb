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
  attribute :units, :decimal, scale: 6 # as the column, so what it would round to zero is refused here
  attribute :every_months, :integer
  attribute :count, :integer

  validates :grant, :vest_date, presence: true
  validates :units, numericality: { greater_than: 0, less_than: EquityGrant::AMOUNT_LIMIT }
  validates :count, numericality: { only_integer: true, in: 1..MAX_VESTS }, allow_nil: true
  validates :every_months, numericality: { only_integer: true, in: 1..MAX_VESTS }, if: :repeating?
  validate :ends_before_forfeiture

  # For the validation. Text that isn't a number is checked as typed, as the type
  # above cuts "12oops" to 12, and a number is checked as it will be saved.
  def units_before_type_cast
    typed = @attributes["units"].value_before_type_cast
    Float(typed, exception: false) ? units : typed
  end

  # As typed, for the validations: the integers above cut 2.9 to 2.
  def count_before_type_cast = @attributes["count"].value_before_type_cast
  def every_months_before_type_cast = @attributes["every_months"].value_before_type_cast

  def grant
    @grant ||= account.equity_grants.find_by(id: equity_grant_id)
  end

  def save
    return false unless valid?

    # Locked, so the same form sent twice skips the dates the first one added.
    # Found and checked again there, as the grant can have been forfeited, moved
    # to another account or deleted meanwhile.
    EquityGrant.transaction do
      @grant = account.equity_grants.lock.find_by(id: equity_grant_id)
      next false unless valid?

      taken = grant.vests.where(vest_date: dates).pluck(:vest_date)
      (dates - taken).each { |date| grant.vests.create!(vest_date: date, units: units) }
      @skipped = taken.size
      @added = dates.size - taken.size
      true
    end
  end

  private
    # Vests after that date never count, so they would be added without showing.
    def ends_before_forfeiture
      return if errors.any? || grant.forfeited_on.nil? || dates.last <= grant.forfeited_on

      errors.add(:base, I18n.t("equity_vests.create.after_forfeiture", date: I18n.l(grant.forfeited_on, format: :long)))
    end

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
