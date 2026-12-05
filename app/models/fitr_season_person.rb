# A person in a season, with their name and relationship copied when they
# joined. Deleting the person nullifies the link; the copy stays.
class FitrSeasonPerson < ApplicationRecord
  belongs_to :season, class_name: "FitrSeason", foreign_key: :fitr_season_id, inverse_of: :season_people
  belongs_to :person, class_name: "FitrPerson", foreign_key: :fitr_person_id, inverse_of: :season_people, optional: true

  enum :relationship, FitrPerson::RELATIONSHIPS.index_with(&:itself), prefix: true, validate: true

  normalizes :name, with: ->(name) { name.strip }

  validates :name, presence: true
  validates :fitr_person_id, uniqueness: { scope: :fitr_season_id }, allow_nil: true
  validate :person_belongs_to_season_user, if: :person
  validate :person_active, on: :create, if: :person

  private
    def person_belongs_to_season_user
      errors.add(:person, :other_user) if season && person.user_id != season.user_id
    end

    def person_active
      errors.add(:person, :inactive) unless person.active?
    end
end
