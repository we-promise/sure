require "application_system_test_case"

class BudgetCategoriesMobileTest < ApplicationSystemTestCase
  include ActionView::RecordIdentifier

  setup do
    sign_in @user = users(:family_admin)
    @budget = Budget.find_or_bootstrap(@user.family, start_date: Date.current, user: @user)
    parent = @user.family.categories.create!(name: "Entertainment and Recreation", color: "#e99537", lucide_icon: "drama")
    @user.family.categories.create!(name: "Movies and Streaming", color: "#e99537", lucide_icon: "drama", parent: parent)
    @user.family.categories.create!(name: "Rechtsschutzversicherungsgesellschaften", color: "#e99537", lucide_icon: "drama", parent: parent)
    @budget.sync_budget_categories
    @budget.budget_categories.update_all(budgeted_spending: 1234.56)
  end

  teardown { page.current_window.resize_to(1400, 1400) }

  # A subcategory's row is indented, so it is the first to run out of room.
  test "every category row fits on a phone" do
    [ 390, 360 ].each do |width|
      page.current_window.resize_to(width, 844)
      visit budget_budget_categories_path(@budget)
      assert_text "Movies and Streaming"

      layout = amount_field_layout
      assert_equal width, layout["viewport"]
      assert_operator layout["fields"].size, :>=, 3
      layout["fields"].each do |field|
        assert_operator field["right"], :<=, width, "#{field["name"]} at #{width}px"
        assert_operator field["width"], :>=, 100, "#{field["name"]} at #{width}px"
        assert_operator field["controlsLeft"], :>=, field["rowLeft"], "#{field["name"]} at #{width}px: the controls spill out of the row"
        assert_operator field["textRight"], :<=, field["rowRight"] + 1, "#{field["name"]} at #{width}px: the name runs out of the row"
        assert_operator field["nameWidth"], :>, field["rowWidth"] * 0.8, "#{field["name"]} at #{width}px: the name is squeezed"
      end
      rights = layout["fields"].map { |field| field["right"] }
      assert_in_delta rights.min, rights.max, 1, "the amounts do not line up at #{width}px"
      assert_operator layout["scrollWidth"], :<=, width, "the page scrolls sideways at #{width}px"
    end
  end

  test "a wide screen keeps the name and the amount on one line" do
    visit budget_budget_categories_path(@budget)
    assert_text "Movies and Streaming"

    amount_field_layout["fields"].each do |field|
      assert field["besideName"], field["name"]
      assert_operator field["textRight"], :<=, field["controlsLeft"], "#{field["name"]}: the name runs into the controls"
      assert_in_delta field["controlsLeft"], field["controlsBoxLeft"], 1, "#{field["name"]}: the controls take more room than they need"
    end
  end

  test "a subcategory's sharing hint shows only while rollover is off" do
    line = @budget.budget_categories.joins(:category).find_by!(categories: { name: "Movies and Streaming" })
    line.update!(rollover_enabled: true)
    visit budget_budget_categories_path(@budget)

    within "##{dom_id(line, :form)}" do
      amount = "input[name='budget_category[budgeted_spending]']"
      sharing = "#{amount}[placeholder='Shared'][title=\"Leave empty to share parent's budget\"]"
      assert_selector "#{amount}[placeholder='0']"
      assert_no_selector sharing

      toggle = "label.relative[for='#{dom_id(line, :rollover_enabled)}']"
      find(toggle).click
      assert_selector sharing

      find(toggle).click
      assert_selector "#{amount}[placeholder='0']"
      assert_no_selector sharing
    end
  end

  private
    def amount_field_layout
      page.evaluate_script(<<~JS)
        (() => {
          const fields = [...document.querySelectorAll("input[name='budget_category[budgeted_spending]']")].map((input) => {
            const box = input.closest(".form-field").getBoundingClientRect();
            const row = input.closest("[id^='form_budget_category']");
            const rowBox = row.getBoundingClientRect();
            const name = row.querySelector("p");
            const nameBox = name.getBoundingClientRect();
            // The leftmost control: the move button, before the form.
            const button = row.querySelector("button");
            const controlsLeft = button.getBoundingClientRect().left;
            const controlsBoxLeft = button.parentElement.getBoundingClientRect().left;
            return {
              name: name.textContent, right: box.right, width: box.width, nameWidth: nameBox.width,
              textRight: nameBox.left + name.scrollWidth,
              controlsLeft, controlsBoxLeft, rowLeft: rowBox.left, rowRight: rowBox.right, rowWidth: rowBox.width,
              besideName: nameBox.right <= box.left && nameBox.top < box.bottom && nameBox.bottom > box.top
            };
          });
          return { fields, viewport: window.innerWidth, scrollWidth: document.querySelector("main").scrollWidth };
        })()
      JS
    end
end
