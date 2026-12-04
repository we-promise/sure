require "test_helper"

class Zakah::HawlTest < ActiveSupport::TestCase
  test "status is not built" do
    status = Zakah::Hawl.new(users(:family_admin)).status(Date.current)

    assert_not status.complete
    assert_nil status.found_start_on
    assert_nil status.confirmed_start_on
    assert_nil status.anniversary_on
    assert_equal [ Zakah::Gap::NOT_BUILT ], status.gaps
  end
end
