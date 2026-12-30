require "application_system_test_case"

class Transactions::CategorizesTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @account = accounts(:depository)
    @family.accounts.each { |a| a.entries.delete_all }

    create_transaction(account: @account, name: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890", amount: 18.50, date: Date.new(2026, 12, 20))
    create_transaction(account: @account, name: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890", amount: 9.25, date: Date.new(2026, 12, 22))

    sign_in @user
  end

  test "stacks into one column with category picker first and no horizontal overflow on phones" do
    [ [ 390, 844 ], [ 360, 780 ] ].each do |width, height|
      page.driver.browser.manage.window.resize_to(width, height)
      visit transactions_categorize_path

      assert_selector "h2", text: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890"
      assert_selector "button[name='category_id']", text: categories(:food_and_drink).display_name

      layout = measure_layout
      assert_operator layout["mainScrollWidth"], :<=, layout["mainClientWidth"],
        "expected no horizontal overflow in #main at #{width}x#{height}: #{layout.inspect}"
      assert_operator layout["docScrollWidth"], :<=, layout["docClientWidth"],
        "expected no document horizontal overflow at #{width}x#{height}: #{layout.inspect}"
      assert_operator layout["pickerRect"]["bottom"], :<=, layout["ruleRect"]["top"],
        "expected category picker above rule card at #{width}x#{height}: #{layout.inspect}"
      assert_operator layout["ruleRect"]["bottom"], :<=, layout["txListRect"]["top"],
        "expected rule card above transaction list at #{width}x#{height}: #{layout.inspect}"
    end

    # Verify the prioritized category picker works interactively at phone width
    find("button[name='category_id'][value='#{categories(:food_and_drink).id}']").click
    assert_current_path transactions_path
    assert_text I18n.t("transactions.categorizes.show.all_done")
  end

  test "keeps two-column desktop layout without horizontal overflow" do
    [ true, false ].each do |show_ai_sidebar|
      @user.update!(show_ai_sidebar: show_ai_sidebar)
      page.driver.browser.manage.window.resize_to(1400, 900)
      visit transactions_categorize_path

      assert_selector "h2", text: "VeryLongUnbrokenMerchantNameForOverflowCheck1234567890"

      layout = measure_layout
      assert_operator layout["mainScrollWidth"], :<=, layout["mainClientWidth"],
        "expected no horizontal overflow in #main on desktop (ai_sidebar=#{show_ai_sidebar}): #{layout.inspect}"
      assert_operator layout["ruleRect"]["right"], :<=, layout["pickerRect"]["left"],
        "expected rule/transactions column left of category picker on desktop: #{layout.inspect}"
    end

    assert_selector "#categorize_transaction_list", text: I18n.t("transactions.categorizes.show.col_date").upcase
    assert_selector "#categorize_transaction_list", text: I18n.t("transactions.categorizes.show.col_category").upcase
  end

  private
    def measure_layout
      page.evaluate_script(<<~JS)
        (() => {
          const main = document.getElementById("main");
          const picker = document.querySelector("input[data-categorize-target='filter']").closest(".bg-container").getBoundingClientRect();
          const rule = document.querySelector("input[data-categorize-target='createRuleCheckbox']").closest(".bg-container").getBoundingClientRect();
          const txList = document.getElementById("categorize_transaction_list").getBoundingClientRect();
          return {
            mainClientWidth: main.clientWidth,
            mainScrollWidth: main.scrollWidth,
            docClientWidth: document.documentElement.clientWidth,
            docScrollWidth: document.documentElement.scrollWidth,
            pickerRect: { left: picker.left, right: picker.right, top: picker.top, bottom: picker.bottom },
            ruleRect: { left: rule.left, right: rule.right, top: rule.top, bottom: rule.bottom },
            txListRect: { left: txList.left, right: txList.right, top: txList.top, bottom: txList.bottom }
          };
        })()
      JS
    end
end
