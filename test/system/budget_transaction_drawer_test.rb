require "application_system_test_case"

# A transaction opened from a budget category's drawer can change the figures
# on the budget page underneath, so closing it reloads that page.
class BudgetTransactionDrawerTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in users(:family_admin)

    @budget = budgets(:one)
    family = @budget.family
    @category = family.categories.create!(name: "Drawer bills", color: "#4da568", lucide_icon: "house")
    @other_category = family.categories.create!(name: "Drawer other", color: "#4da568", lucide_icon: "house")
    @budget.sync_budget_categories
    @budget_category = @budget.budget_categories.find_by!(category: @category)
    @budget_category.update!(budgeted_spending: 100)
    @entry = create_transaction(date: @budget.start_date, account: accounts(:depository), amount: 43.21,
      category: @category, name: "Drawer water bill")
  end

  test "changing the category and pressing Escape refreshes the budget" do
    open_transaction_from_budget

    within "turbo-frame#drawer [data-controller='category-select']" do
      find("button", match: :first).click
      find("button[data-category-id='#{@other_category.id}']").click
    end
    wait_until { @entry.transaction.reload.category_id == @other_category.id }

    # The first Escape may only close the category menu.
    page.send_keys(:escape)
    page.send_keys(:escape) if page.has_selector?("dialog[open]", wait: 1)

    assert_no_selector "dialog[open]"
    within("##{dom_id(@budget_category)}") { assert_no_text "$43.21" }
  end

  test "the close button and Escape each reload the page once" do
    open_transaction_from_budget
    count_visits
    find("dialog[open] [data-action='DS--dialog#close']", match: :first).click
    assert_no_selector "dialog[open]"
    assert_visits 1

    open_transaction_from_budget
    count_visits
    page.send_keys(:escape)
    assert_no_selector "dialog[open]"
    assert_visits 1
  end

  test "a transaction opened from the transactions list closes without a reload" do
    visit transactions_url
    page.execute_script("document.querySelector('turbo-frame#drawer').src = arguments[0]", transaction_url(@entry))
    assert_selector "dialog[open]"
    count_visits
    page.send_keys(:escape)
    assert_no_selector "dialog[open]"
    assert_visits 0
  end

  private
    def open_transaction_from_budget
      visit budget_url(@budget)
      within("##{dom_id(@budget_category)}") do
        assert_text "$43.21"
        find("a[data-turbo-frame='drawer']").click
      end
      within("dialog[open]") { click_on @entry.name }
      assert_selector "dialog[open] input[name='entry[name]'][value='#{@entry.name}']"
    end

    # Counts the page's visits and cancels them, so the count is not lost.
    def count_visits
      page.execute_script(<<~JS)
        window.visitCount = 0;
        document.addEventListener("turbo:before-visit", (event) => {
          window.visitCount++;
          event.preventDefault();
        });
      JS
    end

    # The close event is queued, so it is given time to arrive before counting.
    def assert_visits(expected)
      page.evaluate_async_script("setTimeout(arguments[0], 300)")
      assert_equal expected, page.evaluate_script("window.visitCount")
    end
end
