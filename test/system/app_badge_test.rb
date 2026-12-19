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
    visit_transactions_with_a_link
    assert_badge_updated "the new page updates the badge"

    page.execute_script("window.badgeCalls = []")
    page.go_back
    assert_selector "main[data-cached-copy='yes']", visible: :all
    sleep 0.3
    assert_equal [], badge_calls

    visit_transactions_with_a_link
    assert_badge_updated "a fresh visit after Back updates the badge again"
  end

  test "a morph refresh that changes the count updates the badge" do
    page.execute_script("document.querySelector('[data-insights-badge]').keptByMorph = true")
    page.execute_script("window.badgeCalls = []")
    @user.family.insights.unread.each(&:mark_read!)

    page.execute_script("Turbo.session.refresh(location.href)")

    assert_selector "[data-insights-badge][data-app-badge-count-value='0']", visible: :all
    assert page.evaluate_script("document.querySelector('[data-insights-badge]').keptByMorph"), "the morph kept the badge element"
    page.document.synchronize do
      raise Capybara::ExpectationNotMet unless badge_calls.include?([ "clear" ])
    end
  rescue Capybara::ExpectationNotMet
    flunk "the badge was not cleared after the morph: #{badge_calls.inspect}"
  end

  private
    # Turbo changes the URL as soon as it shows its cached copy of the page as
    # a preview, which can be well before the server's page arrives, so wait
    # for the server's page itself.
    def visit_transactions_with_a_link
      page.execute_script("document.body.dataset.beforeVisit = 'yes'")
      find("a[href='#{transactions_path}']", match: :first).click
      assert_current_path transactions_path
      assert_selector "html:not([data-turbo-preview]) body:not([data-before-visit])", visible: :all
    end

    def assert_badge_updated(message)
      page.document.synchronize do
        raise Capybara::ExpectationNotMet if badge_calls.empty?
      end
    rescue Capybara::ExpectationNotMet
      flunk message
    end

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
