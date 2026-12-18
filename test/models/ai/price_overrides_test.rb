require "test_helper"

# RubyLLM's prices are global and can't be unset: each test prices its own model id, and
# forgets what it gave.
class Ai::PriceOverridesTest < ActiveSupport::TestCase
  teardown { Ai::PriceOverrides.reset! }

  test "a cleared price goes back to the registry's for a model RubyLLM lists" do
    listed = Ai::RubyLlmInternals.registry_price("gpt-4.1", provider: :openai, kind: :input)
    assert listed, "RubyLLM lists gpt-4.1's input price"

    Ai::PriceOverrides.apply([ :openai, "gpt-4.1" ] => { input: 99.0 })
    assert_equal 99.0, RubyLLM.models.find("gpt-4.1", provider: :openai).price(:input)

    Ai::PriceOverrides.apply({})
    assert_equal listed, RubyLLM.models.find("gpt-4.1", provider: :openai).price(:input)
    assert_not Ai::PriceOverrides.unknown?(:openai, "gpt-4.1")
  end

  test "a cleared price on a model RubyLLM doesn't list leaves it unpriced until it's set again" do
    key = [ :openai, "sure-price-overrides-test" ]
    Ai::PriceOverrides.apply(key => { input: 1.0, output: 2.0 })
    assert_not Ai::PriceOverrides.unknown?(*key)

    Ai::PriceOverrides.apply(key => { output: 2.0 })
    assert Ai::PriceOverrides.unknown?(*key), "its input price can't be dropped or taken from the registry"
    Ai::PriceOverrides.apply(key => { output: 2.0 })
    assert Ai::PriceOverrides.unknown?(*key), "and stays unknown on the next rebuild"

    Ai::PriceOverrides.apply(key => { input: 3.0, output: 2.0 })
    assert_not Ai::PriceOverrides.unknown?(*key)
  end
end
