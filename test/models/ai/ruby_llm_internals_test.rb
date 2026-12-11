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
end
