require "test_helper"

class Goal::TagFillTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @tag = @family.tags.create!(name: "Holiday fund")
    @account = create_account("Pocket money", 5_000)
    @goal = @family.goals.create!(name: "Holiday", currency: "USD") do |goal|
      goal.goal_accounts.build(account: @account, fill_tag: @tag)
    end
    @link = @goal.goal_accounts.sole
  end

  test "counts tagged deposits on the linked account only" do
    deposit 300
    deposit 200
    deposit 50, tags: []
    deposit 70, account: create_account("Elsewhere", 1_000)
    create_transaction(account: @account, amount: 40, tags: [ @tag ])

    assert_equal 500, balance
  end

  test "follows an edited amount, a removed tag and a deleted transaction without a callback" do
    entry = deposit(300)
    other = deposit(100)
    entry.update!(amount: -450)
    assert_equal 550, balance

    entry.entryable.update!(tags: [])
    assert_equal 100, balance

    other.destroy!
    assert_equal 0, balance
  end

  test "counts the parts of a split deposit, never the parent as well" do
    entry = deposit(1_000)
    entry.split!([ { name: "Kept", amount: -600, category_id: nil }, { name: "Other", amount: -400, category_id: nil } ])
    entry.child_entries.find_by!(name: "Kept").entryable.update!(tags: [ @tag ])
    entry.child_entries.find_by!(name: "Other").entryable.update!(tags: [])

    assert_equal 600, balance
  end

  test "leaves out excluded, pending and future deposits" do
    deposit(100).update!(excluded: true)
    deposit(100).entryable.update!(extra: { "plaid" => { "pending" => true } })
    deposit(100).update!(date: 3.days.from_now.to_date)

    assert_equal 0, balance
  end

  test "converts a deposit in another currency and reports one it cannot convert" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.5)
    ExchangeRate.stubs(:find_or_fetch_rate).with { |args| args[:from] == "EUR" }.returns(ExchangeRate.new(rate: 1.5))
    ExchangeRate.stubs(:find_or_fetch_rate).with { |args| args[:from] == "GBP" }.returns(nil)
    deposit 100, currency: "EUR"
    deposit 100, currency: "GBP"

    goal = Goal.find(@goal.id)
    assert_equal 150, goal.current_balance
    assert goal.currency_conversion_incomplete?
  end

  test "converts a deposit at its date, as the account's balance does" do
    travel_to Date.new(2026, 6, 30)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 20.days.ago.to_date, rate: 1.2)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 2)
    deposit 100, currency: "EUR", date: 20.days.ago.to_date

    assert_equal 120, balance
  end

  test "a deposit's own exchange rate wins and needs no stored one" do
    without_rates
    deposit 100, currency: "EUR", entryable: Transaction.new(tags: [ @tag ], exchange_rate: 1.5)
    deposit 100, currency: "EUR", entryable: Transaction.new(tags: [ @tag ], exchange_rate: 1.1)

    goal = Goal.find(@goal.id)
    assert_equal 260, goal.current_balance
    assert_empty Goal::TagFill.for_links(GoalAccount.where(id: @link.id))[@link.id].missing_currencies
    assert goal.complete!
    assert_equal 260, goal.reload.completed_amount
  end

  test "a goal taking the rest of the account reports a rate missing from another goal's fill" do
    without_rates
    deposit 100, currency: "GBP", date: 100.days.ago.to_date
    whole = Goal.find(create_goal("Rest").id)

    assert_equal 5_000, whole.current_balance
    assert whole.currency_conversion_incomplete?
    assert_equal [ "GBP" ], whole.missing_exchange_rate_currencies.to_a
  end

  test "shares one account with fixed and whole-account goals" do
    deposit 1_000
    fixed = create_goal("Fixed", allocated_amount: 500)
    whole = create_goal("Rest")

    assert_equal 1_500, @account.goal_earmarked_total
    assert_equal 3_500, @account.free_to_earmark
    assert_equal [ 1_000, 500, 3_500 ], [ @goal, fixed, whole ].map { |goal| Goal.find(goal.id).current_balance }
  end

  test "is scaled down with the others when the account holds less" do
    deposit 6_000
    create_goal("Fixed", allocated_amount: 4_000)

    assert_equal 3_000, balance
  end

  test "an archived goal still reads its own fill" do
    deposit 300
    @goal.archive!

    assert_equal 300, balance
  end

  test "a spend comes off the fill and cannot exceed it" do
    deposit 300
    @goal.consume!(120)
    assert_equal 180, balance
    assert_equal 120, @goal.reload.consumed_amount

    error = assert_raises(Goal::ConsumptionRefused) { @goal.consume!(181) }
    assert_equal :exceeds_earmark, error.reason
  end

  test "a family page reads every fill in one query" do
    deposit 100
    3.times { |i| create_goal("Filled #{i}", fill_tag: @tag) }

    queries = capture_sql { Goal.prepared_for(@family).each(&:current_balance) }
    assert_equal 1, queries.count { |sql| sql.include?("INNER JOIN taggings") }
  end

  test "deleting the tag keeps the amount as a fixed one" do
    deposit 300
    @goal.consume!(100)
    @tag.destroy!

    @link.reload
    assert_nil @link.fill_tag_id
    assert_equal 200, @link.allocated_amount
    assert_equal 200, balance
  end

  test "a spend recorded while the tag is being deleted is not lost" do
    deposit 300
    # Commits just before the deletion takes its lock on the link.
    GoalAccount.where(id: @link.id).update_all(fill_released_amount: 100)
    @tag.filled_goal_accounts.load
    locked = capture_sql { @tag.destroy! }

    lock = locked.index { |sql| sql.include?("goal_accounts") && sql.include?("FOR UPDATE") }
    read = locked.index { |sql| sql.include?("INNER JOIN taggings") }
    assert lock && read && lock < read, "the fill was read before its link was locked"
    assert_equal 200, @link.reload.allocated_amount
  end

  test "a tag is not deleted while one of its deposits cannot be converted" do
    without_rates
    deposit 300
    deposit 100, currency: "GBP"

    assert_not @tag.destroy
    assert @tag.errors.added?(:base, :missing_exchange_rate, currencies: "GBP")
    assert_equal @tag, @link.reload.fill_tag

    replacement = @family.tags.create!(name: "Travel")
    @tag.replace_and_destroy!(replacement)
    assert_equal replacement, @link.reload.fill_tag
  end

  test "a missing rate does not stop the family from being deleted" do
    without_rates
    deposit 100, currency: "GBP"
    @tag.stubs(:destroyed_by_association).returns(Family.reflect_on_association(:tags))

    assert @tag.destroy
  end

  test "a goal is not completed on a partial fill" do
    without_rates
    deposit 300
    deposit 100, currency: "GBP"
    whole = create_goal("Rest")

    [ @goal, whole ].each do |goal|
      goal = Goal.find(goal.id)
      assert_not goal.complete!
      assert goal.errors.added?(:base, :missing_exchange_rate)
      assert_nil goal.reload.completed_amount
    end
  end

  test "a spend past a partial fill names the missing rate" do
    without_rates
    deposit 100, currency: "GBP"

    error = assert_raises(Goal::ConsumptionRefused) { @goal.consume!(50) }
    assert_equal :missing_exchange_rate, error.reason
  end

  test "replacing the tag moves the goal to the replacement" do
    deposit 300
    replacement = @family.tags.create!(name: "Travel")
    @tag.replace_and_destroy!(replacement)

    assert_equal replacement, @link.reload.fill_tag
    assert_equal 300, balance
  end

  test "a tag cleared by the database leaves no whole-account claim" do
    Tag.where(id: @tag.id).delete_all

    assert_not @link.reload.whole_account?
    assert_equal 0, balance
  end

  test "picking another tag forgets what was spent under the previous one" do
    deposit 300
    @goal.consume!(100)
    other = @family.tags.create!(name: "Other")
    deposit 50, tags: [ other ]
    @link.reload.update!(fill_tag: other)

    assert_equal 50, balance
  end

  test "refuses another family's tag" do
    @link.fill_tag = families(:empty).tags.create!(name: "Theirs")

    assert_not @link.valid?
    assert @link.errors.added?(:fill_tag, :must_belong_to_family)
  end

  test "preview lists what each tag would fill on each account" do
    deposit 300

    assert_equal({ @account.id => { @tag.id => 300 } }, Goal::TagFill.preview([ @account ]))
  end

  private
    def without_rates = ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    def balance = Goal.find(@goal.id).current_balance

    def deposit(amount, account: @account, tags: [ @tag ], **options)
      create_transaction(account: account, amount: -amount, tags: tags, **options)
    end

    def create_account(name, balance)
      Account.create!(family: @family, accountable: Depository.new, name: name, currency: "USD", balance: balance)
    end

    def create_goal(name, **link)
      @family.goals.create!(name: name, target_amount: 9_000, currency: "USD") { |goal| goal.goal_accounts.build(account: @account, **link) }
    end

    def capture_sql(&block)
      queries = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { queries << payload[:sql] }, "sql.active_record", &block)
      queries
    end
end
