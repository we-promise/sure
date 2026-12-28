require "test_helper"

class IncomeStatement::ExpenseCategoryFilterTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)
    @checking = @family.accounts.create! name: "Checking", currency: @family.currency, balance: 5000, accountable: Depository.new
    @period = Period.custom(start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 30))

    @food = @family.categories.create! name: "Food"
    @groceries = @family.categories.create! name: "Groceries", parent: @food
    @dining = @family.categories.create! name: "Dining", parent: @food
    @rent = @family.categories.create! name: "Rent"
    @unused = @family.categories.create! name: "Unused"

    create_transaction(account: @checking, amount: 40, date: Date.new(2026, 6, 10), category: @groceries)
    create_transaction(account: @checking, amount: 900, date: Date.new(2026, 6, 1), category: @rent)
    create_transaction(account: @checking, amount: 5, date: Date.new(2026, 6, 2))
  end

  test "offers every group with spending whole, Uncategorized first, all checked when nothing is hidden" do
    filter = build_filter([])

    assert_equal [ Category::UNCATEGORIZED_FILTER_VALUE, @food.id, @dining.id, @groceries.id, @rent.id ], filter.options.map(&:value)
    assert filter.options.all?(&:checked)
    assert_nil filter.category_ids
    assert_equal 0, filter.hidden_count
  end

  test "hiding a category keeps every other one, with spending or not" do
    filter = build_filter([ @rent.id ])

    assert_equal [ @rent.id ], unchecked(filter)
    assert_equal [ Category::UNCATEGORIZED_FILTER_VALUE, @food.id, @groceries.id, @dining.id, @unused.id ].to_set, filter.category_ids.to_set
    assert_equal 1, filter.hidden_count
  end

  test "the subcategories in use are the checked ones with a transaction in the period, refunds included" do
    refunded, elsewhere = [ "Refunded", "Elsewhere" ].map { |name| @family.categories.create!(name: name, parent: @food) }
    create_transaction(account: @checking, amount: -20, date: Date.new(2026, 6, 30), category: refunded)
    create_transaction(account: @checking, amount: 20, date: Date.new(2026, 7, 1), category: elsewhere)
    create_transaction(account: @checking, amount: 30, date: Date.new(2026, 6, 5), category: @dining)

    filter = build_filter([ @dining.id ])
    assert_equal [ "Groceries", "Refunded" ], filter.subcategory_names_in_use(@food, period: @period, account_ids: nil)
    assert_equal [ "Groceries", "Refunded" ], filter.subcategory_names_in_use(@food, period: @period, account_ids: [ @checking.id ])
    assert_empty filter.subcategory_names_in_use(@food, period: @period, account_ids: [])
  end

  test "hiding a subcategory unchecks its parent but not its siblings" do
    filter = build_filter([ @groceries.id ])

    assert_equal [ @food.id, @groceries.id ].to_set, unchecked(filter).to_set
    assert_includes filter.category_ids, @dining.id
    assert_not_includes filter.category_ids, @food.id
    assert_equal 1, filter.hidden_count
  end

  test "hiding a parent hides its subcategories, including one added later" do
    @family.categories.create! name: "Snacks", parent: @food
    filter = build_filter([ @food.id ])

    assert_equal 4, unchecked(filter).size
    assert_equal 3, filter.hidden_count, "counted as its subcategories"
    assert_equal [ Category::UNCATEGORIZED_FILTER_VALUE, @rent.id, @unused.id ].to_set, filter.category_ids.to_set
  end

  test "the hidden count includes a parent's own spending, which goes with its subcategory" do
    create_transaction(account: @checking, amount: 7, date: Date.new(2026, 6, 3), category: @food)
    assert_equal 2, build_filter([ @groceries.id ]).hidden_count
  end

  test "a category added later is shown" do
    added = @family.categories.create! name: "Added"
    assert_includes build_filter([ @rent.id ]).category_ids, added.id
  end

  test "a hidden category with no spending is still listed, so it can be shown again" do
    assert_equal [ @unused.id ], unchecked(build_filter([ @unused.id ]))

    filter = IncomeStatement::ExpenseCategoryFilter.new(@family, used_ids: [], hidden_ids: [ Category::UNCATEGORIZED_FILTER_VALUE ])
    assert_equal [ Category::UNCATEGORIZED_FILTER_VALUE ], filter.options.map(&:value)
  end

  test "hiding everything leaves nothing, rather than everything" do
    filter = build_filter([ Category::UNCATEGORIZED_FILTER_VALUE, @food.id, @rent.id, @unused.id ])
    assert_equal [], filter.category_ids
  end

  test "ignores ids that aren't the family's" do
    assert_nil build_filter([ SecureRandom.uuid ]).category_ids
  end

  private
    def build_filter(hidden_ids)
      IncomeStatement::ExpenseCategoryFilter.new(@family, used_ids: IncomeStatement.new(@family).daily_expense_category_ids(period: @period), hidden_ids: hidden_ids)
    end

    def unchecked(filter)
      filter.options.reject(&:checked).map(&:value)
    end
end
