require "application_system_test_case"

# The phone top bar's Back arrow goes back through the app's own history when
# there is some, and otherwise follows its link to the parent breadcrumb.
class MobileBackButtonNavigationTest < ApplicationSystemTestCase
  BACK = "nav.lg\\:hidden a[data-controller='history-back']".freeze

  setup do
    sign_in users(:family_admin)
    @account = accounts(:depository)
  end

  test "Back returns to the page the account was opened from" do
    phone_size
    visit transactions_path
    assert_no_selector BACK

    # A Turbo visit, as a tap on an in-app link makes.
    page.execute_script("Turbo.visit(#{account_path(@account).to_json})")
    assert_selector "main h2", text: @account.name

    find(BACK).click
    assert_current_path transactions_path
    assert_no_selector BACK
  end

  test "Back on a cold-opened page goes to its parent breadcrumb" do
    phone_size
    visit account_path(@account)
    assert_selector "main h2", text: @account.name

    find(BACK).click
    assert_current_path accounts_path
  end

  # Goal > Goals > Plan, all in the application layout. Following the fallback
  # replaces the cold-opened entry, so Back on the goals list keeps climbing
  # to Plan instead of returning to the goal.
  test "Back from a cold-opened page keeps climbing the trail" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    phone_size
    visit goal_path(goals(:vacation_italy))
    assert_selector BACK

    find(BACK).click
    assert_current_path goals_path

    find(BACK).click
    assert_current_path plan_path
  end

  # Back, accounts and Insights are 44px each on a touch screen and end at
  # x=152, so below 340px they reach the centred 36px logo, which gives way.
  test "the logo clears the Back arrow's row on a narrow touch screen" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))

    { 320 => false, 339 => false, 340 => true, 390 => true }.each do |width, logo_shown|
      touch_phone(width)
      visit account_path(@account)
      assert_selector BACK

      row = top_bar_row
      assert row["coarse"], "touch emulation did not give a coarse pointer"
      assert row["logoLeft"].nil? || row["rowRight"] <= row["logoLeft"], "the row overlaps the logo at #{width}px: #{row.inspect}"
      assert row["logoLeft"], "the logo is hidden at #{width}px" if logo_shown
    end

    # A bottom-bar destination has no Back arrow, so its logo stays.
    touch_phone(320)
    visit transactions_path
    assert_no_selector BACK
    assert_selector "nav img[src*='logomark']", visible: true
  ensure
    reset_touch_phone
  end

  # Without the preview flag there is no Insights button, so the row ends at
  # x=104 and the logo keeps its place.
  test "the logo stays beside a two-button Back row on a narrow touch screen" do
    touch_phone(320)
    visit account_path(@account)
    assert_selector BACK

    row = top_bar_row
    assert row["coarse"], "touch emulation did not give a coarse pointer"
    assert row["logoLeft"], "the logo is hidden: #{row.inspect}"
    assert_operator row["rowRight"], :<=, row["logoLeft"], "the row overlaps the logo: #{row.inspect}"
  ensure
    reset_touch_phone
  end

  test "desktop shows no Back arrow" do
    visit account_path(@account)
    assert_selector "main h2", text: @account.name

    assert_no_selector BACK
  end

  private
    def phone_size
      page.driver.browser.manage.window.resize_to(390, 844)
    end

    def top_bar_row
      page.evaluate_script(<<~JS)
        (() => {
          const nav = document.querySelector("a[data-controller='history-back']").closest("nav");
          const logo = nav.querySelector("img[src*='logomark']").getBoundingClientRect();
          return {
            coarse: matchMedia("(pointer: coarse)").matches,
            rowRight: nav.querySelector(":scope > div").getBoundingClientRect().right,
            logoLeft: logo.width > 0 ? logo.left : null
          };
        })()
      JS
    end

    # Chrome won't shrink a window to a small phone's width, and the 44px
    # targets only apply to a coarse pointer, so emulate both.
    def touch_phone(width)
      skip "needs Chrome DevTools device emulation" unless cdp?
      page.driver.browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: 700, deviceScaleFactor: 1, mobile: true)
      page.driver.browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 5)
    end

    def reset_touch_phone
      return unless cdp?

      page.driver.browser.execute_cdp("Emulation.clearDeviceMetricsOverride")
      page.driver.browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false)
    end

    def cdp?
      page.driver.browser.respond_to?(:execute_cdp)
    end
end
