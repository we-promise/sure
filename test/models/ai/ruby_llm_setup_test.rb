require "test_helper"
require "ruby_llm/test_helper"

# RubyLLM is set up as config/initializers/ruby_llm.rb describes.
class Ai::RubyLlmSetupTest < ActiveSupport::TestCase
  include RubyLLM::TestHelper

  test "one-off calls write no row to RubyLLM's usage ledger" do
    assert_nil RubyLLM::Accounting::Usage.ledger

    stub_replies "{}"
    context = RubyLLM.context { |config| config.openai_api_key = "test" }
    context.chat(model: "gpt-4.1", provider: :openai, assume_model_exists: true).ask("Categorize")

    assert_equal 0, RubyLLM::ActiveRecord::Usage.count
  end

  test "no global keys or endpoints: every call goes through a per-endpoint context" do
    assert_nil RubyLLM.config.openai_api_key
    assert_nil RubyLLM.config.anthropic_api_key
    assert_equal Rails.logger, RubyLLM.config.logger
  end

  test "RubyLLM publishes its events through ActiveSupport::Notifications" do
    assert_equal ActiveSupport::Notifications, RubyLLM.config.instrumenter
  end
end
