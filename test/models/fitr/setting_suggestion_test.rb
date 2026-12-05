require "test_helper"

class Fitr::SettingSuggestionTest < ActiveSupport::TestCase
  test "suggests the family's country and currency" do
    suggestion = Fitr::SettingSuggestion.new(Family.new(country: "ps", currency: "ILS"))

    assert_equal "PS", suggestion.region
    assert_equal "ILS", suggestion.currency
  end

  test "suggests nothing it can't save" do
    suggestion = Fitr::SettingSuggestion.new(Family.new(country: "XX", currency: "???"))

    assert_nil suggestion.region
    assert_nil suggestion.currency
    assert_nil Fitr::SettingSuggestion.new(nil).region
  end
end
