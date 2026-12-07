require "application_system_test_case"

# The app icon badge follows the lightbulb's unread count. Back and Forward
# render Turbo's cached copy of a page, whose count can be older than the one
# already on the icon, so a restored page leaves the badge alone.
class AppBadgeTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
    visit root_path
    assert_selector "[data-insights-badge][data-controller~='app-badge']", visible: :all
    record_badge_calls
  end

  test "a page restored from cache on Back leaves the badge alone, and the next visit updates it" do
    # Only the cached copy keeps this marker, so Back below is a cache restore.
    page.execute_script("document.querySelector('main').dataset.cachedCopy = 'yes'")
    find("a[href='#{transactions_path}']", match: :first).click
    assert_current_path transactions_path
    assert_operator badge_calls.size, :>, 0, "the new page updates the badge"

    page.execute_script("window.badgeCalls = []")
    page.go_back
    assert_selector "main[data-cached-copy='yes']", visible: :all
    sleep 0.3
    assert_equal [], badge_calls

    find("a[href='#{transactions_path}']", match: :first).click
    assert_current_path transactions_path
    assert_operator badge_calls.size, :>, 0, "a fresh visit after Back updates the badge again"
  end

  private
    def record_badge_calls
      page.execute_script(<<~JS)
        window.badgeCalls = []
        Object.defineProperty(navigator, "setAppBadge", { configurable: true, value: (count) => { window.badgeCalls.push(["set", count]); return Promise.resolve() } })
        Object.defineProperty(navigator, "clearAppBadge", { configurable: true, value: () => { window.badgeCalls.push(["clear"]); return Promise.resolve() } })
      JS
    end

    def badge_calls
      page.evaluate_script("window.badgeCalls")
    end
end
