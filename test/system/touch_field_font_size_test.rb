require "application_system_test_case"

# iOS Safari zooms the page in when a field under 16px takes focus. The viewport
# no longer sets maximum-scale=1, so phones can pinch-zoom, and text fields keep
# focus from zooming by being 16px on touch screens instead.
class TouchFieldFontSizeTest < ApplicationSystemTestCase
  # A .form-field__input (the search box), fields with their own text-sm
  # classes (the custom date range) and a textarea (the transaction note, in
  # the drawer's Details section, which starts closed). Each page names a
  # field to wait for, so the drawer has opened before anything is measured.
  PAGES = {
    "transactions" => { path: -> { transactions_path }, field: "input[name='q[search]']" },
    "reports" => { path: -> { reports_path(period_type: :custom) }, field: "input[name='start_date']" },
    "transaction drawer" => {
      path: -> { transaction_path(entries(:transaction)) },
      section: "transactions.show.details",
      field: "textarea[name='entry[notes]']"
    }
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

    tags = PAGES.flat_map do |name, page_spec|
      open_page(page_spec)
      assert page.evaluate_script(%(matchMedia("(pointer: coarse)").matches)), "the touch emulation did not make the pointer coarse"

      fields = text_field_font_sizes
      assert fields.any?, "#{name} has no visible text field to check"
      small = fields.reject { |field| field["size"] >= 16 }
      assert_empty small, "#{name}: fields under 16px on touch: #{small.inspect}"
      fields.map { |field| field["tag"] }
    end

    assert_equal %w[input select textarea], tags.uniq.sort, "every kind of field the rule covers is checked"
  end

  test "with a mouse the fields keep their 14px size" do
    PAGES.each do |name, page_spec|
      open_page(page_spec)
      assert_not page.evaluate_script(%(matchMedia("(pointer: coarse)").matches)), "the pointer must be fine here"

      sizes = text_field_font_sizes.map { |field| field["size"] }
      assert sizes.any?, "#{name} has no visible text field to check"
      assert_equal [ 14 ], sizes.uniq, "#{name}: fields are not all 14px with a mouse"
    end
  end

  private

    def open_page(spec)
      visit instance_exec(&spec[:path])
      # Section titles render uppercase, so match the title case-insensitively.
      find("summary", text: /\A#{Regexp.escape(I18n.t(spec[:section]))}\z/i).click if spec[:section]
      assert_selector spec[:field]
    end

    # Computed font size of each visible field a user types into or picks from.
    def text_field_font_sizes
      page.evaluate_script(<<~JS)
        Array.from(document.querySelectorAll("input, select, textarea"))
          .filter((el) => !["checkbox", "radio", "hidden", "submit", "button", "reset", "file", "range", "color", "image"].includes(el.type))
          .filter((el) => el.offsetParent !== null)
          .map((el) => ({ field: el.name || el.id || el.outerHTML.slice(0, 80), tag: el.tagName.toLowerCase(), size: parseFloat(getComputedStyle(el).fontSize) }))
      JS
    end
end
