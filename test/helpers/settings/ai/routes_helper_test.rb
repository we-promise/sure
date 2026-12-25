require "test_helper"

class Settings::Ai::RoutesHelperTest < ActionView::TestCase
  test "moving an entry swaps it with its neighbour, and past either end leaves the list alone" do
    assert_equal %w[b a c], Settings::Ai::RoutesHelper.moved(%w[a b c], 1, -1)
    assert_equal %w[a c b], Settings::Ai::RoutesHelper.moved(%w[a b c], 1, 1)
    assert_equal %w[a b c], Settings::Ai::RoutesHelper.moved(%w[a b c], 0, -1)
    assert_equal %w[a b c], Settings::Ai::RoutesHelper.moved(%w[a b c], 2, 1)
  end
end
