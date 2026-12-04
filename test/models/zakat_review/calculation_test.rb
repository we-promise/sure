require "test_helper"

class ZakatReview::CalculationTest < ActiveSupport::TestCase
  test "includes equality at nisab and assesses the whole mature amount" do
    assert_equal 0, calculate(cash: [ "8499.99", "8499.99" ]).total
    assert_equal BigDecimal("212.50"), calculate(cash: [ 8500, 8500 ]).total
    assert_equal BigDecimal("225"), calculate(cash: [ 9000, 9000 ]).total
  end

  test "combines cash, saved rent, fine gold and trade capital once" do
    result = calculate(cash: [ 4000, 3500 ], rent: [ 1500, 500 ], gold: [ 2000, 2000 ], trade: [ 1000, 1000 ])
    assert_equal BigDecimal("175"), result.total
    assert_equal BigDecimal("12.5"), result.due.fetch("rent")
    assert_equal 0, result.due.fetch("rental")
  end

  test "tests silver by weight independently and taxes only its mature portion" do
    assert_equal 0, calculate(silver_weight: 599.99, silver: [ 1200, 900 ]).total
    assert_equal BigDecimal("22.5"), calculate(silver_weight: 600, silver: [ 1200, 900 ]).total
  end

  test "new funds without a completed lunar year contribute no annual charge" do
    assert_equal 0, calculate(cash: [ 10000, 0 ]).total
  end

  private
    def calculate(silver_weight: 0, **balances)
      values = ZakatReview::Calculation::SECTIONS.to_h do |key|
        [ key, balances.fetch(key.to_sym, [ 0, 0 ]).map { |value| BigDecimal(value.to_s) } ]
      end
      ZakatReview::Calculation.new(values: values, gold_price: 100, silver_weight: silver_weight)
    end
end
