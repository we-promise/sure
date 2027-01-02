require "test_helper"

class BudgetsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "index redirects to the current month budget" do
    get budgets_url

    assert_redirected_to budget_path(Budget.date_to_param(Date.current))
  end

  test "show renders the budget page" do
    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
  end

  # A provider can make its caller wait up to a minute for its rate limit.
  test "show never asks the provider for an exchange rate" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    account = @user.family.accounts.create!(name: "Euro cash", accountable: Depository.new, owner: @user, currency: "EUR", balance: 100)
    category = @user.family.categories.create!(name: "Storage", color: "#e99537", lucide_icon: "box")
    bill = @user.family.recurring_transactions.create!(
      name: "Berlin storage", account: account, amount: 100, currency: "EUR", bill_type: "bill", category: category,
      expected_day_of_month: Date.current.day, anchor_date: Date.current, last_occurrence_date: Date.current,
      next_expected_date: Date.current, status: "active", manual: true
    )
    bill.recurring_occurrences.destroy_all
    bill.recurring_occurrences.create!(family: @user.family, original_due_on: Date.current, due_on: Date.current, currency: "EUR", expected_amount: 100)
    ExchangeRate.stubs(provider: mock("rate provider"), fallback_provider?: false)

    assert_enqueued_with(job: FetchExchangeRateJob, args: [ { from: "EUR", to: "USD", date: Date.current } ]) do
      get budget_url(Budget.date_to_param(Date.current))
    end

    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(I18n.t("budgets.available_cash.currency_warning", currencies: "EUR", currency: "USD"))
  end

  test "show leaves expected income out when the budget has none" do
    income_heading = I18n.t("budgets.budgeted_summary.expected_income")

    get budget_url(Budget.date_to_param(Date.current))
    assert_select "h3", text: income_heading, count: 1

    # Zero is what the assistant used to store for "none".
    [ nil, 0 ].each do |income|
      budgets(:one).update!(budgeted_spending: 4000, expected_income: income)
      get budget_url(Budget.date_to_param(Date.current))

      assert_response :success
      assert_select "h3", text: income_heading, count: 0
      assert_select "h3", text: I18n.t("budgets.budgeted_summary.budgeted"), count: 1
    end

    # The form takes a negative amount, so one stays where it can be seen.
    budgets(:one).update!(expected_income: -100)
    get budget_url(Budget.date_to_param(Date.current))

    assert_select "h3", text: income_heading, count: 1
    assert_match "-$100.00", response.body
  end

  test "the budget form asks for spending and leaves expected income optional" do
    get edit_budget_url(Budget.date_to_param(Date.current))

    assert_select "input[name='budget[budgeted_spending]'][required]"
    assert_select "input[name='budget[expected_income]']:not([required])"
  end

  test "a budget can be set up with planned spending alone" do
    budgets(:one).update!(budgeted_spending: nil, expected_income: 7000)
    param = Budget.date_to_param(Date.current)

    patch budget_url(param), params: { budget: { budgeted_spending: "1500", expected_income: "" } }

    assert_redirected_to budget_budget_categories_path(budgets(:one).reload)
    assert budgets(:one).initialized?
    assert_nil budgets(:one).expected_income
  end

  test "show reconciles parent overage without marking shared children over budget" do
    budget = budgets(:one)
    parent_category = Category.create!(
      name: "Vehicle budget presentation",
      family: budget.family,
      color: "#4da568",
      lucide_icon: "car"
    )
    limited_category = Category.create!(
      name: "Vehicle payment presentation",
      parent: parent_category,
      family: budget.family
    )
    shared_category = Category.create!(
      name: "Vehicle fuel presentation",
      parent: parent_category,
      family: budget.family
    )
    parent_budget_category = BudgetCategory.create!(
      budget: budget,
      category: parent_category,
      budgeted_spending: 100,
      currency: "USD"
    )
    BudgetCategory.create!(
      budget: budget,
      category: limited_category,
      budgeted_spending: 80,
      currency: "USD"
    )
    shared_budget_category = BudgetCategory.create!(
      budget: budget,
      category: shared_category,
      budgeted_spending: 0,
      currency: "USD"
    )

    Entry.create!(
      account: accounts(:depository),
      entryable: Transaction.create!(category: limited_category),
      date: Date.current,
      name: "Vehicle payment expense",
      amount: 1,
      currency: "USD"
    )
    Entry.create!(
      account: accounts(:depository),
      entryable: Transaction.create!(category: parent_category),
      date: Date.current,
      name: "Vehicle parent expense",
      amount: 190.90,
      currency: "USD"
    )

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "a[href=?]", budget_budget_category_path(budget, parent_budget_category), text: /Over by:\s*\$91\.90/
    assert_select "a[href=?]", budget_budget_category_path(budget, shared_budget_category), count: 0
  end

  # The pill, the bar and the remaining figure all read near_limit?, so a line
  # filled by bills paid early stays green on every one of them.
  test "show keeps a line filled by bills out of the near-limit state" do
    budget_category = gym_line

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "a[href=?]", budget_budget_category_path(budget_category.budget, budget_category) do
      assert_select "*", text: I18n.t("reports.budget_performance.status.good")
      assert_select ".bg-warning, .text-yellow-500", count: 0
    end
  end

  test "show marks a line near its limit by spending outside bills" do
    budget_category = gym_line
    create_transaction(category: budget_category.category, amount: 9, date: Date.current)

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "a[href=?]", budget_budget_category_path(budget_category.budget, budget_category) do
      assert_select "*", text: I18n.t("reports.budget_performance.status.warning")
      assert_select ".bg-warning", count: 1
      assert_select ".text-yellow-500", count: 1
    end
  end

  test "show lists left-out lines apart, with what they spent and no drawer link" do
    budget = budgets(:one)
    budget.update!(budgeted_spending: 4000)
    business = budget.family.categories.create!(name: "Business show test", color: "#6172F3")
    budget.sync_budget_categories
    line = budget.budget_categories.find_by!(category: business)
    line.update!(budgeted_spending: 200, left_out: true)
    create_transaction(category: business, amount: 75, date: Date.current)

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "[data-budget-filter-target=leftOut]" do
      assert_select "*", text: "Business show test"
      assert_select "*", text: I18n.t("budget_categories.budget_category_form.left_out_note")
      assert_select "*", text: "$75.00"
    end
    assert_select "[data-budget-filter-target=onTrack] *", text: "Business show test", count: 0
    assert_select "a[href=?]", budget_budget_category_path(budget, line), count: 0
  end

  test "show gives a left-out line's spending in the family's currency after the family switched" do
    budget = budgets(:one)
    business = budget.family.categories.create!(name: "Business currency test", color: "#6172F3")
    budget.sync_budget_categories
    budget.budget_categories.find_by!(category: business).update!(left_out: true)
    budget.family.update!(currency: "EUR")
    create_transaction(category: business, amount: 75, currency: "EUR", date: Date.current)

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "[data-budget-filter-target=leftOut] *", text: "€75.00"
  end

  test "show keeps Uncategorized when every category is left out" do
    budget = budgets(:one)
    budget.sync_budget_categories
    budget.budget_categories.reload.reject(&:subcategory?).each { |line| line.update!(left_out: true) }

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "[data-budget-filter-target=onTrack] a[href=?]",
                  budget_budget_category_path(budget, BudgetCategory.uncategorized.id)
  end

  test "show displays ring-fenced child carry on the parent card" do
    budget = budgets(:one)
    parent_category = budget.family.categories.create!(name: "Parent rollover card", color: "#4da568")
    child_category = budget.family.categories.create!(name: "Child rollover card", parent: parent_category)
    previous_budget = budget.family.budgets.create!(
      start_date: 6.months.ago.beginning_of_month.to_date,
      end_date: 6.months.ago.end_of_month.to_date,
      budgeted_spending: 20,
      expected_income: 100,
      currency: "USD"
    )
    previous_budget.budget_categories.create!(
      category: parent_category, budgeted_spending: 20, currency: "USD"
    )
    previous_budget.budget_categories.create!(
      category: child_category, budgeted_spending: 20, currency: "USD", rollover_enabled: true
    )
    parent_budget_category = budget.budget_categories.create!(
      category: parent_category, budgeted_spending: 100, currency: "USD"
    )
    budget.budget_categories.create!(
      category: child_category, budgeted_spending: 100, currency: "USD", rollover_enabled: true
    )

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "a[href=?]", budget_budget_category_path(budget, parent_budget_category),
                  text: /\+\$20\.00 rolled over/
  end

  test "breadcrumbs include the Plan hub for preview users" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "a[href=?]", plan_path, minimum: 1
  end

  test "renders no Plan links without preview features" do
    get budget_url(Budget.date_to_param(Date.current))

    assert_response :success
    assert_select "a[href=?]", plan_path, count: 0
    assert_select "a[href=?]", budgets_path, minimum: 1
  end
  # --- Lot A3: cash on hand ---

  test "the cash panel is hidden without preview access" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))

    get budget_url(Budget.date_to_param(Date.current.beginning_of_month))

    assert_response :success
    assert_no_match I18n.t("budgets.available_cash.heading"), response.body
  end

  test "the cash panel shows what goals have already claimed" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    get budget_url(Budget.date_to_param(Date.current.beginning_of_month))

    assert_response :success
    assert_match I18n.t("budgets.available_cash.heading"), response.body
    assert_match I18n.t("budgets.available_cash.free"), response.body
  end

  test "the budget points to savings goals until preview features are on" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))
    get budget_url(Budget.date_to_param(Date.current))

    assert_select "p", text: "You can also set savings goals. They are a preview feature: turn on preview features in your preferences to use them."
    link = css_select("#budget-goals-hint a").sole["href"]

    get link
    assert_response :success
    assert_select "input[type=checkbox]##{URI(link).fragment}[name=?]", "user[preview_features_enabled]"

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    get budget_url(Budget.date_to_param(Date.current))

    assert_select "#budget-goals-hint", count: 0
    assert_match I18n.t("budgets.available_cash.heading"), response.body
  end

  test "the free figure is the cash panel's one hero figure" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    start_date = Date.current.beginning_of_month
    budget = Budget.find_or_bootstrap(@user.family, start_date: start_date, user: @user)

    get budget_url(Budget.date_to_param(start_date))

    assert_response :success
    free_row = css_select("dt").find { |dt| dt.text.strip == I18n.t("budgets.available_cash.free") }.parent
    assert_select free_row, "dd.privacy-sensitive", text: /#{Regexp.escape(budget.free_cash_money.format)}/
    assert_select free_row.parent, "dd.text-2xl", count: 1
    assert_select free_row, "dd.text-2xl", count: 1
  end

  private
    # A 100 line whose 90 bill was paid today: 90% spent, none of it outside bills.
    def gym_line
      budget = budgets(:one)
      category = budget.family.categories.create!(name: "Gym line presentation", color: "#4da568")
      pay_bill(create_bill(category: category, amount: 90, name: "Gym"), date: Date.current)
      budget.budget_categories.create!(category: category, budgeted_spending: 100, currency: "USD")
    end
end

class BudgetsControllerSharingTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:empty)
    @family.update!(personal_budgets: true)
    @owner = users(:josh)
    @viewer = users(:ann)
    @date = Date.current.beginning_of_month
  end

  test "household budget is viewable and editable by any family member" do
    Budget.find_or_bootstrap(@family, start_date: @date, user: @owner, household: true)
    sign_in @viewer

    get budget_url(Budget.date_to_param(@date), params: { owner: "household" })
    assert_response :success

    patch budget_url(Budget.date_to_param(@date), params: { owner: "household" }),
          params: { budget: { budgeted_spending: 1000, expected_income: 2000 } }
    assert_response :redirect
  end

  test "household tab is unreachable once household_budget_enabled is off, falling back to the viewer's own budget" do
    @family.update!(household_budget_enabled: false)
    sign_in @viewer

    get budget_url(Budget.date_to_param(@date), params: { owner: "household" })

    assert_response :success
    assert_equal @viewer.id, Budget.find_by(family: @family, start_date: @date).user_id
  end

  test "a member without a BudgetShare cannot view another member's personal budget" do
    Budget.find_or_bootstrap(@family, start_date: @date, user: @owner)
    sign_in @viewer

    get budget_url(Budget.date_to_param(@date), params: { owner: @owner.id })

    # Falls back to the viewer's own budget rather than the owner's.
    assert_response :success
    assert Budget.exists?(family: @family, start_date: @date, user_id: @viewer.id)
  end

  test "a read_only BudgetShare lets the viewer see but not edit the owner's budget" do
    Budget.find_or_bootstrap(@family, start_date: @date, user: @owner)
    BudgetShare.create!(owner: @owner, viewer: @viewer, permission: "read_only")
    sign_in @viewer

    get budget_url(Budget.date_to_param(@date), params: { owner: @owner.id })
    assert_response :success

    get edit_budget_url(Budget.date_to_param(@date), params: { owner: @owner.id })
    assert_response :not_found

    patch budget_url(Budget.date_to_param(@date), params: { owner: @owner.id }),
          params: { budget: { budgeted_spending: 1000, expected_income: 2000 } }
    assert_response :not_found
  end

  test "a read_only viewer is pointed to savings goals too" do
    Budget.find_or_bootstrap(@family, start_date: @date, user: @owner)
    BudgetShare.create!(owner: @owner, viewer: @viewer, permission: "read_only")
    assert_not @viewer.preview_features_enabled?
    sign_in @viewer

    get budget_url(Budget.date_to_param(@date), params: { owner: @owner.id })

    assert_response :success
    assert_select "#budget-goals-hint a", count: 1
  end

  test "a read_write BudgetShare lets the viewer edit the owner's budget" do
    Budget.find_or_bootstrap(@family, start_date: @date, user: @owner)
    BudgetShare.create!(owner: @owner, viewer: @viewer, permission: "read_write")
    sign_in @viewer

    patch budget_url(Budget.date_to_param(@date), params: { owner: @owner.id }),
          params: { budget: { budgeted_spending: 1000, expected_income: 2000 } }

    assert_redirected_to budget_budget_categories_url(Budget.date_to_param(@date), owner: @owner.id)
    assert_equal 1000, Budget.find_by(family: @family, user: @owner).budgeted_spending.to_i
  end
end
