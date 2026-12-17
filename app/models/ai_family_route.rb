# A family's own list of models for one feature, in place of the instance route. "Off" is a choice
# of its own: the feature has no models for this family. A route is never left empty and on: emptied
# by the family it is deleted, and the feature goes back to the instance route; emptied by a super
# admin it is turned off.
class AiFamilyRoute < ApplicationRecord
  belongs_to :family
  has_many :entries, -> { order(:position) }, class_name: "AiFamilyRouteEntry", dependent: :destroy, inverse_of: :ai_family_route

  validates :feature, inclusion: { in: ->(_) { customisable_features } }, uniqueness: { scope: :family_id }

  # The features the routes pages list, and those saved with them. Embedding and the shadow routes
  # stay on the instance route: moving a family's indexed copies needs a confirmation of its own.
  def self.customisable_features = Ai::Routes::PAGE_FEATURES.map(&:to_s) + Ai::Routes::PAGE_FEATURES.flat_map { Ai::Routes.saved_with(_1) }.map(&:to_s)

  scope :left_empty, -> { where(off: false).where.missing(:entries) }

  # After a family removes its own key or model: the features go back to the instance route.
  def self.prune_empty! = left_empty.delete_all

  # After a super admin removes an endpoint or model (Ai::FamilyData).
  def self.turn_off_empty! = where(id: left_empty.select(:id)).update_all(off: true, updated_at: Time.current)
end
