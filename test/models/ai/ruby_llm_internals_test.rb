require "test_helper"
require "ruby_llm/test_helper"

# Each private RubyLLM seam Ai::RubyLlmInternals holds still does what Sure relies on.
class Ai::RubyLlmInternalsTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper

  test "one-off calls write no row to RubyLLM's usage ledger" do
    assert_nil RubyLLM::Accounting::Usage.ledger

    stub_replies "{}"
    context = RubyLLM.context { |config| config.openai_api_key = "test" }
    context.chat(model: "gpt-4.1", provider: :openai, assume_model_exists: true).ask("Categorize")

    assert_equal 0, RubyLLM::ActiveRecord::Usage.count
  end

  test "a message queued for a running turn waits in the chat's queue, to join that turn" do
    chat = chats(:one)

    queued = Ai::RubyLlmInternals.queue_message(chat, "And my debts?")

    assert_equal [ [ queued.id, "And my debts?", true ] ], chat.ruby_llm_queued_messages.pluck(:id, :content, :steer)
  end

  test "a priced model takes the given prices, keeps the registry's other rates, and leaves RubyLLM's own model alone" do
    listed = RubyLLM.models.find("gpt-5.4", provider: :openai)
    long_prompt = RubyLLM::Tokens.new(input: 900_000, output: 0)

    assert_equal listed.cost_for(long_prompt).total, Ai::RubyLlmInternals.priced_model("gpt-5.4", provider: :openai).cost_for(long_prompt).total,
                 "the long-context tier"
    priced = Ai::RubyLlmInternals.priced_model("gpt-5.4", provider: :openai, prices: { output: 99.0 })
    assert_equal [ listed.price(:input), 99.0 ], [ priced.price(:input), priced.price(:output) ]
    assert_not_equal 99.0, RubyLLM.models.find("gpt-5.4", provider: :openai).price(:output)
    assert_nil Ai::RubyLlmInternals.priced_model("sure-no-such-model", provider: :openai).price(:input)
    assert_empty RubyLLM.config.prices
  end

  test "a chat provider's message filter changes what each request sends" do
    sent = []
    provider_class = Class.new(RubyLLM::Provider.providers.fetch(:openai)) do
      protocol :chat_completions, RubyLLM::Protocols::ChatCompletions
      define_method(:complete) { |messages, **options, &block| sent << messages.map(&:content); super(messages, **options, &block) }
    end
    RubyLLM::Provider.register(:sure_internals_test, provider_class)
    slugs = []
    Ai::RubyLlmInternals.filter_sent_messages(provider_class) do |messages, slug|
      slugs << slug
      messages.reject { _1.content.to_s.start_with?("Secret") }
    end
    stub_replies "Hello.", "Hi again."
    context = RubyLLM.context { |config| config.openai_api_key = "test" }
    llm = context.chat(model: "gpt-4.1", provider: :sure_internals_test, assume_model_exists: true)
    llm.add_message(role: :user, content: "Secret note")

    llm.ask("Hi")
    llm.ask("Again")

    assert_equal [ [ "Hi" ], [ "Hi", "Hello.", "Again" ] ], sent
    assert_equal %w[sure_internals_test sure_internals_test], slugs
  ensure
    RubyLLM::Provider.providers.delete(:sure_internals_test)
  end

  test "a persisted chat's run looks for a cancel at a set interval" do
    assert_kind_of Numeric, Ai::RubyLlmInternals.cancellation_poll_interval
    assert_operator Ai::RubyLlmInternals.cancellation_poll_interval, :>, 0
  end
end
