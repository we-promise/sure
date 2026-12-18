# Sure's uses of RubyLLM API that isn't public (`:nodoc:`) live here, or are listed here, so an
# upgrade has one place to check: test/models/ai/ruby_llm_internals_test.rb fails if one moves.
# Each is here because RubyLLM has no public way to do it.
#
# Listed rather than wrapped:
# - test/test_helper.rb loads the model registry into each test worker's database with
#   `RubyLLM.config.model_registry_store.write`, as `bin/rails ruby_llm:load_models` does.
# - Not RubyLLM's, but kept with the same care: Ai::Gate::Watched reads Net::HTTP's private
#   `@socket` (test/models/ai/gate_interrupt_test.rb).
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

  # The registry's own price for a model (USD per million tokens of `kind`: input, output,
  # cache_read or cache_write), before Configuration#price replaced it; nil when it has none.
  # Configuration#price can't be undone, so Ai::PriceOverrides sets this back instead.
  def registry_price(model_name, provider:, kind:)
    column = { input: :input, output: :output, cache_read: :cache_read_input, cache_write: :cache_write_input }.fetch(kind)
    RubyLLM.models.find(model_name, provider:).registry_pricing.text_tokens.public_send(column)
  rescue RubyLLM::ModelNotFoundError
    nil
  end

  # Has a chat provider class send each request's messages through `filter` (given the messages
  # and the provider's slug). Provider#complete is the one place a turn's every request passes,
  # after RubyLLM re-reads the chat as it claims it and as queued messages join.
  def filter_sent_messages(provider_class, &filter)
    provider_class.prepend(Module.new do
      define_method(:complete) { |messages, **options, &block| super(filter.call(messages, slug), **options, &block) }
    end)
  end

  # How often a persisted chat's run looks for a cancel, in seconds: a Stop lands within it.
  def cancellation_poll_interval
    RubyLLM::ActiveRecord::ChatMethods::CANCELLATION_POLL_INTERVAL
  end
end
