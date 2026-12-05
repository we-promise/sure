require "test_helper"

class Zakat::DateInputTest < ActiveSupport::TestCase
  test "rejects a solar-year anniversary and partial or future quotes" do
    date = Date.current
    profile = Zakat::Profile.create!(user: users(:empty))
    input = profile.date_inputs.new(as_of: date, currency: "USD", hawl_start_on: date - 365,
      lunar_anniversary_on: date, silver_price_per_gram: "1.25", silver_quote_on: date + 1,
      silver_quote_currency: "USD", inventory_complete: "not confirmed")

    assert_predicate input, :invalid?
    %i[lunar_anniversary_on silver_quote_on silver_quote_source inventory_complete].each do |attribute|
      assert_includes input.errors.attribute_names, attribute
    end
  end
end
