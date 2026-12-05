# One user's Zakat al-Fitr for one Hijri year, paid in food or in cash, never
# both. The season keeps its own copy of the rate and of its people, and
# calculations read only that copy, so later edits to people, rates, region
# or currency change future seasons only.
class FitrSeason < ApplicationRecord
  include Fitr::Validations

  RATE_COPY = %w[region food_type quantity_per_person unit cash_per_person currency source_url reference_on].freeze

  belongs_to :user
  belongs_to :rate, class_name: "FitrRate", foreign_key: :fitr_rate_id, inverse_of: :seasons, optional: true
  has_many :season_people, class_name: "FitrSeasonPerson", inverse_of: :season, dependent: :destroy
  has_many :payments, class_name: "FitrPayment", inverse_of: :season, dependent: :destroy

  enum :state, { draft: "draft", open: "open" }, prefix: true, validate: true
  enum :giving_method, { food: "food", cash: "cash" }, validate: { allow_nil: true }
  enum :origin, { verified: "verified", user_provided: "user_provided" }, validate: { allow_nil: true }

  validates :hijri_year, numericality: { only_integer: true, greater_than: 0 }, uniqueness: { scope: :user_id }
  validates_fitr_region :region, allow_nil: true
  validates_fitr_currency :currency, allow_nil: true
  validates :unit, inclusion: { in: Fitr::Units::ALL }, allow_nil: true
  validates_fitr_positive :quantity_per_person, :cash_per_person
  validates :unverified_confirmed_at, presence: true, if: :user_provided?
  validates :reference_key, presence: true, if: :verified?
  validate :open_season_has_rate
  validate :rate_matches_season, if: -> { rate && (will_save_change_to_fitr_rate_id? || will_save_change_to_hijri_year?) }
  validate :reference_matches_season, if: :reference_check_needed?

  # A new season with copies of the chosen people, who must be the user's
  # active people. Returns the season, saved or carrying errors.
  def self.start(user:, hijri_year:, person_ids:, eid_expected_on:)
    season = new(user: user, hijri_year: hijri_year, eid_expected_on: eid_expected_on)
    ids = Array(person_ids).compact_blank.uniq
    people = user.fitr_people.active.where(id: ids).order(:name).to_a
    if people.size != ids.size
      season.errors.add(:base, :unavailable_people)
      return season
    end

    people.each { |person| season.add_person(person) }
    season.save
    season
  end

  # Copies a user-provided rate onto the season. confirmed_at records the
  # user's explicit confirmation that the value is not verified by Islamweb.
  def copy_user_rate(rate, giving_method:, confirmed_at:)
    assign_attributes(rate.attributes.slice(*RATE_COPY))
    assign_attributes(rate: rate, giving_method: giving_method, origin: "user_provided", reference_key: nil,
                      unverified_confirmed_at: confirmed_at)
  end

  # Copies a verified Islamweb reference onto the season.
  def copy_reference(entry, giving_method:)
    assign_attributes(RATE_COPY.index_with { |name| entry.public_send(name) })
    assign_attributes(rate: nil, giving_method: giving_method, origin: "verified", reference_key: entry.key,
                      unverified_confirmed_at: nil)
  end

  # Joins a person to the season with a copy of their name and relationship.
  def add_person(person)
    season_people.build(person: person, name: person.name, relationship: person.relationship)
  end

  # A complete rate copy for the season's method.
  def rate_applied?
    return false if giving_method.nil? || origin.nil? || region.nil?

    food? ? !quantity_per_person.nil? && !unit.nil? : !cash_per_person.nil? && !currency.nil?
  end

  # The amount per person in the season's unit or currency.
  def per_person = food? ? quantity_per_person : cash_per_person

  # Why the season's rate copy can't be paid with this method, or nil when it
  # can: food needs a quantity and unit; cash needs an amount and currency
  # and, for a verified reference, that reference's permission.
  def giving_method_unavailable_reason(method)
    case method.to_s
    when "food"
      :no_food_quantity if quantity_per_person.nil? || unit.nil?
    when "cash"
      if cash_per_person.nil? || currency.nil?
        :no_cash_amount
      elsif verified? && reference&.cash_permitted != true
        :cash_not_permitted
      end
    else
      :unknown_method
    end
  end

  def giving_method_available?(method) = giving_method_unavailable_reason(method).nil?

  def reference = Fitr::References.find(reference_key)

  private
    def reference_check_needed?
      verified? && reference_key.present? &&
        (will_save_change_to_reference_key? || will_save_change_to_hijri_year? || will_save_change_to_giving_method?)
    end

    def open_season_has_rate
      errors.add(:base, :incomplete_rate) if state_open? && !rate_applied?
    end

    def rate_matches_season
      errors.add(:rate, :other_user) if rate.user_id != user_id
      errors.add(:rate, :other_year) if rate.hijri_year != hijri_year
      errors.add(:rate, :other_region) if region && rate.region != region
    end

    def reference_matches_season
      entry = reference
      return errors.add(:reference_key, :unknown) if entry.nil?

      errors.add(:reference_key, :other_year) if entry.hijri_year != hijri_year
      errors.add(:reference_key, :other_region) if region && entry.region != region
      errors.add(:giving_method, :cash_not_permitted) if cash? && !entry.cash_permitted
    end
end
