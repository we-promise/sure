require "application_system_test_case"

# The installed app has no reload control, and the layout turns off native
# overscroll, so a finger pulling the page down from the top refreshes it. The
# gestures are real touch input (Chrome DevTools Input.dispatchTouchEvent), as
# in chart_touch_test.rb.
class PullToRefreshTest < ApplicationSystemTestCase
  PHONE = [ 375, 812 ].freeze
  STALE = "[data-pull-to-refresh-stale]".freeze

  setup do
    restart_browser
    skip "needs Chrome DevTools touch input" unless page.driver.browser.respond_to?(:execute_cdp)
    page.driver.browser.manage.window.resize_to(*PHONE)
    page.driver.browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 5)
    sign_in users(:family_admin)
    visit transactions_path
    assert_selector "main h1", text: I18n.t("transactions.index.title")
    assert page.evaluate_script(%(matchMedia("(pointer: coarse)").matches)), "touch emulation did not make the pointer coarse"

    # The server never renders this attribute, so a morph refresh takes it
    # away; a full page load would also lose the window property, and a Turbo
    # body replacement would swap <main> for a new element.
    page.execute_script(<<~JS)
      document.querySelector("main h1").setAttribute("data-pull-to-refresh-stale", "");
      window.__samePage = true;
      window.__main = document.querySelector("main");
    JS
  end

  def after_teardown
    super
  ensure
    Capybara.current_session.driver.quit
  end

  test "pulling down from the top and letting go refreshes the page in place" do
    pull(from: 250, to: 450)

    assert_no_selector STALE
    assert page.evaluate_script("window.__samePage"), "the page was reloaded instead of morph-refreshed"
    assert page.evaluate_script(%(document.querySelector("main") === window.__main)), "the page body was replaced instead of morphed"
    assert_selector "[data-pull-to-refresh-target='indicator']", visible: :hidden
  end

  test "a short pull does not refresh" do
    pull(from: 250, to: 300)

    assert_selector STALE
    assert_selector "[data-pull-to-refresh-target='indicator']", visible: :hidden
  end

  test "a pull on a page scrolled down scrolls it instead of refreshing" do
    page.execute_script(%(document.querySelector("main").scrollTop = 200))
    assert_operator page.evaluate_script(%(document.querySelector("main").scrollTop)), :>, 0

    pull(from: 250, to: 450)

    assert_selector STALE
  end

  private
    def restart_browser
      Capybara.current_session.driver.quit
      reset_viewport
    end

    def pull(from:, to:, x: 180)
      touch("touchStart", [ x, from ])
      (from..to).step(20).each { |y| touch("touchMove", [ x, y ]) }
      touch("touchEnd")
    end

    def touch(type, point = nil)
      points = point ? [ { x: point[0], y: point[1] } ] : []
      page.driver.browser.execute_cdp("Input.dispatchTouchEvent", type: type, touchPoints: points)
    end
end
