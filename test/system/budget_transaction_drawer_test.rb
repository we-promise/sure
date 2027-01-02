require "application_system_test_case"

# A transaction opened from a budget category's drawer can change the figures
# on the budget page underneath, so saving it reloads them.
class BudgetTransactionDrawerTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    sign_in users(:family_admin)

    @budget = budgets(:one)
    category = @budget.family.categories.create!(name: "Drawer bills", color: "#4da568", lucide_icon: "house")
    @other_category = @budget.family.categories.create!(name: "Drawer other", color: "#4da568", lucide_icon: "house")
    @budget.sync_budget_categories
    @budget_category = @budget.budget_categories.find_by!(category: category)
    @budget_category.update!(budgeted_spending: 100)
    @entry = create_transaction(date: @budget.start_date, account: accounts(:depository), amount: 43.21,
      category: category, name: "Drawer water bill")
  end

  test "saving a transaction updates the budget and leaves the drawer open" do
    open_transaction_from_budget
    # Not submitted, so only an untouched drawer still has it afterwards.
    page.execute_script("document.querySelector(\"dialog[open] input[name='entry[name]']\").value = 'Half-typed'")

    within "dialog[open] [data-controller='category-select']" do
      find("button", match: :first).click
      find("button[data-category-id='#{@other_category.id}']").click
    end

    assert_budget_card_without "$43.21"
    assert_equal "Half-typed", find("dialog[open] input[name='entry[name]']").value

    find("dialog[open] [data-action='DS--dialog#close']", match: :first).click
    assert_focus_on_budget_card
  end

  test "an edit made just before closing is saved and updates the budget" do
    [ "document.querySelector(\"dialog[open] [data-action='DS--dialog#close']\").click()",
      # What the browser does on Escape.
      "document.querySelector('dialog[open]').close()" ].each do |close|
      @entry.update!(amount: 43.21)
      open_transaction_from_budget
      # In one script, so the drawer closes before the save's timer fires.
      page.execute_script(<<~JS)
        const input = document.querySelector("dialog[open] input[name='entry[amount]']");
        input.value = "12.34";
        for (const type of ["input", "change", "blur"]) input.dispatchEvent(new Event(type, { bubbles: true }));
        #{close};
      JS

      assert_no_selector "dialog[open]"
      within("##{dom_id(@budget_category)}") { assert_text "$12.34" }
      assert_equal 12.34, @entry.reload.amount.to_f
      assert_focus_on_budget_card
    end
  end

  test "a save after the budget is no longer shared shows whose budget replaces it" do
    owner = users(:family_member)
    @budget.family.update!(personal_budgets: true)
    @entry.account.update!(owner: owner)
    @entry.account.share_with!(users(:family_admin), permission: "full_control")
    @budget = Budget.find_or_bootstrap(@budget.family, start_date: @budget.start_date, user: owner, household: false)
    @budget_category = @budget.budget_categories.find_by!(category: @entry.transaction.category)
    @budget_category.update!(budgeted_spending: 100)
    share = BudgetShare.create!(owner: owner, viewer: users(:family_admin), permission: "read_only")
    open_transaction_from_budget(owner: owner.id)
    assert_equal owner.id, selected_budget_owner

    share.destroy!
    within "dialog[open] [data-controller='category-select']" do
      find("button", match: :first).click
      find("button[data-category-id='#{@other_category.id}']").click
    end

    wait_until { selected_budget_owner != owner.id }
    assert_equal users(:family_admin).id, selected_budget_owner
  end

  private
    def selected_budget_owner
      page.evaluate_script("new URL(document.querySelector('.segmented-control__segment--active[href*=owner]').href).searchParams.get('owner')")
    end

    def open_transaction_from_budget(**params)
      visit budget_url(@budget, **params)
      within("##{dom_id(@budget_category)}") do
        assert_text "$43.21"
        find("a[data-turbo-frame='drawer']").click
      end
      within("dialog[open]") { click_on @entry.name }
      assert_selector "dialog[open] input[name='entry[name]'][value='#{@entry.name}']"
    end

    def assert_focus_on_budget_card
      assert_no_selector "dialog[open]"
      assert_equal dom_id(@budget_category, :link), page.evaluate_script("document.activeElement.id")
    end

    # The open drawer makes the page behind it inert, which hides it from Capybara's text.
    def assert_budget_card_without(text)
      gone = "!document.getElementById('#{dom_id(@budget_category)}').textContent.includes('#{text}')"
      wait_until { page.evaluate_script(gone) }
      assert page.evaluate_script(gone), "the budget still shows #{text}"
    end
end
