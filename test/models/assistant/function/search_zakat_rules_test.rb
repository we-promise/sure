require "test_helper"

class Assistant::Function::SearchZakatRulesTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @fn = Assistant::Function::SearchZakatRules.new(@user)
  end

  test "is registered for the assistant" do
    assert_includes Assistant.function_classes(@user), Assistant::Function::SearchZakatRules
  end

  test "returns the matching rule with its sources" do
    payload = @fn.call({ "query" => "is there zakat on jewelry I wear" })

    assert payload[:matched]
    rule = payload[:rules].first
    assert_equal "R10", rule[:id]
    assert rule[:sources].any? { |source| source[:url].present? }
  end

  test "says when nothing matches" do
    payload = @fn.call({ "query" => "weather tomorrow" })

    assert_not payload[:matched]
    assert_empty payload[:rules]
    assert payload[:fatwa_bodies].all? { |body| body[:url].start_with?("https://") }
  end
end
