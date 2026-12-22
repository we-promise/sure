# "Use chat's models": the features on the settings pages that run on chat's models, in chat's order
# and with chat's thinking, instead of a list of their own. A model that can't do the feature, and an
# agent, are left out.
#
# Setting.ai_own_model_features names the features that don't follow. Until a settings page saves it,
# it's worked out from the lists: a feature whose list isn't chat's has its own, an empty one
# included, so a configuration made before this choice, or by a file or the old ENV, runs what it
# lists. A feature's own list stays in ai_routes while it follows chat, so turning this off again
# brings it back.
module Ai::ChatFollowers
  FEATURES = (Ai::Routes::PAGE_FEATURES - %i[chat]).freeze

  module_function

  # The features that follow chat, given each feature's own list.
  def following(routes, own: Setting.stored(:ai_own_model_features))
    return FEATURES - own.map(&:to_sym) if own

    FEATURES.select do |feature|
      group(feature).all? { |member| same_list?(routes.fetch(member, []), chat_list(member, routes)) }
    end
  end

  # `routes` with each following feature's list replaced by chat's.
  def apply(routes, following)
    routes.merge(following.flat_map { group(_1) }.index_with { chat_list(_1, routes) }.compact_blank)
          .except(*following.flat_map { group(_1) }.select { chat_list(_1, routes).empty? })
  end

  # Whether `feature` uses chat's models from now on. Call it inside Ai::ConfigEdit.call.
  def set(feature, follows:)
    own = Array(Setting.stored(:ai_own_model_features)).map(&:to_s)
    Setting.ai_own_model_features = follows ? own - [ feature.to_s ] : own | [ feature.to_s ]
  end

  # Whether chat has a model now that can do `feature`, one that may follow it.
  def can_follow?(feature)
    leader = FEATURES.find { group(_1).include?(feature.to_sym) } or return false

    chat_models.any? { _1.serves?(leader) }
  end

  # Turning "Use chat's models" off starts `feature`'s own list: the one it had before, else what
  # chat's provider suggests for it, else chat's models.
  def start_own_list!(feature)
    chat = chat_models
    group(feature).each do |member|
      next if AiRoute.exists?(feature: member.to_s)

      models = chat.first&.ai_endpoint&.suggested_models(member).presence || chat.select { _1.serves?(member) }
      models.each_with_index { |model, position| AiRoute.new(feature: member, position:, ai_model: model).save!(context: :page) }
    end
    set(feature, follows: false)
  end

  def chat_models
    AiRoute.includes(ai_model: :ai_endpoint).where(feature: "chat").order(:position).map(&:ai_model).reject { _1.ai_endpoint.agent? }
  end

  # Fixes the choice the lists imply, before a page changes them.
  def record!
    return unless Setting.stored(:ai_own_model_features).nil?

    Setting.ai_own_model_features = (FEATURES - Ai::Config.from_tables.chat_followers).map(&:to_s)
  end

  # A feature with those that share its list (enhance_merchants with detect_merchants).
  def group(feature) = [ feature, *Ai::Routes.saved_with(feature) ]

  # Chat's models that can do `feature`. Chat's prompt and context window are chat's own.
  def chat_list(feature, routes)
    routes.fetch(:chat, []).reject(&:agent?).select { _1.model_capable?(Ai::Routes.needs_for(feature)) }
          .map { Ai::Route.new(feature:, model: _1.model, reasoning_effort: _1.reasoning_effort) }
  end

  # An entry's prompt counts only when it isn't the one the feature would pick for that model.
  def same_list?(list, chat)
    list.map { _1.prompt == Ai::Prompt.automatic(_1.feature, _1.endpoint) ? _1.with(prompt: nil) : _1 } == chat
  end
end
