require "test_helper"

class Ai::Schema::DialectTest < ActiveSupport::TestCase
  SCHEMA = {
    type: "object",
    properties: {
      merchant: { type: %w[object null], properties: { name: { type: "string" } } },
      confidence: { type: "integer", minimum: 0, maximum: 100 },
      amount: { type: "number", minimum: 0 }
    }
  }.freeze

  test "cohere drops nullable objects and integer bounds, and nothing else" do
    cohere = Ai::Schema::Dialect.apply(SCHEMA, :cohere)

    assert_equal "object", cohere.dig(:properties, :merchant, :type)
    assert_equal({ type: "integer" }, cohere.dig(:properties, :confidence))
    assert_equal({ type: "number", minimum: 0 }, cohere.dig(:properties, :amount))
  end

  test "no dialect sends the schema as it is" do
    assert_same SCHEMA, Ai::Schema::Dialect.apply(SCHEMA, nil)
  end
end
