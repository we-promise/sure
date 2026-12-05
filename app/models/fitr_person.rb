# Someone the user gives Zakat al-Fitr for. Inactive people can't join new
# seasons but stay in past ones; seasons keep their own copy of the name and
# relationship, so editing or deleting a person leaves history unchanged.
class FitrPerson < ApplicationRecord
  RELATIONSHIPS = %w[self spouse child dependent other].freeze

  belongs_to :user
  has_many :season_people, class_name: "FitrSeasonPerson", inverse_of: :person, dependent: :nullify

  enum :relationship, RELATIONSHIPS.index_with(&:itself), prefix: true, validate: true

  normalizes :name, with: ->(name) { name.strip }

  validates :name, presence: true

  scope :active, -> { where(active: true) }
end
