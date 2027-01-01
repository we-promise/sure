require "test_helper"

class BudgetTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)
  end

  test "scheduled spending reduces cached global carry when its date arrives" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account = @family.accounts.create!(name: "Checking", currency: "USD", balance: 0, accountable: Depository.new)
    share_with_active_members(account)
    travel_to Date.current.beginning_of_month
    create_transaction(account: account, amount: 40, date: Date.tomorrow)
    first = Budget.find_or_bootstrap(@family, start_date: Date.current)
    first.configure!({ budgeted_spending: 100 }, global_rollover: true)
    second = Budget.find_or_bootstrap(@family, start_date: Date.current.next_month)
    second.configure!({ budgeted_spending: 200 })
    assert_equal 100, second.reload_with_rollover.rolled_over_amount

    travel 1.day

    assert_equal 60, second.reload_with_rollover.rolled_over_amount
  end

  test "category rollover remains the default until the owner opts in" do
    assert_not budgets(:one).global_rollover?
    first = Budget.find_or_bootstrap(@family, start_date: 1.month.ago.to_date)
    assert_not first.global_rollover?
    first.configure!({ budgeted_spending: 100 })
    assert_not Budget.find_or_bootstrap(@family, start_date: Date.current).global_rollover?
  end

  test "a global surplus increases the next limit without changing its base" do
    first = Budget.find_or_bootstrap(@family, start_date: 2.months.ago.to_date)
    first.configure!({ budgeted_spending: 100 }, global_rollover: true)
    second = Budget.find_or_bootstrap(@family, start_date: 1.month.ago.to_date)
    assert second.global_rollover?
    second.configure!({ budgeted_spending: 200 })
    second.reload
    assert_equal 100, second.rolled_over_amount
    assert_equal 200, second.budgeted_spending
    assert_equal 300, second.available_to_spend
    assert_equal 300, second.available_to_allocate

    third = Budget.find_or_bootstrap(@family, start_date: Date.current)
    third.configure!({ budgeted_spending: 50 })
    assert_equal 300, third.reload.rolled_over_amount
    second.configure!({}, global_rollover: false)
    assert_equal 0, second.reload.rolled_over_amount
    assert_equal 0, third.reload.rolled_over_amount
    assert first.reload.global_rollover?
  end

  test "global rollover nets actual spending and never carries a deficit" do
    first = Budget.find_or_bootstrap(@family, start_date: 1.month.ago.to_date)
    second = Budget.find_or_bootstrap(@family, start_date: Date.current)
    Budget.any_instance.stubs(:actual_spending).returns(140.to_d)
    first.configure!({ budgeted_spending: 200 }, global_rollover: true)
    second.configure!({ budgeted_spending: 100 })
    assert_equal 60, second.reload.rolled_over_amount
    first.configure!({ budgeted_spending: 100 })
    assert_equal 0, second.reload.rolled_over_amount
  end

  test "budget_date_valid? allows going back 2 years even without entries" do
    two_years_ago = 2.years.ago.beginning_of_month
    assert Budget.budget_date_valid?(two_years_ago, family: @family)
  end

  test "budget_date_valid? allows going back to earliest entry date if more than 2 years ago" do
    # Create an entry 3 years ago
    old_account = Account.create!(
      family: @family,
      accountable: Depository.new,
      name: "Old Account",
      status: "active",
      currency: "USD",
      balance: 1000
    )

    old_entry = Entry.create!(
      account: old_account,
      entryable: Transaction.new(category: categories(:income)),
      date: 3.years.ago,
      name: "Old Transaction",
      amount: 100,
      currency: "USD"
    )

    # Should allow going back to the old entry date
    assert Budget.budget_date_valid?(3.years.ago.beginning_of_month, family: @family)
  end

  test "budget_date_valid? does not allow dates before earliest entry or 2 years ago" do
    # Create an entry 1 year ago
    account = Account.create!(
      family: @family,
      accountable: Depository.new,
      name: "Test Account",
      status: "active",
      currency: "USD",
      balance: 500
    )

    Entry.create!(
      account: account,
      entryable: Transaction.new(category: categories(:income)),
      date: 1.year.ago,
      name: "Recent Transaction",
      amount: 100,
      currency: "USD"
    )

    # Should not allow going back more than 2 years
    refute Budget.budget_date_valid?(3.years.ago.beginning_of_month, family: @family)
  end

  test "budget_date_valid? allows future dates up to 2 years ahead" do
    travel_to Date.current.beginning_of_month do
      assert Budget.budget_date_valid?(Date.current.beginning_of_month + 1.month, family: @family)
      assert Budget.budget_date_valid?(Date.current.beginning_of_month + 2.years, family: @family)
    end
  end

  test "budget_date_valid? does not allow future dates beyond 2 years ahead" do
    travel_to Date.current.beginning_of_month do
      refute Budget.budget_date_valid?(Date.current.beginning_of_month + 2.years + 1.month, family: @family)
    end
  end

  test "budget_date_valid? for custom month start allows dates up to 2 years ahead" do
    @family.update!(month_start_day: 15)

    travel_to Date.current.beginning_of_month do
      cap_start = @family.current_custom_month_period.start_date + 2.years
      assert Budget.budget_date_valid?(cap_start, family: @family)
    end
  end

  test "budget_date_valid? for custom month start does not allow dates beyond 2 years ahead" do
    @family.update!(month_start_day: 15)

    travel_to Date.current.beginning_of_month do
      beyond_cap = @family.current_custom_month_period.start_date + 2.years + 1.month
      refute Budget.budget_date_valid?(beyond_cap, family: @family)
    end
  end

  test "previous_budget_param returns nil when date is too old" do
    # Create a budget at the oldest allowed date
    two_years_ago = 2.years.ago.beginning_of_month
    budget = Budget.create!(
      family: @family,
      start_date: two_years_ago,
      end_date: two_years_ago.end_of_month,
      currency: "USD"
    )

    assert_nil budget.previous_budget_param
  end

  test "next_budget_param returns next month when current month budget is selected" do
    travel_to Date.current.beginning_of_month do
      budget = Budget.create!(
        family: @family,
        start_date: Date.current.beginning_of_month,
        end_date: Date.current.end_of_month,
        currency: "USD"
      )

      assert_equal Budget.date_to_param(Date.current.beginning_of_month + 1.month), budget.next_budget_param
    end
  end

  test "next_budget_param returns nil at future cap" do
    travel_to Date.current.beginning_of_month do
      cap_start = Date.current.beginning_of_month + 2.years
      budget = Budget.create!(
        family: @family,
        start_date: cap_start,
        end_date: cap_start.end_of_month,
        currency: "USD"
      )

      assert_nil budget.next_budget_param
    end
  end

  test "next_budget_param returns nil at future cap for custom month start" do
    @family.update!(month_start_day: 15)

    travel_to Date.current.beginning_of_month do
      cap_start = @family.current_custom_month_period.start_date + 2.years
      budget = Budget.create!(
        family: @family,
        start_date: cap_start,
        end_date: cap_start + 1.month - 1.day,
        currency: "USD"
      )

      assert_nil budget.next_budget_param
    end
  end

  test "actual_spending nets refunds against expenses in same category" do
    family = families(:dylan_family)
    budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month)

    healthcare = Category.create!(
      name: "Healthcare #{Time.now.to_f}",
      family: family,
      color: "#e74c3c"
    )

    budget.sync_budget_categories
    budget_category = budget.budget_categories.find_by(category: healthcare)
    budget_category.update!(budgeted_spending: 200)

    account = accounts(:depository)

    # Create a $500 expense
    Entry.create!(
      account: account,
      entryable: Transaction.create!(category: healthcare),
      date: Date.current,
      name: "Doctor visit",
      amount: 500,
      currency: "USD"
    )

    # Create a $200 refund (negative amount = income classification in the SQL)
    Entry.create!(
      account: account,
      entryable: Transaction.create!(category: healthcare),
      date: Date.current,
      name: "Insurance reimbursement",
      amount: -200,
      currency: "USD"
    )

    # Clear memoized values
    budget = Budget.find(budget.id)
    budget.sync_budget_categories

    # Budget category should show net spending: $500 - $200 = $300
    assert_equal 300, budget.budget_category_actual_spending(
      budget.budget_categories.find_by(category: healthcare)
    )
  end

  test "sync_budget_categories creates missing categories in a single insert" do
    family = families(:dylan_family)
    budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month)

    new_categories = 3.times.map do |i|
      Category.create!(name: "Bulk #{i} #{Time.now.to_f}", family: family, color: "#3498db")
    end

    inserts = []
    callback = ->(*, payload) { inserts << payload[:sql] if payload[:sql] =~ /\AINSERT INTO "budget_categories"/ }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      budget.sync_budget_categories
    end

    assert_equal 1, inserts.size
    new_categories.each do |category|
      budget_category = budget.budget_categories.find_by(category: category)
      assert budget_category
      assert_equal 0, budget_category.budgeted_spending
      assert_equal family.currency, budget_category.currency
      assert_not budget_category.rollover_enabled
    end

    assert_no_difference -> { budget.budget_categories.count } do
      budget.sync_budget_categories
    end
  end

  test "budget_category_actual_spending does not go below zero" do
    family = families(:dylan_family)
    budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month)

    category = Category.create!(
      name: "Returns Only #{Time.now.to_f}",
      family: family,
      color: "#3498db"
    )

    budget.sync_budget_categories
    budget_category = budget.budget_categories.find_by(category: category)
    budget_category.update!(budgeted_spending: 100)

    account = accounts(:depository)

    # Only a refund, no expense
    Entry.create!(
      account: account,
      entryable: Transaction.create!(category: category),
      date: Date.current,
      name: "Full refund",
      amount: -50,
      currency: "USD"
    )

    budget = Budget.find(budget.id)
    budget.sync_budget_categories

    assert_equal 0, budget.budget_category_actual_spending(
      budget.budget_categories.find_by(category: category)
    )
  end

  # The whole budget follows the rule its lines do: bills that fill it are
  # not a reason to warn. Three months back keeps the fixture entries out.
  test "near_limit? counts only spending outside bills" do
    today = (Date.current - 3.months).change(day: 15)
    category = @family.categories.create!(name: "Near limit budget", color: "#101010", lucide_icon: "circle")
    account = @family.accounts.create!(name: "Checking", currency: "USD", balance: 0, accountable: Depository.new)
    budget = @family.budgets.create!(start_date: today.beginning_of_month, end_date: today.end_of_month,
                                     budgeted_spending: 1_000, expected_income: 2_000, currency: "USD")
    budget.budget_categories.create!(category: category, budgeted_spending: 1_000, currency: "USD")

    travel_to today do
      pay_bill(create_bill(category: category, amount: 950, name: "Rent", account: account), date: today.change(day: 3))
      assert_operator budget.percent_of_budget_spent, :>=, 90
      assert_not budget.near_limit?

      create_transaction(category: category, account: account, amount: 45, date: today.change(day: 4))
      assert Budget.find(budget.id).near_limit?
    end
  end

  # A refund in the bill's category brings that line's spending to 50, so only
  # 50 of the budget's spending is bills; the 860 elsewhere fills what is left.
  test "near_limit? counts no more bills than a line's spending after refunds" do
    today = (Date.current - 3.months).change(day: 15)
    home, food = %w[Home Food].map { |name| @family.categories.create!(name: "Refund #{name}", color: "#101010", lucide_icon: "circle") }
    account = @family.accounts.create!(name: "Checking", currency: "USD", balance: 0, accountable: Depository.new)
    budget = @family.budgets.create!(start_date: today.beginning_of_month, end_date: today.end_of_month,
                                     budgeted_spending: 1_000, expected_income: 2_000, currency: "USD")
    [ home, food ].each { |category| budget.budget_categories.create!(category: category, budgeted_spending: 500, currency: "USD") }

    travel_to today do
      pay_bill(create_bill(category: home, amount: 950, name: "Insurance", account: account), date: today.change(day: 3))
      create_transaction(category: home, account: account, amount: -900, date: today.change(day: 4), name: "Insurance refund")
      create_transaction(category: food, account: account, amount: 860, date: today.change(day: 5))

      assert Budget.find(budget.id).near_limit?
    end
  end

  # Uncategorized spending is part of actual_spending, so a bill paid from
  # an uncategorized entry is part of the bills too.
  test "near_limit? counts uncategorized bill payments as bills" do
    today = (Date.current - 3.months).change(day: 15)
    category = @family.categories.create!(name: "Uncategorized bill", color: "#101010", lucide_icon: "circle")
    account = @family.accounts.create!(name: "Checking", currency: "USD", balance: 0, accountable: Depository.new)
    budget = @family.budgets.create!(start_date: today.beginning_of_month, end_date: today.end_of_month,
                                     budgeted_spending: 1_000, expected_income: 2_000, currency: "USD")

    travel_to today do
      pay_bill(create_bill(category: category, amount: 950, name: "Rent", account: account),
               date: today.change(day: 3), category: nil)

      assert_operator budget.percent_of_budget_spent, :>=, 90
      assert_not budget.near_limit?
    end
  end

  test "to_donut_segments_json only includes top-level budget categories" do
    family = @family
    budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month)
    budget.update!(budgeted_spending: 500, currency: family.currency)

    parent_category = Category.create!(
      name: "Transport #{Time.now.to_f}",
      family: family,
      color: "#6471eb"
    )

    child_category = Category.create!(
      name: "Petrol #{Time.now.to_f}",
      family: family,
      parent: parent_category,
      color: "#61c9ea"
    )

    standalone_category = Category.create!(
      name: "Shopping #{Time.now.to_f}",
      family: family,
      color: "#df4e92"
    )

    budget.sync_budget_categories

    parent_budget_category = budget.budget_categories.find_by!(category: parent_category)
    child_budget_category = budget.budget_categories.find_by!(category: child_category)
    standalone_budget_category = budget.budget_categories.find_by!(category: standalone_category)

    parent_budget_category.update!(budgeted_spending: 150, currency: family.currency)
    child_budget_category.update!(budgeted_spending: 50, currency: family.currency)
    standalone_budget_category.update!(budgeted_spending: 100, currency: family.currency)

    budget.stubs(:allocations_valid?).returns(true)
    budget.stubs(:available_to_spend).returns(200)
    budget.stubs(:budget_category_actual_spending).with(parent_budget_category).returns(63.11)
    budget.stubs(:budget_category_actual_spending).with(standalone_budget_category).returns(25)
    budget.stubs(:budget_category_actual_spending).with(budget.uncategorized_budget_category).returns(0)

    segments = budget.to_donut_segments_json

    segment_ids = segments.pluck(:id)
    segments_by_id = segments.index_by { |segment| segment[:id] }

    assert_equal 3, segments.size
    assert_includes segment_ids, parent_budget_category.id
    assert_includes segment_ids, standalone_budget_category.id
    assert_includes segment_ids, "unused"
    refute_includes segment_ids, child_budget_category.id

    assert_equal 63.11, segments_by_id[parent_budget_category.id][:amount]
    assert_equal 25, segments_by_id[standalone_budget_category.id][:amount]
    assert_equal 200, segments_by_id["unused"][:amount]
  end

  test "to_donut_segments_json includes uncategorized spending" do
    family = @family
    account = Account.create!(
      family: family,
      accountable: Depository.new,
      name: "Checking",
      status: "active",
      currency: "USD",
      balance: 0
    )

    category = Category.create!(
      name: "Groceries #{Time.now.to_f}",
      family: family,
      color: "#407706",
      lucide_icon: "shopping-bag"
    )

    budget = Budget.create!(
      family: family,
      start_date: Date.current.beginning_of_month,
      end_date: Date.current.end_of_month,
      currency: "USD",
      budgeted_spending: 100
    )

    BudgetCategory.create!(
      budget: budget,
      category: category,
      budgeted_spending: 100,
      currency: "USD"
    )

    Entry.create!(
      account: account,
      entryable: Transaction.create!(category: nil),
      date: Date.current,
      name: "Uncategorized donut spending",
      amount: 125,
      currency: "USD"
    )

    budget = Budget.find(budget.id)
    uncategorized = budget.uncategorized_budget_category
    segments = budget.to_donut_segments_json
    uncategorized_segment = segments.find { |segment| segment[:id] == uncategorized.id }

    assert_equal 125, budget.actual_spending
    assert_equal 125, uncategorized.actual_spending
    assert_not_nil uncategorized_segment
    assert_equal 125, uncategorized_segment[:amount]
  end

  test "actual_spending subtracts uncategorized refunds" do
    family = families(:dylan_family)
    budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month)
    account = accounts(:depository)

    # Create an uncategorized expense
    Entry.create!(
      account: account,
      entryable: Transaction.create!(category: nil),
      date: Date.current,
      name: "Uncategorized purchase",
      amount: 400,
      currency: "USD"
    )

    # Create an uncategorized refund
    Entry.create!(
      account: account,
      entryable: Transaction.create!(category: nil),
      date: Date.current,
      name: "Uncategorized refund",
      amount: -150,
      currency: "USD"
    )

    budget = Budget.find(budget.id)
    budget.sync_budget_categories

    # The uncategorized refund should reduce overall actual_spending
    # Other fixtures may contribute spending, so check that the net
    # uncategorized amount (400 - 150 = 250) is reflected by comparing
    # with and without the refund rather than asserting an exact total.
    spending_with_refund = budget.actual_spending

    # Remove the refund and check spending increases
    Entry.find_by(name: "Uncategorized refund").destroy!
    budget = Budget.find(budget.id)
    spending_without_refund = budget.actual_spending

    assert_equal 150, spending_without_refund - spending_with_refund
  end

  test "actual_spending excludes scheduled (future-dated) entries" do
    travel_to Date.current.beginning_of_month do
      family = families(:dylan_family)
      budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month)
      account = accounts(:depository)

      healthcare = Category.create!(
        name: "Healthcare #{Time.now.to_f}",
        family: family,
        color: "#e74c3c"
      )

      budget.sync_budget_categories
      budget_category = budget.budget_categories.find_by(category: healthcare)
      budget_category.update!(budgeted_spending: 200)

      # A bill scheduled for later this month -- hasn't happened yet
      Entry.create!(
        account: account,
        entryable: Transaction.create!(category: healthcare),
        date: Date.current + 10.days,
        name: "Scheduled dentist bill",
        amount: 150,
        currency: "USD"
      )

      budget = Budget.find(budget.id)
      budget.sync_budget_categories

      assert_equal 0, budget.budget_category_actual_spending(
        budget.budget_categories.find_by(category: healthcare)
      )
    end
  end

  test "most_recent_initialized_budget returns latest initialized budget before this one" do
    family = families(:dylan_family)

    # Create an older initialized budget (2 months ago)
    older_budget = Budget.create!(
      family: family,
      start_date: 2.months.ago.beginning_of_month,
      end_date: 2.months.ago.end_of_month,
      budgeted_spending: 3000,
      expected_income: 5000,
      currency: "USD"
    )

    # Create a middle uninitialized budget (1 month ago)
    Budget.create!(
      family: family,
      start_date: 1.month.ago.beginning_of_month,
      end_date: 1.month.ago.end_of_month,
      currency: "USD"
    )

    current_budget = Budget.find_or_bootstrap(family, start_date: Date.current)

    assert_equal older_budget, current_budget.most_recent_initialized_budget
  end

  test "most_recent_initialized_budget returns nil when none exist" do
    family = families(:empty)
    budget = Budget.create!(
      family: family,
      start_date: Date.current.beginning_of_month,
      end_date: Date.current.end_of_month,
      currency: "USD"
    )

    assert_nil budget.most_recent_initialized_budget
  end

  test "copy_from copies budgeted_spending expected_income and matching category budgets" do
    family = families(:dylan_family)

    # Use past months to avoid fixture conflict (fixture :one is at Date.current for dylan_family)
    source_budget = Budget.find_or_bootstrap(family, start_date: 2.months.ago)
    source_budget.update!(budgeted_spending: 4000, expected_income: 6000)
    source_bc = source_budget.budget_categories.find_by(category: categories(:food_and_drink))
    source_bc.update!(budgeted_spending: 500)

    target_budget = Budget.find_or_bootstrap(family, start_date: 1.month.ago)
    assert_nil target_budget.budgeted_spending

    target_budget.copy_from!(source_budget)
    target_budget.reload

    assert_equal 4000, target_budget.budgeted_spending
    assert_equal 6000, target_budget.expected_income

    target_bc = target_budget.budget_categories.find_by(category: categories(:food_and_drink))
    assert_equal 500, target_bc.budgeted_spending
  end

  test "copy_from copies the rollover toggle but not the rolled over amount" do
    family = families(:dylan_family)

    source_budget = Budget.find_or_bootstrap(family, start_date: 2.months.ago)
    source_budget.update!(budgeted_spending: 4000, expected_income: 6000)
    source_bc = source_budget.budget_categories.find_by(category: categories(:food_and_drink))
    source_bc.update!(budgeted_spending: 500, rollover_enabled: true)
    source_bc.update_column(:rolled_over_amount, 250)

    target_budget = Budget.find_or_bootstrap(family, start_date: 1.month.ago)
    target_budget.copy_from!(source_budget)

    target_bc = target_budget.budget_categories.find_by(category: categories(:food_and_drink)).reload

    assert target_bc.rollover_enabled?
    assert_not_equal 250, target_bc[:rolled_over_amount],
      "the carry is derived from the chain, never copied from the source"

    # copy_from! changes what the chain should hold, so it must leave it
    # recomputed: running the calculator again has nothing left to do.
    derived = target_bc[:rolled_over_amount]
    Budget::RolloverCalculator.new(family: family, user: nil).recompute!
    assert_equal derived, target_bc.reload[:rolled_over_amount]
  end

  test "rollover leaves allocated_spending and available_to_allocate alone" do
    family = families(:dylan_family)

    budget = Budget.find_or_bootstrap(family, start_date: 1.month.ago)
    budget.update!(budgeted_spending: 4000, expected_income: 6000)
    budget_category = budget.budget_categories.find_by(category: categories(:food_and_drink))
    budget_category.update!(budgeted_spending: 500, rollover_enabled: true)

    allocated_before = budget.reload.allocated_spending
    available_before = budget.available_to_allocate

    budget_category.update_column(:rolled_over_amount, 120)
    budget.reload

    assert_equal allocated_before, budget.allocated_spending
    assert_equal available_before, budget.available_to_allocate
    assert_equal 120, budget.total_rolled_over
  end

  test "copy_from skips categories that dont exist in target" do
    family = families(:dylan_family)

    source_budget = Budget.find_or_bootstrap(family, start_date: 2.months.ago)
    source_budget.update!(budgeted_spending: 4000, expected_income: 6000)

    # Create a category only in the source budget
    temp_category = Category.create!(name: "Temp #{Time.now.to_f}", family: family, color: "#aaaaaa")
    source_budget.budget_categories.create!(category: temp_category, budgeted_spending: 100, currency: "USD")

    target_budget = Budget.find_or_bootstrap(family, start_date: 1.month.ago)

    # Should not raise even though target doesn't have the temp category
    assert_nothing_raised { target_budget.copy_from!(source_budget) }
    assert_equal 4000, target_budget.reload.budgeted_spending
  end

  test "copy_from leaves new categories at zero" do
    family = families(:dylan_family)

    source_budget = Budget.find_or_bootstrap(family, start_date: 2.months.ago)
    source_budget.update!(budgeted_spending: 4000, expected_income: 6000)

    target_budget = Budget.find_or_bootstrap(family, start_date: 1.month.ago)

    # Add a new category only to the target
    new_category = Category.create!(name: "New #{Time.now.to_f}", family: family, color: "#bbbbbb")
    target_budget.budget_categories.create!(category: new_category, budgeted_spending: 0, currency: "USD")

    target_budget.copy_from!(source_budget)

    new_bc = target_budget.budget_categories.find_by(category: new_category)
    assert_equal 0, new_bc.budgeted_spending
  end

  test "previous_budget_param returns param when date is valid" do
    budget = Budget.create!(
      family: @family,
      start_date: Date.current.beginning_of_month,
      end_date: Date.current.end_of_month,
      currency: "USD"
    )

    assert_not_nil budget.previous_budget_param
  end

  test "uncategorized budget category actual spending reflects uncategorized transactions" do
    family = families(:dylan_family)
    budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month)
    account = accounts(:depository)

    # Create an uncategorized expense
    Entry.create!(
      account: account,
      entryable: Transaction.create!(category: nil),
      date: Date.current,
      name: "Uncategorized lunch",
      amount: 75,
      currency: "USD"
    )

    budget = Budget.find(budget.id)
    budget.sync_budget_categories

    uncategorized_bc = budget.uncategorized_budget_category
    spending = budget.budget_category_actual_spending(uncategorized_bc)

    # Must be > 0 — the nil-key collision between Uncategorized and
    # Other Investments synthetic categories previously caused this to return 0
    assert spending >= 75, "Uncategorized actual spending should include the $75 transaction, got #{spending}"
  end

  test "days_remaining counts today through the end of the period" do
    budget = budgets(:one)

    travel_to budget.start_date do
      assert_equal (budget.end_date - budget.start_date).to_i + 1, budget.days_remaining
    end

    travel_to budget.end_date do
      assert_equal 1, budget.days_remaining
    end

    travel_to budget.end_date + 1.day do
      assert_equal 0, budget.days_remaining
    end
  end

  test "income methods treat a nil expected_income as zero" do
    budget = budgets(:one)
    budget.update!(expected_income: nil)
    budget.stubs(:actual_income).returns(BigDecimal("1200"))

    assert budget.initialized?
    assert_equal Money.new(0, budget.currency), budget.expected_income_money
    assert_equal 0, budget.actual_income_percent
    assert_equal(-1200, budget.remaining_expected_income)
    assert_equal Money.new(-1200, budget.currency), budget.remaining_expected_income_money
    assert_equal 100, budget.surplus_percent
  end

  test "expects_income? is false only for a blank or a zero" do
    budget = budgets(:one)

    { nil => false, 0 => false, BigDecimal("0.01") => true, 7_000 => true, -100 => true }.each do |amount, expected|
      budget.expected_income = amount
      assert_equal expected, budget.expects_income?, amount.inspect
    end
  end

  test "surplus_percent is 100 when nothing was expected and income came in" do
    budget = budgets(:one)
    budget.update!(expected_income: 0)
    budget.stubs(:actual_income).returns(BigDecimal("50"))

    assert_equal 100, budget.surplus_percent
  end

  test "income methods with no expected_income and no income show nothing earned" do
    budget = budgets(:one)
    budget.update!(expected_income: nil)
    budget.stubs(:actual_income).returns(BigDecimal("0"))

    assert_equal 0, budget.actual_income_percent
    assert_equal 0, budget.remaining_expected_income
    assert_equal 0, budget.surplus_percent
  end

  test "a household budget bootstrapped for a member reads only the accounts that member can see" do
    family = families(:dylan_family)
    admin = users(:family_admin)
    member = users(:family_member)
    start_date = Date.current.beginning_of_month
    assert_nil Current.user

    bootstrap = ->(user) { Budget.find_or_bootstrap(family, start_date: start_date, user: user) }
    figures = ->(budget) { { cash: budget.available_cash, spending: budget.actual_spending } }
    admin_before = figures.(bootstrap.(admin))
    member_before = figures.(bootstrap.(member))

    new_account = ->(name, balance) do
      Account.create!(family: family, owner: admin, accountable: Depository.new, name: name, status: "active", currency: "USD", balance: balance)
    end
    private_account = new_account.("Admin private savings", 700)
    shared_account = new_account.("Joint savings", 300)
    AccountShare.create!(account: shared_account, user: member, permission: "read_only", include_in_finances: true)
    create_transaction(account: private_account, amount: 400, date: Date.current)
    create_transaction(account: shared_account, amount: 60, date: Date.current)

    refute_includes family.accounts.accessible_by(member), private_account
    refute_includes member.finance_accounts, private_account
    assert_includes family.accounts.accessible_by(member), shared_account
    assert_includes member.finance_accounts, shared_account

    admin_budget = bootstrap.(admin)
    member_budget = bootstrap.(member)

    assert_equal admin_budget.id, member_budget.id
    assert_nil member_budget.user_id

    entries_on = ->(budget, account) { budget.transactions.joins(:entry).where(entries: { account_id: account.id }).count }
    assert_equal [ 1, 1 ], [ entries_on.(admin_budget, private_account), entries_on.(admin_budget, shared_account) ]
    assert_equal [ 0, 1 ], [ entries_on.(member_budget, private_account), entries_on.(member_budget, shared_account) ]

    assert_includes admin_budget.cash_accounts, private_account
    refute_includes member_budget.cash_accounts, private_account
    assert_includes member_budget.cash_accounts, shared_account

    assert_equal 1000, admin_budget.available_cash - admin_before[:cash]
    assert_equal 300, member_budget.available_cash - member_before[:cash]

    assert_equal 460, admin_budget.actual_spending - admin_before[:spending]
    assert_equal 60, member_budget.actual_spending - member_before[:spending]
  end
end
