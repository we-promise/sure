require "application_system_test_case"

# iOS Safari zooms the page in when a field under 16px takes focus. The viewport
# no longer sets maximum-scale=1, so phones can pinch-zoom, and text fields keep
# focus from zooming by being 16px on touch screens instead.
class TouchFieldFontSizeTest < ApplicationSystemTestCase
  # A .form-field__input (the search box) and fields with their own text-sm
  # classes (the custom date range), so both kinds are covered.
  PAGES = {
    "transactions" => -> { transactions_path },
    "reports" => -> { reports_path(period_type: :custom) }
  }.freeze

  setup do
    skip "needs Chrome DevTools touch emulation" unless page.driver.browser.respond_to?(:execute_cdp)
    sign_in users(:family_admin)
  end

  teardown do
    page.driver.browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false) rescue nil
  end

  test "on a touch screen every visible text field is at least 16px" do
    page.driver.browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 1)

    PAGES.each do |name, path|
      visit instance_exec(&path)
      assert page.evaluate_script(%(matchMedia("(pointer: coarse)").matches)), "the touch emulation did not make the pointer coarse"

      sizes = text_field_font_sizes
      assert sizes.any?, "#{name} has no visible text field to check"
      small = sizes.reject { |field| field["size"] >= 16 }
      assert_empty small, "#{name}: fields under 16px on touch: #{small.inspect}"
    end
  end

  test "with a mouse the fields keep their 14px size" do
    PAGES.each do |name, path|
      visit instance_exec(&path)
      assert_not page.evaluate_script(%(matchMedia("(pointer: coarse)").matches)), "the pointer must be fine here"

      assert_includes text_field_font_sizes.map { |field| field["size"] }, 14, "#{name} lost its 14px fields with a mouse"
    end
  end

  private

    # Computed font size of each visible field a user types into or picks from.
    def text_field_font_sizes
      page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll("input, select, textarea"))
          .filter((el) => !["checkbox", "radio", "hidden", "submit", "button", "reset", "file", "range", "color", "image"].includes(el.type))
          .filter((el) => el.offsetParent !== null)
          .map((el) => ({ field: el.name || el.id || el.outerHTML.slice(0, 80), size: parseFloat(getComputedStyle(el).fontSize) }))
      JS
    end
end
