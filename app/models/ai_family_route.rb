# A family's own list of models for one feature, in place of the instance route. "Off" is a choice
# of its own: the feature has no models for this family. A route is never saved empty; with no
# entries and not off, it is deleted and the feature goes back to the instance route.
class AiFamilyRoute < ApplicationRecord
  belongs_to :family
  has_many :entries, -> { order(:position) }, class_name: "AiFamilyRouteEntry", dependent: :destroy, inverse_of: :ai_family_route

  validates :feature, inclusion: { in: ->(_) { customisable_features } }, uniqueness: { scope: :family_id }

  # The features the routes pages list, and those saved with them. Embedding and the shadow routes
  # stay on the instance route: moving a family's indexed copies needs a confirmation of its own.
  def self.customisable_features = Ai::Routes::PAGE_FEATURES.map(&:to_s) + Ai::Routes::PAGE_FEATURES.flat_map { Ai::Routes.saved_with(_1) }.map(&:to_s)

  # Deletes routes a deletion left with no entries, so their features go back to the instance route.
  def self.prune_empty! = where(off: false).where.missing(:entries).delete_all
end
