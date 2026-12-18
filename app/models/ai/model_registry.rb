# Keeps RubyLLM's model registry in ruby_llm_models current with the installed gem.
#
# acts_as_chat makes RubyLLM read its registry from that table, which the first chat turn fills
# from the gem. Without this a RubyLLM upgrade would bring no new models, capabilities or prices.
# RubyLLM's own refresh (ruby_llm:load_models) won't do: it marks the rows of models the gem doesn't
# list as unlisted, or deletes them, which covers every local model a chat uses. This only
# upserts the gem's models and never touches another row.
#
# Costs use the registry's prices with each ai_models row's prices in their place
# (Ai::Config#apply_prices).
module Ai::ModelRegistry
  module_function

  def refresh!
    return if Setting.ruby_llm_registry_version == RubyLLM::VERSION

    store = registry_store
    bundled = RubyLLM::Models.new([]).load_from_json(RubyLLM::Models.bundled_registry_file).all
    rows = bundled.map { store.from_llm(_1).attributes.except("id", "created_at", "updated_at") }
    now = Time.current
    store.upsert_all(rows.map { _1.merge("created_at" => now, "updated_at" => now) }, unique_by: %i[provider model_id],
                     update_only: rows.first&.keys&.excluding("provider", "model_id")) if rows.any?
    RubyLLM.models.load_from_store
    Setting.ruby_llm_registry_version = RubyLLM::VERSION
  end

  # The table acts_as_chat keeps the registry in, set when Chat loads.
  def registry_store
    Chat.name
    RubyLLM.config.model_registry_store
  end
end
