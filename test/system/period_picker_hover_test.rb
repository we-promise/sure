require "application_system_test_case"

class PeriodPickerHoverTest < ApplicationSystemTestCase
  test "pointing at a period neither loads it nor saves it as the default" do
    user = users(:family_admin)
    user.update!(default_period: "last_30_days")
    sign_in user

    visit root_path
    find("button[aria-label^='Time period']").click
    find("a[role='menuitemradio'][href*='period=last_365_days']").hover
    # Turbo waits 100ms before it loads a hovered link.
    sleep 1

    assert_equal "last_30_days", user.reload.default_period
  end
end
