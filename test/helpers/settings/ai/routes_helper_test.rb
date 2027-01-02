require "test_helper"

class Settings::Ai::RoutesHelperTest < ActionView::TestCase
  include Settings::Ai::RoutesHelper

  test "Thinking offers every level RubyLLM lists for the model" do
    assert_equal %w[none low medium high xhigh max], thinking_levels("openai", "gpt-5.6")
  end

  test "Thinking has no Off for a model that can't turn it off" do
    assert_equal %w[minimal low medium high], thinking_levels("openai", "gpt-5")
  end

  test "Thinking offers Off and the usual levels for a model with only a toggle or a token budget" do
    assert_equal %w[none low medium high], thinking_levels("gemini", "gemini-2.5-flash")
  end

  test "Thinking offers Off and the usual levels for a model RubyLLM doesn't know" do
    assert_equal %w[none low medium high], thinking_levels("openai", "not-in-the-registry")
  end

  test "Thinking shows a saved level once, whether or not the model lists it" do
    assert_equal %w[minimal low medium high max], thinking_levels("openai", "gpt-5", current: "max")
    assert_equal %w[minimal low medium high], thinking_levels("openai", "gpt-5", current: "high")
  end

  test "moving an entry swaps it with its neighbour, and past either end leaves the list alone" do
    assert_equal %w[b a c], Settings::Ai::RoutesHelper.moved(%w[a b c], 1, -1)
    assert_equal %w[a c b], Settings::Ai::RoutesHelper.moved(%w[a b c], 1, 1)
    assert_equal %w[a b c], Settings::Ai::RoutesHelper.moved(%w[a b c], 0, -1)
    assert_equal %w[a b c], Settings::Ai::RoutesHelper.moved(%w[a b c], 2, 1)
  end

  private
    # The menu's values, after checking that the model's default comes first.
    def thinking_levels(preset, name, current: nil)
      endpoint = AiEndpoint.new(name: preset, protocol: "compatible", preset:)
      default, *levels = thinking_choices(AiModel.new(ai_endpoint: endpoint, name:), current)
      assert_equal [ "Model's default", "" ], default
      levels.map(&:last)
    end
end
