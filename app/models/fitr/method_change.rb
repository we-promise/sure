# Switching a season between food and cash on its own rate copy: what would
# change, and the change itself. The values come from the season's copy, not
# from the rate it came from, so a later edit to that rate doesn't slip in.
# A season with payments keeps its method. A user-provided copy is applied
# with the other method only once the user confirms again that it is not
# verified by Islamweb.
class Fitr::MethodChange
  include ActiveModel::Validations

  attr_reader :season, :giving_method

  validate :rate_applied
  validate :method_available, if: -> { errors.none? }
  validate :no_payments, if: -> { errors.none? }
  validate :unverified_confirmed, on: :apply

  def initialize(season, giving_method:, unverified_confirmed: false)
    @season = season
    @giving_method = giving_method.to_s
    @unverified_confirmed = unverified_confirmed
  end

  # The other method, the one a switch would move to.
  def self.other_method(season) = season.food? ? "cash" : "food"

  def user_provided? = season.user_provided?

  # A switch always replaces the season's current terms.
  def replacing? = true

  def before = terms(season.giving_method)
  def after = terms(giving_method)

  def changed? = before != after

  # Checks and saves under a lock on the season, so a payment added meanwhile
  # can't slip in between the check and the switch.
  def apply
    FitrSeason.transaction do
      season.lock!
      raise ActiveRecord::Rollback unless valid?(:apply)

      now = Time.current
      season.giving_method = giving_method
      season.unverified_confirmed_at = now if user_provided?
      season.rate_changed_at = now
      next if season.save

      season.errors.full_messages.each { |message| errors.add(:base, message) }
      season.restore_attributes(%i[giving_method unverified_confirmed_at rate_changed_at])
      raise ActiveRecord::Rollback
    end
    errors.none?
  end

  private
    def terms(method)
      Fitr::RateChange::Terms.for(season, giving_method: method, origin: season.origin, people: season.season_people.size)
    end

    def rate_applied
      errors.add(:base, :no_rate) unless season.rate_applied?
    end

    def method_available
      return errors.add(:base, :unchanged) if giving_method == season.giving_method

      reason = season.giving_method_unavailable_reason(giving_method)
      errors.add(:base, reason) if reason
    end

    def no_payments
      errors.add(:base, :payments_exist) if season.payments.exists?
    end

    def unverified_confirmed
      errors.add(:base, :unverified_not_confirmed) if user_provided? && !@unverified_confirmed
    end
end
