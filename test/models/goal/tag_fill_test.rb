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

  test "counts tagged deposits less tagged expenses, on the linked account only" do
    deposit 300
    deposit 200
    deposit 50, tags: []
    deposit 70, account: create_account("Elsewhere", 1_000)
    spend 40
    spend 25, tags: []
    spend 30, account: create_account("Card", 0)

    assert_equal 460, balance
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

  test "a tagged expense counts as spent on the goal" do
    @goal.update!(target_amount: 500)
    deposit 300
    entry = spend(120)

    goal = Goal.find(@goal.id)
    assert_equal [ 180, 120, 300, 200, 60 ],
                 [ goal.current_balance, goal.total_consumed_amount, goal.progress_amount, goal.remaining_amount, goal.progress_percent ]

    entry.destroy!
    assert_equal [ 300, 0 ], Goal.find(@goal.id).then { |fresh| [ fresh.current_balance, fresh.total_consumed_amount ] }
  end

  test "expenses past the deposits were paid with other money" do
    deposit 300
    spend 500

    assert_equal [ 0, 300 ], Goal.find(@goal.id).then { |goal| [ goal.current_balance, goal.total_consumed_amount ] }
  end

  test "an expense draws a reserve down and is not progress" do
    @goal.update!(kind: "maintained", target_amount: 300)
    deposit 300
    spend 100

    assert_equal [ 200, 0, 100 ], Goal.find(@goal.id).then { |goal| [ goal.current_balance, goal.total_consumed_amount, goal.remaining_amount ] }
  end

  test "a spend is not recorded beside the tagged expenses" do
    deposit 300

    error = assert_raises(Goal::ConsumptionRefused) { @goal.consume!(100) }
    assert_equal :tag_filled, error.reason
    assert_empty Goal::WithdrawalDetector.new(@goal).unattributed_outflows
  end

  test "a spend from another account leaves room for the tagged expenses" do
    other = create_account("Elsewhere", 1_000)
    @goal.goal_accounts.create!(account: other, allocated_amount: 400)
    @goal.update!(target_amount: 500)
    deposit 300
    spend 200

    error = assert_raises(Goal::ConsumptionRefused) { Goal.find(@goal.id).consume!(301, account: other) }
    assert_equal :exceeds_target, error.reason
    Goal.find(@goal.id).consume!(300, account: other)
    assert_equal 500, Goal.find(@goal.id).total_consumed_amount
  end

  test "a spend locks the account's claims before any row" do
    rest = create_goal("Rest")
    locks = capture_sql { rest.consume!(100) }.grep(/pg_advisory_xact_lock|FOR UPDATE/)

    assert_match "pg_advisory_xact_lock", locks.first
  end

  test "deposits and expenses follow the account into another currency" do
    store_rate "USD", "EUR", 0.5
    deposit 100
    spend 20
    @account.update!(currency: "EUR")

    fill = Goal::TagFill.for_links(GoalAccount.where(id: @link.id))[@link.id]
    assert_equal [ 40, 10 ], [ fill.amount, fill.spent ]
  end

  test "completing the goal freezes what was spent" do
    @goal.update!(target_amount: 500)
    deposit 300
    spend 100
    goal = Goal.find(@goal.id)
    assert goal.complete!

    spend 200
    goal = Goal.find(@goal.id)
    assert_equal [ 200, 100, 300 ], [ goal.current_balance, goal.total_consumed_amount, goal.progress_amount ]

    assert goal.reopen!
    assert_equal [ 0, 300 ], Goal.find(@goal.id).then { |fresh| [ fresh.current_balance, fresh.total_consumed_amount ] }
  end

  test "a family page reads every fill in one query, and every pace in another" do
    deposit 100
    3.times { |i| create_goal("Filled #{i}", fill_tag: @family.tags.create!(name: "Fill #{i}")) }

    queries = capture_sql { Goal.prepared_for(@family).each(&:current_balance) }
    assert_equal 2, queries.count { |sql| sql.include?("INNER JOIN taggings") }
  end

  test "pace counts the tagged deposits only" do
    @goal.update!(target_amount: 1_200, target_date: 3.months.from_now.to_date)
    deposit 9_000, tags: []
    assert_equal [ 0, :behind ], Goal.find(@goal.id).then { |goal| [ goal.pace, goal.status ] }

    deposit 900
    deposit 500, date: 100.days.ago.to_date
    spend 300
    assert_equal 300, Goal.find(@goal.id).pace
    assert_equal 300, Goal.prepared_for(@family, scope: @family.goals.where(id: @goal.id)).sole.pace
  end

  test "pace adds the tagged deposits of one account to the net inflow of another" do
    other = create_account("Elsewhere", 1_000)
    @goal.goal_accounts.create!(account: other)
    deposit 300
    deposit 600, account: other, tags: []

    assert_equal 300, Goal.find(@goal.id).pace
  end

  test "a spend from the rest of the account waits for the rate of another goal's deposits" do
    rest = create_goal("Rest")
    @account.update!(balance: 1_000)
    without_rates
    deposit 800, currency: "GBP"

    error = assert_raises(Goal::ConsumptionRefused) { Goal.find(rest.id).consume!(600) }
    assert_equal :missing_exchange_rate, error.reason
    assert_equal 0, rest.reload.consumed_amount

    ExchangeRate.stubs(:find_or_fetch_rate).returns(ExchangeRate.new(rate: 1))
    assert_equal :exceeds_earmark, assert_raises(Goal::ConsumptionRefused) { Goal.find(rest.id).consume!(600) }.reason
    Goal.find(rest.id).consume!(200)
    assert_equal 200, rest.reload.consumed_amount
  end

  test "deleting the tag keeps the amount as a fixed one and what was spent" do
    @goal.update!(target_amount: 500)
    deposit 300
    spend 100
    @tag.destroy!

    @link.reload
    assert_nil @link.fill_tag_id
    assert_equal 200, @link.allocated_amount
    assert_equal [ 200, 100, 300 ], Goal.find(@goal.id).then { |goal| [ goal.current_balance, goal.total_consumed_amount, goal.progress_amount ] }
  end

  test "what is kept of a deleted tag's expenses stays within the target" do
    @goal.update!(target_amount: 100)
    deposit 300
    spend 200
    @tag.destroy!

    assert_equal 100, @goal.reload.consumed_amount
    assert @goal.update(name: "Renamed")
  end

  test "deleting the tag locks the account's claims, then the goals, then the links" do
    deposit 300
    locks = capture_sql { @tag.destroy! }.grep(/pg_advisory_xact_lock|FOR UPDATE/)

    assert_match "pg_advisory_xact_lock", locks.first
    assert_operator locks.index { |sql| sql.start_with?('SELECT "goals"') }, :<, locks.index { |sql| sql.start_with?('SELECT "goal_accounts"') }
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

  test "picking another tag and coming back counts the same spending" do
    deposit 300
    spend 100
    other = @family.tags.create!(name: "Other")
    deposit 50, tags: [ other ]

    @link.update!(fill_tag: other)
    assert_equal [ 50, 0 ], Goal.find(@goal.id).then { |goal| [ goal.current_balance, goal.total_consumed_amount ] }

    @link.update!(fill_tag: @tag)
    assert_equal [ 200, 100 ], Goal.find(@goal.id).then { |goal| [ goal.current_balance, goal.total_consumed_amount ] }
  end

  test "clearing the tag checks the assumed return again" do
    Goal.stubs(:balance_pace_for).returns({ balance: { @account.id => { market_flows: 0.to_d } }, dormant: Set.new })
    @goal.update!(target_amount: 9_000, target_date: 1.year.from_now.to_date, expected_annual_return: 0.05)

    @goal.goal_accounts.to_a.sole.assign_attributes(fill_tag: nil, allocated_amount: 100)
    assert_not @goal.save
    assert @goal.errors.added?(:expected_annual_return, :growth_in_balance_trend)
  end

  test "a tag fills one goal per account" do
    error = assert_raises(ActiveRecord::RecordInvalid) { create_goal("Second", fill_tag: @tag) }
    assert_match "Holiday fund", error.message
    assert_match @goal.name, error.message

    second = create_goal("Second", allocated_amount: 10)
    assert_not second.goal_accounts.first.update(fill_tag: @tag)

    other_account = create_account("Elsewhere", 1_000)
    assert @family.goals.create!(name: "Third", currency: "USD") { |goal| goal.goal_accounts.build(account: other_account, fill_tag: @tag) }
    assert @goal.reload.update!(name: "Renamed")
  end

  test "a released goal leaves its tag to another and is not restored over it" do
    %i[archive! complete!].zip(%i[unarchive! reopen!]).each do |release, restore|
      assert @goal.reload.public_send(release)
      second = create_goal("Second", fill_tag: @tag)

      assert_not @goal.reload.public_send(restore)
      assert_match "Second", @goal.errors.full_messages.to_sentence

      second.destroy!
      assert @goal.reload.public_send(restore), @goal.errors.full_messages.to_sentence
    end
  end

  test "a tag is not replaced by one filling another goal from the same account" do
    replacement = @family.tags.create!(name: "Travel")
    entry = deposit(300)
    second = create_goal("Second", fill_tag: replacement)

    assert_raises(ActiveRecord::RecordNotDestroyed) { @tag.replace_and_destroy!(replacement) }
    assert_match "Second", @tag.errors.full_messages.to_sentence
    assert_equal @tag, @link.reload.fill_tag
    assert_equal [ @tag ], entry.entryable.reload.tags.to_a

    second.archive!
    @tag.replace_and_destroy!(replacement)
    assert_equal replacement, @link.reload.fill_tag
  end

  test "a deposit with two tags counts for the goal of each" do
    other = @family.tags.create!(name: "Other")
    deposit 300, tags: [ @tag, other ]
    second = create_goal("Second", fill_tag: other)

    assert_equal [ 300, 300 ], [ @goal, second ].map { |goal| Goal.find(goal.id).current_balance }
  end

  test "reads the rates of a long history in one query" do
    dates = (1..12).map { |i| (i * 10).days.ago.to_date }
    # Stored up to five days before the deposit, as for a weekend.
    dates.each_with_index { |date, i| ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: date - (i % 6), rate: i + 1) }
    dates.each { |date| deposit 1, currency: "EUR", date: date }

    queries = capture_sql { assert_equal 78, Goal::TagFill.preview([ @account ])[@account.id][@tag.id].amount }
    assert_equal 1, queries.count { |sql| sql.include?('FROM "exchange_rates"') }

    dates.each { |date| deposit 1, currency: "GBP", date: date }
    Current.defer_exchange_rates = true
    queries = capture_sql { assert_equal 78, balance }
    assert_operator queries.count { |sql| sql.include?('FROM "exchange_rates"') }, :<=, 2
    assert Goal.find(@goal.id).tap(&:current_balance).currency_conversion_incomplete?
  end

  test "refuses another family's tag" do
    @link.fill_tag = families(:empty).tags.create!(name: "Theirs")

    assert_not @link.valid?
    assert @link.errors.added?(:fill_tag, :must_belong_to_family)
  end

  test "preview lists what each tag would fill on each account" do
    without_rates
    deposit 300
    spend 120
    deposit 100, currency: "GBP"

    fill = Goal::TagFill::Amount.new(deposited: 300, withdrawn: 120, missing_currencies: [ "GBP" ])
    assert_equal({ @account.id => { @tag.id => fill } }, Goal::TagFill.preview([ @account ]))
  end

  private
    def without_rates = ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    def balance = Goal.find(@goal.id).current_balance

    def deposit(amount, account: @account, tags: [ @tag ], **options)
      create_transaction(account: account, amount: -amount, tags: tags, **options)
    end

    def spend(amount, account: @account, tags: [ @tag ], **options)
      create_transaction(account: account, amount: amount, tags: tags, **options)
    end

    def store_rate(from, to, rate, date: Date.current)
      ExchangeRate.create!(from_currency: from, to_currency: to, date: date, rate: rate)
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
