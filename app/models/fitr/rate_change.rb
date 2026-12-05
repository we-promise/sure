# Applying a rate to a season, or replacing the one it has: what would change,
# and the change itself in one transaction. The rate must be for the user's
# region and the season's Hijri year, with no exceptions. A user-provided
# value is applied only once the user confirms it is not verified by Islamweb.
# The season keeps a copy, so later edits to the rate leave it unchanged.
class Fitr::RateChange
  include ActiveModel::Validations

  # One side of a change, as the season would calculate it.
  Terms = Data.define(:giving_method, :origin, :food_type, :per_person, :unit, :currency, :source_url,
                      :reference_on, :required) do
    # rate is a season, a FitrRate or a Fitr::References::Entry.
    def self.for(rate, giving_method:, origin:, people:)
      food = giving_method == "food"
      per_person = food ? rate.quantity_per_person : rate.cash_per_person
      new(
        giving_method: giving_method,
        origin: origin,
        food_type: rate.food_type,
        per_person: per_person,
        unit: (rate.unit if food),
        currency: (rate.currency unless food),
        source_url: rate.source_url,
        reference_on: rate.reference_on,
        required: Fitr::Calculator.required_for(per_person, people)
      )
    end
  end

  attr_reader :season, :source, :giving_method, :region

  validate :source_offered
  validate :method_available
  validate :payments_still_match
  validate :unverified_confirmed, on: :apply

  # Verified Islamweb references for the user's region and the season's year.
  def self.offered_references(season, region:)
    return [] if region.nil?

    Fitr::References.default.for(region: region, hijri_year: season.hijri_year)
  end

  # The user's own rates for their region and the season's year; another
  # region's or year's rates are never offered.
  def self.offered_rates(season, region:)
    return FitrRate.none if region.nil?

    season.user.fitr_rates.for_season(region: region, hijri_year: season.hijri_year).order(:created_at)
  end

  # The methods a source can be applied with: food when it has a quantity;
  # cash when it has an amount and, for a verified reference, permits cash.
  def self.methods_for(source)
    methods = []
    methods << "food" if source.food?
    methods << "cash" if source.cash? && (source.is_a?(FitrRate) || source.cash_permitted == true)
    methods
  end

  # source is a FitrRate or a Fitr::References::Entry; region is the user's.
  def initialize(season, source:, giving_method:, region:, unverified_confirmed: false)
    @season = season
    @source = source
    @giving_method = giving_method.to_s
    @region = region
    @unverified_confirmed = unverified_confirmed
  end

  def user_provided? = source.is_a?(FitrRate)

  # The season already has a rate, so this replaces it.
  def replacing? = season.rate_applied?

  def before
    return unless replacing?

    terms(season.giving_method, season.origin, season)
  end

  def after = terms(giving_method, user_provided? ? "user_provided" : "verified", source)

  def changed? = before != after

  # Checks and saves under a lock on the season, so a payment added meanwhile
  # can't slip in between the check and the change.
  def apply
    FitrSeason.transaction do
      season.lock! if season.persisted?
      raise ActiveRecord::Rollback unless valid?(:apply)

      now = Time.current
      replacing = replacing?
      if user_provided?
        season.copy_user_rate(source, giving_method: giving_method, confirmed_at: now)
      else
        season.copy_reference(source, giving_method: giving_method)
      end
      season.state = "open"
      season.rate_changed_at = now if replacing
      next if season.save

      season.errors.full_messages.each { |message| errors.add(:base, message) }
      raise ActiveRecord::Rollback
    end
    errors.none?
  end

  private
    def terms(method, origin, rate)
      Terms.for(rate, giving_method: method, origin: origin, people: season.season_people.size)
    end

    def source_offered
      return errors.add(:base, :region_missing) if region.nil?

      errors.add(:base, :other_region) if source.region != region
      errors.add(:base, :other_year) if source.hijri_year != season.hijri_year
    end

    def method_available
      case giving_method
      when "food", "cash"
        errors.add(:giving_method, :"#{giving_method}_unavailable") unless self.class.methods_for(source).include?(giving_method)
      else
        errors.add(:giving_method, :inclusion)
      end
    end

    # Payments already made must still match the season's method and currency.
    def payments_still_match
      return unless season.persisted? && season.payments.exists?

      same = giving_method == season.giving_method && (giving_method == "food" || source.currency == season.currency)
      errors.add(:base, :payments_mismatch) unless same
    end

    def unverified_confirmed
      errors.add(:base, :unverified_not_confirmed) if user_provided? && !@unverified_confirmed
    end
end
