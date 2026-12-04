require "test_helper"

class Zakah::FigureTest < ActiveSupport::TestCase
  test "a known zero is complete" do
    figure = Zakah::Figure.known(usd(0))

    assert figure.complete?
    assert_empty figure.gaps
    assert_equal usd(0), figure.amount
  end

  test "a known amount needs a value" do
    assert_raises(ArgumentError) { Zakah::Figure.known(nil) }
  end

  test "an incomplete figure needs a reason" do
    assert_raises(ArgumentError) { Zakah::Figure.incomplete([]) }
  end

  test "nested gap arrays are flattened" do
    a = Zakah::Gap.new(reason: :not_built)
    b = Zakah::Gap.new(reason: :missing_amount)
    c = Zakah::Gap.new(reason: :missing_fx_rate)

    figure = Zakah::Figure.incomplete([ [ a ], [ b, [ c ] ] ])

    assert_equal [ a, b, c ], figure.gaps
    assert_not figure.complete?
  end

  private
    def usd(amount) = Money.new(amount, "USD")
end
