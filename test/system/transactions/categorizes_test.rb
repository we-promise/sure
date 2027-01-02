require "application_system_test_case"

class Transactions::CategorizesTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @account = accounts(:depository)
    @family.accounts.each { |a| a.entries.delete_all }

    @entries = [
      create_transaction(account: @account, name: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890", amount: 18.50, date: Date.new(2026, 12, 20)),
      create_transaction(account: @account, name: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890", amount: 9.25, date: Date.new(2026, 12, 22))
    ]

    # Populate enough categories to extend past a single phone viewport
    20.times do |i|
      @family.categories.create!(
        name: "Extra Category #{format("%02d", i)}",
        color: Category::COLORS[i % Category::COLORS.length],
        lucide_icon: "tag"
      )
    end

    sign_in @user
  end

  test "keeps rule toggle above a long category picker in DOM and visual order on phones without overflow" do
    [ [ 390, 844 ], [ 360, 780 ] ].each do |width, height|
      with_viewport(width, height, mobile: true) do
        visit transactions_categorize_path

        assert_selector "h2", text: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890"
        assert_selector "button[name='category_id']", text: categories(:food_and_drink).display_name

        layout = measure_layout
        assert_equal width, layout["innerWidth"],
          "expected phone CSS viewport width #{width}px: #{layout.inspect}"
        assert_equal %w[categorize-rule-card categorize-category-picker categorize-transaction-list-card],
          layout["domOrder"],
          "expected mobile DOM order to match visual order at #{width}x#{height}: #{layout.inspect}"
        assert_operator layout["mainScrollWidth"], :<=, layout["mainClientWidth"],
          "expected no horizontal overflow in #main at #{width}x#{height}: #{layout.inspect}"
        assert_operator layout["docScrollWidth"], :<=, layout["docClientWidth"],
          "expected no document horizontal overflow at #{width}x#{height}: #{layout.inspect}"
        assert_equal 0, layout["mainScrollTop"],
          "expected #main not to scroll past rule toggle on load at #{width}x#{height}: #{layout.inspect}"
        assert_operator layout["ruleRect"]["top"], :>=, layout["mainRect"]["top"],
          "expected rule card visible within #main at #{width}x#{height}: #{layout.inspect}"
        assert_operator layout["ruleRect"]["bottom"], :<=, layout["visibleBottom"],
          "expected rule card above initial fold and bottom nav at #{width}x#{height}: #{layout.inspect}"
        assert_operator layout["ruleRect"]["bottom"], :<=, layout["pickerRect"]["top"],
          "expected rule card above full category picker card at #{width}x#{height}: #{layout.inspect}"
        assert_operator layout["pickerRect"]["bottom"], :<=, layout["txListRect"]["top"],
          "expected category picker card above transaction list card at #{width}x#{height}: #{layout.inspect}"
      end
    end

    # Opt out of the default-on rule toggle at phone width and verify no rule is saved
    with_viewport(360, 780, mobile: true) do
      visit transactions_categorize_path
      assert_equal 360, page.evaluate_script("window.innerWidth"), "expected phone CSS viewport width 360px"

      rule_checkbox = find("input[data-categorize-target='createRuleCheckbox']")
      assert rule_checkbox.checked?, "expected create_rule to default on when multiple entries are grouped"

      assert_no_difference -> { @family.rules.count } do
        rule_checkbox.click
        assert_not rule_checkbox.checked?
        assert_selector "[data-categorize-target='ruleDetails'].opacity-40"

        category_button = find("button[name='category_id'][value='#{categories(:food_and_drink).id}']")
        page.execute_script("arguments[0].scrollIntoView({ block: 'center' })", category_button)
        category_button.click
        assert_current_path transactions_path
        assert_text I18n.t("transactions.categorizes.show.all_done")
      end

      assert_equal [ categories(:food_and_drink).id ],
        @entries.map { |entry| entry.transaction.reload.category_id }.uniq
    end
  end

  test "keeps two-column desktop layout without horizontal overflow" do
    [ true, false ].each do |show_ai_sidebar|
      @user.update!(show_ai_sidebar: show_ai_sidebar)
      with_viewport(1400, 900) do
        visit transactions_categorize_path

        assert_selector "h2", text: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890"

        layout = measure_layout
        assert_operator layout["innerWidth"], :>=, 1024,
          "expected desktop CSS viewport width >= 1024px: #{layout.inspect}"
        assert_operator layout["mainScrollWidth"], :<=, layout["mainClientWidth"],
          "expected no horizontal overflow in #main on desktop (ai_sidebar=#{show_ai_sidebar}): #{layout.inspect}"
        assert_operator layout["docScrollWidth"], :<=, layout["docClientWidth"],
          "expected no document horizontal overflow on desktop (ai_sidebar=#{show_ai_sidebar}): #{layout.inspect}"
        assert_operator layout["ruleRect"]["right"], :<=, layout["pickerRect"]["left"],
          "expected rule card left of full category picker card on desktop: #{layout.inspect}"
        assert_operator layout["txListRect"]["right"], :<=, layout["pickerRect"]["left"],
          "expected transaction list card left of full category picker card on desktop: #{layout.inspect}"
        assert_operator layout["ruleRect"]["bottom"], :<=, layout["txListRect"]["top"],
          "expected rule card above transaction list card on desktop: #{layout.inspect}"
        assert_operator layout["txListRect"]["top"] - layout["ruleRect"]["bottom"], :<=, 24,
          "expected transaction list card directly below rule card on desktop: #{layout.inspect}"

        unless show_ai_sidebar
          assert_selector "#categorize_transaction_list", text: I18n.t("transactions.categorizes.show.col_date").upcase
          assert_selector "#categorize_transaction_list", text: I18n.t("transactions.categorizes.show.col_category").upcase
        end
      end
    end
  end

  test "persists clicked category on native form submission without Turbo" do
    visit transactions_categorize_path

    assert_selector "#categorize-form select[name='entry_category_id']", count: @entries.size
    assert_no_selector "#categorize-form select[name='category_id']"

    # Bypass Turbo so the browser performs native form serialization in DOM order
    page.execute_script("document.getElementById('categorize-form').dataset.turbo = 'false'")

    find("button[name='category_id'][value='#{categories(:food_and_drink).id}']").click

    assert_current_path transactions_path
    assert_text I18n.t("transactions.categorizes.show.all_done")
    assert_equal [ categories(:food_and_drink).id ],
      @entries.map { |entry| entry.transaction.reload.category_id }.uniq
  end

  private

    def with_viewport(width, height, mobile: false)
      browser = page.driver.browser
      emulate = mobile && browser.respond_to?(:execute_cdp)
      if emulate
        # Chrome clamps native window resizing around ~500px; emulate the CSS viewport directly.
        browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: height,
                            deviceScaleFactor: 1, mobile: true)
      else
        page.current_window.resize_to(width, height)
      end

      yield
    ensure
      browser.execute_cdp("Emulation.clearDeviceMetricsOverride") if emulate
    end

    def measure_layout
      page.evaluate_script(<<~JS)
        (() => {
          const main = document.getElementById("main");
          const mainRect = main.getBoundingClientRect();
          const bottomNav = document.querySelector("nav[data-viewport-target='bottomNav']");
          const bottomNavRect = bottomNav ? bottomNav.getBoundingClientRect() : null;
          const visibleBottom = bottomNavRect && bottomNavRect.height > 0
            ? Math.min(mainRect.bottom, bottomNavRect.top)
            : mainRect.bottom;
          const rule = document.querySelector("[data-testid='categorize-rule-card']").getBoundingClientRect();
          const picker = document.querySelector("[data-testid='categorize-category-picker']").getBoundingClientRect();
          const txList = document.querySelector("[data-testid='categorize-transaction-list-card']").getBoundingClientRect();
          const domOrder = Array.from(
            document.querySelectorAll(
              "[data-testid='categorize-rule-card'], [data-testid='categorize-category-picker'], [data-testid='categorize-transaction-list-card']"
            )
          ).map((el) => el.dataset.testid);
          return {
            domOrder,
            innerWidth: window.innerWidth,
            mainScrollTop: main.scrollTop,
            mainClientWidth: main.clientWidth,
            mainScrollWidth: main.scrollWidth,
            docClientWidth: document.documentElement.clientWidth,
            docScrollWidth: document.documentElement.scrollWidth,
            visibleBottom,
            mainRect: { top: mainRect.top, bottom: mainRect.bottom },
            ruleRect: { left: rule.left, right: rule.right, top: rule.top, bottom: rule.bottom },
            pickerRect: { left: picker.left, right: picker.right, top: picker.top, bottom: picker.bottom },
            txListRect: { left: txList.left, right: txList.right, top: txList.top, bottom: txList.bottom }
          };
        })()
      JS
    end
end
