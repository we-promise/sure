require "test_helper"

class Zakah::NetWealthTest < ActiveSupport::TestCase
  setup do
    @subject = Zakah::NetWealth.new(users(:family_admin))
  end

  test "on is not built" do
    result = @subject.on(Date.current)

    assert_nil result.zakatable_total
    assert_nil result.eligible_debt
    assert_nil result.surplus_assets
    assert_nil result.earned_interest
    assert_nil result.interest_owed
    assert_empty result.lines
    assert_equal [ Zakah::Gap::NOT_BUILT ], result.gaps
  end

  test "between has one key per day" do
    from = Date.new(2026, 1, 1)
    results = @subject.between(from, from + 2)

    assert_equal [ from, from + 1, from + 2 ], results.keys
    (from..from + 2).each { |day| assert_equal @subject.on(day), results.fetch(day) }
  end
end
