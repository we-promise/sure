require "test_helper"

class Zakah::NisabTest < ActiveSupport::TestCase
  setup do
    @subject = Zakah::Nisab.new(users(:family_admin))
  end

  test "on is not built" do
    result = @subject.on(Date.current)

    assert_nil result.threshold
    assert_equal [ Zakah::Gap::NOT_BUILT ], result.gaps
  end

  test "between has one key per day" do
    from = Date.new(2026, 1, 1)
    results = @subject.between(from, from + 2)

    assert_equal [ from, from + 1, from + 2 ], results.keys
    (from..from + 2).each { |day| assert_equal @subject.on(day), results.fetch(day) }
  end
end
