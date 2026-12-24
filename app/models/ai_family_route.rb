# A family's own choice of models for one feature, in place of the server's: a list, or chat's models
# (`follows_chat`, which keeps the list for later). A list that loses its last model is turned off, so
# the feature stops: the server's models may send the family's data somewhere it didn't choose.
class AiFamilyRoute < ApplicationRecord
  belongs_to :family
  has_many :entries, -> { order(:position) }, class_name: "AiFamilyRouteEntry", dependent: :destroy, inverse_of: :ai_family_route

  validates :feature, inclusion: { in: ->(_) { customisable_features } }, uniqueness: { scope: :family_id }

  # The features the settings pages list, and those saved with them. Embedding and the shadow routes
  # stay on the server's: moving a family's indexed copies needs a confirmation of its own.
  def self.customisable_features = Ai::Routes::PAGE_FEATURES.map(&:to_s) + Ai::Routes::PAGE_FEATURES.flat_map { Ai::Routes.saved_with(_1) }.map(&:to_s)

  scope :left_empty, -> { where(off: false, follows_chat: false).where.missing(:entries) }
  scope :with_models, -> { includes(entries: [ { ai_model: :ai_endpoint }, { ai_family_model: :ai_endpoint } ]) }

  # `family`'s routes for `feature` and the features saved with it.
  def self.saved_with(family, feature)
    features = Ai::ChatFollowers.group(feature.to_sym).map(&:to_s)
    family.ai_family_routes.where(feature: features)
  end

  # After a key, model or endpoint is removed, by the family or by a super admin (Ai::FamilyData).
  def self.turn_off_empty! = where(id: left_empty.select(:id)).update_all(off: true, updated_at: Time.current)

  # Saves `family`'s whole list for `feature`, and the features that share it, in order. `entries` are
  # { model:, reasoning_effort: }; a model already listed keeps its level when the key is left out.
  def self.replace_list!(family, feature, entries)
    transaction do
      Ai::ChatFollowers.group(feature.to_sym).each do |member|
        route = family.ai_family_routes.find_or_initialize_by(feature: member.to_s)
        efforts = route.entries.to_h { [ _1.model, _1.reasoning_effort ] }
        route.entries.destroy_all
        route.update!(off: entries.empty?, follows_chat: false)
        entries.each_with_index do |entry, position|
          route.entries.create!(position:, model: entry.fetch(:model), reasoning_effort: entry.fetch(:reasoning_effort) { efforts[entry.fetch(:model)] })
        end
      end
    end
  end

  # Whether `feature` uses the family's chat models from now on.
  def self.follow_chat!(family, feature)
    transaction do
      Ai::ChatFollowers.group(feature.to_sym).each do |member|
        family.ai_family_routes.find_or_initialize_by(feature: member.to_s).update!(follows_chat: true, off: false)
      end
    end
  end

  # Starts the family's own list: the one it had, else the server's list for the feature. For a feature
  # that uses chat's models now, what chat's provider suggests for it, else chat's models.
  def self.start_list!(family, feature)
    kept = family.ai_family_routes.find_by(feature: feature.to_s)
    entries = kept.entries.map { { model: _1.model, reasoning_effort: _1.reasoning_effort } } if kept
    replace_list!(family, feature, entries.presence || starting_entries(family, feature, follows: kept ? kept.follows_chat? : Ai::Config.current.follows_chat?(feature)))
  end

  def self.starting_entries(family, feature, follows:)
    unless follows
      return AiRoute.in_order(feature).select { !_1.agent? && _1.ai_model.serves?(feature) }.map { { model: _1.ai_model, reasoning_effort: _1.reasoning_effort } }
    end

    own_chat = family.ai_family_routes.find_by(feature: "chat")
    chat = own_chat ? own_chat.entries.map(&:model) : Ai::ChatFollowers.chat_models
    suggested = chat.first.is_a?(AiModel) ? chat.first.ai_endpoint.suggested_models(feature.to_sym).select { _1.serves?(feature) } : []
    (suggested.presence || chat.select { _1.serves?(feature) }).map { { model: _1 } }
  end
  private_class_method :starting_entries
end
