require "test_helper"

class Assistant::Function::GetBudgetTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @function = Assistant::Function::GetBudget.new(@user)
  end

  test "has correct name" do
    assert_equal "get_budget", @function.name
  end

  test "has a description" do
    assert_not_empty @function.description
  end

  test "is not in strict mode" do
    refute @function.strict_mode?
  end

  test "params_schema declares optional month and prior_months" do
    schema = @function.params_schema
    assert schema[:properties].key?(:month)
    assert schema[:properties].key?(:prior_months)
    assert_empty schema[:required]
  end

  test "returns current month when no month given" do
    result = @function.call({})

    assert_equal @family.currency, result[:currency]
    assert_equal 1, result[:months].length

    month = result[:months].first
    assert month[:is_current]
    assert_equal Date.current.beginning_of_month, month[:period][:start_date]
    assert_equal Date.current.end_of_month, month[:period][:end_date]
  end

  test "returns N+1 months sorted oldest first when prior_months is set" do
    current_start = Date.current.beginning_of_month
    2.times do |i|
      prior_start = current_start << (i + 1)
      Budget.create!(
        family: @family,
        start_date: prior_start,
        end_date: prior_start.end_of_month,
        currency: @family.currency
      )
    end

    result = @function.call("prior_months" => 2)

    assert_equal 3, result[:months].length
    starts = result[:months].map { |m| m[:period][:start_date] }
    assert_equal starts.sort, starts
    assert_equal current_start, starts.last
  end

  test "refreshes global carry before reporting prior months" do
    first = Budget.find_or_bootstrap(@family, start_date: 4.months.ago.to_date)
    first.configure!({ budgeted_spending: 100 }, global_rollover: true)
    second = Budget.find_or_bootstrap(@family, start_date: 3.months.ago.to_date)
    second.configure!({ budgeted_spending: 200 })
    assert_equal 100, second.reload.rolled_over_amount
    first.update!(budgeted_spending: 40)

    result = @function.call("month" => 2.months.ago.strftime("%Y-%m"), "prior_months" => 1)

    historical = result[:months].first
    assert_equal second.to_param, historical[:month]
    expected = Money.new(240, @family.currency).format
    assert_equal expected, historical[:totals][:available_to_allocate]
    assert_equal expected, historical[:totals][:available_to_spend]
  end

  test "refreshes valid history when the target is past the planning horizon" do
    last_month = Date.current.beginning_of_month + 2.years
    first = Budget.find_or_bootstrap(@family, start_date: last_month.prev_month)
    first.configure!({ budgeted_spending: 100 }, global_rollover: true)
    Budget.find_or_bootstrap(@family, start_date: last_month).configure!({ budgeted_spending: 200 })
    first.update!(budgeted_spending: 40)

    result = @function.call("month" => last_month.next_month.strftime("%Y-%m"), "prior_months" => 1)

    assert_equal 1, result[:months].size
    assert_equal Money.new(240, @family.currency).format, result[:months].first[:totals][:available_to_allocate]
  end

  test "does not bootstrap budgets for prior_months that do not exist" do
    initial_count = Budget.count

    result = @function.call("prior_months" => 3)

    assert_equal initial_count, Budget.count, "no prior budgets should be created as a side effect"
    assert_equal 1, result[:months].length
    assert_equal 3, result[:months_unavailable]
  end

  test "clamps prior_months above MAX_PRIOR_MONTHS" do
    result = @function.call("prior_months" => 99)
    considered = result[:months].length + (result[:months_unavailable] || 0)
    assert_operator considered, :<=, Assistant::Function::GetBudget::MAX_PRIOR_MONTHS + 1
  end

  test "accepts YYYY-MM month format" do
    target = Date.current.beginning_of_month << 1
    result = @function.call("month" => target.strftime("%Y-%m"))

    assert_equal 1, result[:months].length
    assert_equal target, result[:months].first[:period][:start_date]
  end

  test "accepts MMM-YYYY month format" do
    target = Date.current.beginning_of_month << 1
    result = @function.call("month" => target.strftime("%b-%Y").downcase)

    assert_equal target, result[:months].first[:period][:start_date]
  end

  test "respects custom month_start_day so slug input roundtrips" do
    @family.update!(month_start_day: 15)
    target = Date.new(Date.current.year, Date.current.month, 15) - 2.months
    slug = target.strftime("%b-%Y").downcase

    result = @function.call("month" => slug)

    assert_equal 1, result[:months].length
    month = result[:months].first
    assert_equal slug, month[:month]
    assert_equal target, month[:period][:start_date]
  end

  test "does not leak another family member's personal budget in trend months" do
    @family.update!(personal_budgets: true)
    prior_start = Date.current.beginning_of_month << 1

    other_budget = Budget.find_or_bootstrap(@family, start_date: prior_start, user: users(:family_member))
    other_bc = other_budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }
    other_bc.update!(budgeted_spending: 12345)

    result = @function.call("prior_months" => 1)

    assert_equal 1, result[:months].length, "another member's personal budget must not surface as a trend month"
    assert_equal 1, result[:months_unavailable]
  end

  # The assistant answers from a job, where Current.user is not set: a prior
  # household month must still count only the accounts the asker can see.
  test "trend months count only the spending on accounts the member can see" do
    prior_start = Date.current.beginning_of_month << 1
    category = @family.categories.create!(name: "Gifts", color: "#123456")
    budget = Budget.find_or_bootstrap(@family, start_date: prior_start)
    budget.budget_categories.find_by!(category: category).update!(budgeted_spending: 500)
    spend = ->(account, amount) do
      account.entries.create!(name: "Gift", date: prior_start + 2.days, amount: amount, currency: "USD",
                              entryable: Transaction.new(category: category))
    end
    spend.call(accounts(:depository), 100) # shared with the member
    spend.call(accounts(:connected), 300)  # not shared

    result = Assistant::Function::GetBudget.new(users(:family_member)).call("prior_months" => 1)

    gifts = result[:months].first[:categories].find { |line| line[:name] == "Gifts" }
    assert_equal "$100.00", gifts[:actual]
    assert_equal "20.0%", gifts[:percent_spent]
  end

  # No target is not a target of nothing, which any income would be over.
  test "a budget with no expected income reports none, and none remaining" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current, user: @user)
    budget.update!(budgeted_spending: 1_500, expected_income: 7_000)
    income = -> { @function.call({})[:months].first[:income] }
    assert_equal "$7,000.00", income.call[:expected_income]

    [ nil, 0 ].each do |none|
      budget.update!(expected_income: none)

      assert_equal [ nil, nil ], income.call.values_at(:expected_income, :remaining_expected_income)
      assert income.call[:actual_income].present?
    end

    budget.update!(expected_income: -100)
    assert_equal "-$100.00", income.call[:expected_income]
  end

  test "raises on invalid month format" do
    assert_raises(Assistant::Error) do
      @function.call("month" => "not-a-month")
    end
  end

  test "rejects month strings with trailing characters" do
    [ "2026-05-01", "2026-05foo", "may-2026foo" ].each do |raw|
      assert_raises(Assistant::Error, "Expected #{raw.inspect} to be rejected") do
        @function.call("month" => raw)
      end
    end
  end

  test "rejects non-string month values" do
    [ 1, [ "2026-05" ], [], {}, :may ].each do |raw|
      assert_raises(Assistant::Error, "Expected #{raw.inspect} to be rejected") do
        @function.call("month" => raw)
      end
    end
  end

  test "nests subcategories under their parent" do
    result = @function.call({})
    categories = result[:months].first[:categories]

    food = categories.find { |c| c[:name] == "Food & Drink" }
    assert food, "Food & Drink parent should be present"
    sub_names = food[:subcategories].map { |s| s[:name] }
    assert_includes sub_names, "Restaurants"
  end

  test "category status reflects over_budget helper" do
    budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
    food_bc = budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }
    food_bc.update!(budgeted_spending: 100)

    BudgetCategory.any_instance.stubs(:actual_spending).returns(150)

    result = @function.call({})
    food = result[:months].first[:categories].find { |c| c[:name] == "Food & Drink" }
    assert_equal "over_budget", food[:status]
  end

  test "category status is near_limit when spending outside bills fills the line" do
    assert_equal "near_limit", food_status(spent: 95, bills_paid: 0)
  end

  # Bills paid early fill the line without using anything up.
  test "category status is on_track when bills fill the line" do
    assert_equal "on_track", food_status(spent: 95, bills_paid: 95)
  end

  test "suggested_daily_spending omitted on non-current months" do
    target = Date.current.beginning_of_month << 1
    result = @function.call("month" => target.strftime("%Y-%m"))
    past = result[:months].first

    refute past[:is_current]
    past[:categories].each do |cat|
      refute cat.key?(:suggested_daily_spending), "Past months should not include suggested_daily_spending"
      cat[:subcategories].each do |sub|
        refute sub.key?(:suggested_daily_spending), "Past month subcategories should not include suggested_daily_spending"
      end
    end
  end

  test "includes color on parent categories" do
    result = @function.call({})
    result[:months].first[:categories].each do |cat|
      assert cat.key?(:color), "Each parent category should expose a color"
    end
  end

  test "totals expose budget pacing fields" do
    result = @function.call({})
    totals = result[:months].first[:totals]

    %i[budgeted_spending allocated_spending available_to_allocate actual_spending
       available_to_spend percent_of_budget_spent overage_percent].each do |key|
      assert totals.key?(key), "totals should include #{key}"
    end
  end

  test "each month uses its own currency when a family changes currency" do
    prior = initialized_budget(Date.current.beginning_of_month << 3)
    prior.configure!({}, global_rollover: true)
    historical = initialized_budget(prior.start_date.next_month)
    @family.update!(currency: "EUR")
    target = initialized_budget(historical.start_date.next_month)

    result = @function.call("month" => target.to_param, "prior_months" => 1)
    old_month, new_month = result[:months]

    assert_equal "USD", old_month[:currency]
    assert_equal Money.new(1000, "USD").format, old_month[:totals][:rolled_over_amount]
    assert_equal "EUR", new_month[:currency]
    assert_equal Money.new(0, "EUR").format, new_month[:totals][:rolled_over_amount]
    assert_equal Money.new(1000, "EUR").format, new_month[:totals][:available_to_spend]
  end

  test "reports the active rollover mode and restores saved category choices" do
    category = @family.categories.create!(name: "Gifts", color: "#123456")
    prior = initialized_budget(Date.current.beginning_of_month << 3)
    current = initialized_budget(Date.current.beginning_of_month << 2)
    [ prior, current ].each do |budget|
      budget.budget_categories.find_by!(category: category).update!(budgeted_spending: 200, rollover_enabled: true)
    end
    month = -> { @function.call("month" => current.to_param)[:months].first }
    gifts = ->(data) { data[:categories].find { |line| line[:name] == "Gifts" } }

    prior.configure!({}, global_rollover: true)
    pooled = month.call
    assert_equal "global", pooled[:rollover_mode]
    assert_equal Money.new(1000, @family.currency).format, pooled[:totals][:rolled_over_amount]
    assert_not gifts.call(pooled).key?(:rollover_enabled)
    assert_not gifts.call(pooled).key?(:rolled_over_amount)

    prior.configure!({}, global_rollover: false)
    restored = month.call
    assert_equal "category", restored[:rollover_mode]
    assert_equal "$0.00", restored[:totals][:rolled_over_amount]
    assert gifts.call(restored)[:rollover_enabled]
    assert_equal "$200.00", gifts.call(restored)[:rolled_over_amount]
  end

  test "reports rollover and the carried amount on a line that rolls over" do
    category = @family.categories.create!(name: "Gifts", color: "#123456")
    prior = initialized_budget(Date.current.beginning_of_month << 1)
    prior.budget_categories.find_by!(category: category).update!(budgeted_spending: 200, rollover_enabled: true)
    current = initialized_budget(Date.current.beginning_of_month)
    current.budget_categories.find_by!(category: category).update!(budgeted_spending: 100, rollover_enabled: true)

    gifts = current_month_line("Gifts")

    assert_equal true, gifts[:rollover_enabled]
    assert_equal "$200.00", gifts[:rolled_over_amount]
    assert_equal "$100.00", gifts[:budgeted]
    assert_equal "$300.00", gifts[:available]
  end

  test "leaves the rollover keys off lines that do not roll over or have nothing carried in" do
    category = @family.categories.create!(name: "Gifts", color: "#123456")
    current = initialized_budget(Date.current.beginning_of_month)
    current.budget_categories.find_by!(category: category).update!(budgeted_spending: 100, rollover_enabled: true)

    gifts = current_month_line("Gifts")
    assert_equal true, gifts[:rollover_enabled]
    assert_not gifts.key?(:rolled_over_amount), "nothing was carried into the first month"

    food = current_month_line("Food & Drink")
    assert_not food.key?(:rollover_enabled)
    assert_not food.key?(:rolled_over_amount)
  end

  test "a subcategory with its own budget reports its carry, and its parent line includes it" do
    parent = @family.categories.create!(name: "Home", color: "#123456")
    child = @family.categories.create!(name: "Repairs", parent: parent)
    prior = initialized_budget(Date.current.beginning_of_month << 1)
    prior.budget_categories.find_by!(category: parent).update!(budgeted_spending: 80)
    prior.budget_categories.find_by!(category: child).update!(budgeted_spending: 80, rollover_enabled: true)
    current = initialized_budget(Date.current.beginning_of_month)
    current.budget_categories.find_by!(category: parent).update!(budgeted_spending: 100)
    current.budget_categories.find_by!(category: child).update!(budgeted_spending: 100, rollover_enabled: true)

    home = current_month_line("Home")
    repairs = home[:subcategories].find { |line| line[:name] == "Repairs" }

    assert_equal true, repairs[:rollover_enabled]
    assert_equal "$80.00", repairs[:rolled_over_amount]
    assert_not home.key?(:rollover_enabled)
    assert_equal "$80.00", home[:rolled_over_amount]
  end

  private
    # Only months with a total budget take part in rollover.
    def initialized_budget(start_date)
      Budget.find_or_bootstrap(@family, start_date: start_date).tap { |budget| budget.update!(budgeted_spending: 1000) }
    end

    def current_month_line(name)
      @function.call({})[:months].first[:categories].find { |line| line[:name] == name }
    end

    def food_status(spent:, bills_paid:)
      budget = Budget.find_or_bootstrap(@family, start_date: Date.current.beginning_of_month, user: @user)
      budget.budget_categories.find { |bc| bc.category == categories(:food_and_drink) }.update!(budgeted_spending: 100)
      BudgetCategory.any_instance.stubs(:actual_spending).returns(spent)
      BudgetCategory.any_instance.stubs(:bills_paid).returns(bills_paid)

      @function.call({})[:months].first[:categories].find { |c| c[:name] == "Food & Drink" }[:status]
    end
end
