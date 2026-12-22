# Sure's uses of RubyLLM API that isn't public (`:nodoc:`) live here, or are listed here, so an
# upgrade has one place to check: test/models/ai/ruby_llm_internals_test.rb fails if one moves.
# Each is here because RubyLLM has no public way to do it.
#
# Listed rather than wrapped:
# - test/test_helper.rb loads the model registry into each test worker's database with
#   `RubyLLM.config.model_registry_store.write`, as `bin/rails ruby_llm:load_models` does.
# - Not RubyLLM's, but kept with the same care: Ai::Transport::Cutoff::Watched reads
#   Net::HTTP's private `@socket` (test/models/ai/gate_interrupt_test.rb).
module Ai::RubyLlmInternals
  module_function

  # One-off calls (generations, embeddings) write no row to RubyLLM's usage ledger: Sure's usage
  # is `llm_usages`. The persisted chat still writes its own rows, which it reads to know which
  # endpoint wrote each message (crmne/ruby_llm#1071 declines a supported switch).
  def turn_off_usage_ledger
    RubyLLM::Accounting::Usage.ledger = nil
  end

  # Queues a message for the turn that holds the chat, which takes it at its next step. RubyLLM's
  # public ask_later would also load the chat on its last endpoint, which only a worker has set up.
  def queue_message(chat, content)
    RubyLLM::ActiveRecord::ChatQueue.new(chat).push(content:, attachments: nil, steer: true, sender: nil)
  end

  # A RubyLLM::Model with the registry's prices for `model_name` under `provider`, and `prices`
  # (Ai::Config::Model::PRICE_KINDS) in their place. RubyLLM's public way to set a price,
  # Configuration#price, is one global table by provider and name, so it can't tell two endpoints or
  # two families apart.
  #
  # Without a cache rate cached tokens bill at the input rate: RubyLLM would otherwise call the
  # whole request's cost unknown, and spending limits wouldn't count it.
  def priced_model(model_name, provider:, prices: {})
    data = registry_data(model_name, provider)
    pricing = RubyLLM::Model::Pricing
    model = RubyLLM::Model.new(prices.any? ? data.merge(pricing: pricing.overridden(data[:pricing], prices)) : data)
    input = model.price(:input) or return model

    missing = %i[cache_read cache_write].reject { model.price(_1) }
    missing.empty? ? model : RubyLLM::Model.new(model.to_h.merge(pricing: pricing.overridden(model.to_h[:pricing], missing.index_with(input))))
  end

  def registry_data(model_name, provider)
    raise RubyLLM::ModelNotFoundError, model_name if provider.nil?

    RubyLLM.models.find(model_name, provider:).to_h
  rescue RubyLLM::ModelNotFoundError
    { id: model_name, name: model_name, provider: provider.to_s, pricing: {} }
  end
  private_class_method :registry_data

  # Has a chat provider class send each request's messages through `filter` (given the messages
  # and the provider's slug). Provider#complete is the one place a turn's every request passes,
  # after RubyLLM re-reads the chat as it claims it and as queued messages join.
  def filter_sent_messages(provider_class, &filter)
    provider_class.prepend(Module.new do
      define_method(:complete) { |messages, **options, &block| super(filter.call(messages, slug), **options, &block) }
    end)
  end

  # Forgets a thinking setting made on `chat`: with_thinking refuses nil, and false asks the provider
  # to turn thinking off, so a chat moving to a model with no setting has no public way back.
  def clear_thinking(chat)
    chat.instance_variable_set(:@thinking, nil)
  end
end
