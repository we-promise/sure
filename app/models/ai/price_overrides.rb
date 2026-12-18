# The model prices this process has given RubyLLM (Configuration#price), from ai_models rows.
#
# RubyLLM keeps a price once it's set, so a price an admin clears can't simply be taken away.
# A cleared rate goes back to the registry's own where RubyLLM lists one; where it doesn't (a
# local model), the model's calls record no cost (N/A) until the process restarts, rather than the
# old price or a false $0.
module Ai::PriceOverrides
  LOCK = Mutex.new

  module_function

  # wanted: { [provider, model_name] => { input: 2.0, ... } }, every price the configuration sets.
  def apply(wanted)
    LOCK.synchronize do
      unknown = Set.new
      (given.keys | wanted.keys).each do |key|
        provider, name = key
        rates = wanted.fetch(key, {})
        given.fetch(key, {}).except(*rates.keys).each_key do |kind|
          registry = Ai::RubyLlmInternals.registry_price(name, provider:, kind:)
          registry.nil? ? unknown << key : rates = rates.merge(kind => registry)
        end
        next if rates.empty? || given[key]&.slice(*rates.keys) == rates

        RubyLLM.config.price(name, provider:, **rates)
        given[key] = given.fetch(key, {}).merge(rates)
      end
      @unknown = unknown.freeze
    end
  end

  # Whether a price was cleared that RubyLLM can neither drop nor take from its registry.
  def unknown?(provider, model_name) = (@unknown || Set.new).include?([ provider&.to_sym, model_name.to_s ])

  def given = @given ||= {}

  # Tests only: forget what was given (RubyLLM keeps it).
  def reset! = LOCK.synchronize { @given = {}; @unknown = nil }
end
