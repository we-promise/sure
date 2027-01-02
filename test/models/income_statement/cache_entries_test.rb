require "test_helper"

# New figures replace a family's cached ones in place, and never cross between
# users who may see different accounts.
class IncomeStatement::CacheEntriesTest < ActiveSupport::TestCase
  include EntriesTestHelper, CacheEntriesTestHelper

  CACHES = %i[
    daily_series daily_by_category family_stats category_stats
    period_totals all_totals scoped_totals tagged_totals bill_totals monthly_totals
  ].freeze
  # These take a period; the stats cover the whole history.
  PERIOD_CACHES = CACHES - %i[family_stats category_stats]

  setup do
    # Ahead of every fixture's timestamps, so each change is the newest. Mid
    # month, so tomorrow falls in the month being read.
    travel_to (Date.current.next_month.beginning_of_month + 14).to_time(:utc) + 12.hours
    ExchangeRate.delete_all

    @family = families(:empty)
    @owner = users(:empty)
    @member = users(:new_email)
    @month = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    @food = @family.categories.create!(name: "Food")
    @tag = @family.tags.create!(name: "Trip")
    @other_tag = @family.tags.create!(name: "Work")

    @own = create_account("Own")
    @shared = create_account("Shared")
    @also_shared = create_account("Also shared")
    AccountShare.where(user: @member).delete_all
    @older_share = @shared.account_shares.create!(user: @member, permission: "read_only")
    later { @also_shared.account_shares.create!(user: @member, permission: "read_only") }

    spend(@own, 1000)
    spend(@shared, 200)
    spend(@also_shared, 30)
    spend(@own, 7, currency: "EUR")
    # Counts from tomorrow on.
    spend(@own, 5000, date: Date.current + 1)
    later
  end

  # Read one at a time, two figures that wrongly shared an entry would each
  # look right.
  test "figures read side by side keep to their own entries" do
    create_transaction(account: @own, amount: 400, category: @food)
    figures = [
      *CACHES.map { |name| reader(name) },
      -> { statement(@owner).expense_totals(period: @month, tag_ids: [ @tag.id ]).total },
      -> { statement(@owner).income_totals(period: @month, tag_ids: [ @other_tag.id ]).total }
    ]
    figures.each(&:call)

    assert_served_from_cache -> { figures.map(&:call) }
    assert_fresh -> { figures.map(&:call) }
  end

  CACHES.each do |name|
    test "#{name}: an unchanged family is served from the cache" do
      assert_served_from_cache reader(name)
    end

    test "#{name}: a data change shows without adding an entry" do
      assert_replaced_in_place(reader(name)) { later { spend(@own, 50) } }
    end

    test "#{name}: a new exchange rate shows without adding an entry" do
      assert_replaced_in_place(reader(name)) do
        later { ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 2) }
      end
    end

    test "#{name}: a new day shows without adding an entry" do
      assert_replaced_in_place(reader(name)) { later(1.day) }
    end

    test "#{name}: a family that has never synced refreshes after its first sync" do
      @family.update_columns(latest_sync_completed_at: nil, latest_sync_activity_at: nil)

      assert_replaced_in_place(reader(name)) do
        later do
          spend(@own, 50)
          @family.reload.touch(:latest_sync_completed_at, :latest_sync_activity_at)
        end
      end
    end

    test "#{name}: users who see different accounts never share an entry" do
      owner = reader(name, user: @owner).call
      owner_keys = cache_keys
      member = reader(name, user: @member).call

      assert_not_equal owner, member
      assert_equal owner_keys.size * 2, cache_keys.size
      assert_equal uncached { reader(name, user: @owner).call }, reader(name, user: @owner).call
      assert_equal uncached { reader(name, user: @member).call }, reader(name, user: @member).call
    end

    test "#{name}: removing the older of two shares takes effect at once" do
      read = reader(name, user: @member)
      before = read.call
      @older_share.destroy!

      assert_not_equal before, read.call
      assert_fresh read
    end

    test "#{name}: each currency has its own entry" do
      reader(name).call
      @family.update_columns(currency: "EUR")

      assert_difference(-> { cache_keys.size }, 1) { assert_fresh reader(name) }
    end

    test "#{name}: a slower reader from before a change only costs a rebuild" do
      slow = statement(@owner).tap { |s| s.send(:cache_freshness_key) }
      later { spend(@own, 50) }
      reader(name).call
      keys = cache_keys
      reader(name, statement: slow).call

      assert_fresh reader(name)
      assert_equal keys, cache_keys
    end
  end

  PERIOD_CACHES.each do |name|
    test "#{name}: each period has its own entry" do
      reader(name).call
      shorter = Period.custom(start_date: @month.start_date, end_date: @month.end_date - 1)

      assert_difference(-> { cache_keys.size }, 1) { assert_fresh reader(name, period: shorter) }
    end
  end

  %i[family_stats category_stats].each do |name|
    test "#{name}: each interval has its own entry" do
      reader(name).call

      assert_difference(-> { cache_keys.size }, 1) { assert_fresh reader(name, interval: "week") }
    end
  end

  test "family_stats: each exclusion and date range has its own entry" do
    [
      {}, { excluding_kinds: %w[investment_contribution] }, { period: @month },
      { excluding_entries: { @own.entries.find_by!(amount: 1000).id => 1 } }
    ].each do |options|
      read = -> { statement(@owner).median_expense(interval: "month", **options) }
      assert_difference(-> { cache_keys.size }, 1, options) { assert_fresh read }
    end
  end

  test "tags and accounts narrow totals into entries of their own, whatever their order" do
    filters = [
      {}, { tag_ids: [ @tag.id ] }, { tag_ids: [ @other_tag.id ] }, { tag_ids: [ @tag.id, @other_tag.id ] },
      { account_ids: [ @own.id ] }, { account_ids: [ @shared.id ] }, { account_ids: [ @own.id ], tag_ids: [ @tag.id ] }
    ]
    filters.each do |filter|
      assert_difference(-> { cache_keys.size }, 1, filter) { assert_fresh -> { statement(@owner).totals_for(@month, **filter) } }
    end

    assert_no_difference(-> { cache_keys.size }) { statement(@owner).totals_for(@month, tag_ids: [ @other_tag.id, @tag.id ]) }
  end

  test "accounts narrow monthly totals into entries of their own" do
    [ nil, [ @own.id ], [ @shared.id ], [ @own.id, @shared.id ] ].each do |ids|
      assert_difference(-> { cache_keys.size }, 1, ids) do
        assert_fresh -> { statement(@owner).monthly_income_expense_totals(period: @month, account_ids: ids) }
      end
    end
  end

  # The second has the SQL of the default scope, but counts scheduled entries.
  test "a caller's own scope never shares an entry with the default one" do
    reader(:all_totals).call
    posted = @family.transactions.visible.excluding_pending

    [ posted.where(entries: { amount: ..100 }), posted ].each do |scope|
      assert_difference(-> { cache_keys.size }, 1) do
        assert_fresh -> { statement(@owner).totals(transactions_scope: scope, date_range: @month.date_range) }
      end
    end
  end

  test "tagging a transaction and counting investing as spending replace totals in place" do
    assert_replaced_in_place(reader(:tagged_totals)) do
      later { @shared.entries.first.entryable.taggings.delete_all && @tag.touch }
    end
    assert_replaced_in_place(reader(:period_totals), changes: false) do
      @family.update_columns(investment_contributions_as_spending: !@family.investment_contributions_as_spending)
    end
  end

  test "unlinking a bill payment replaces the bill totals in place" do
    assert_replaced_in_place(reader(:bill_totals)) { later { RecurringAllocation.find_by!(entry: @own.entries.find_by!(amount: 1000)).destroy! } }
  end

  test "a transaction saved while totals are built isn't missed" do
    build = IncomeStatement::Totals.method(:new)
    during_build = lambda do |*args, **options|
      rows = build.call(*args, **options).call
      later { spend(@own, 50) }
      stub(call: rows)
    end

    IncomeStatement::Totals.stub(:new, during_build) { reader(:period_totals).call }

    assert_fresh reader(:period_totals)
  end

  private
    def create_account(name)
      @family.accounts.create!(name: name, balance: 100, currency: "USD", owner: @owner, accountable: Depository.new)
    end

    # Each is tagged and pays a bill, so every cache counts it.
    def spend(account, amount, currency: "USD", date: Date.current)
      entry = create_transaction(account: account, amount: amount, currency: currency, date: date, category: @food, tags: [ @tag ])
      bill = @family.recurring_transactions.create!(
        account: account, name: "Bill #{SecureRandom.hex(4)}", amount: amount, currency: currency,
        expected_day_of_month: 1, last_occurrence_date: date, next_expected_date: date + 1.month, manual: true
      )
      occurrence = bill.recurring_occurrences.create!(
        family: @family, original_due_on: date, due_on: date, expected_amount: amount, currency: currency
      )
      occurrence.allocations.create!(entry: entry, allocated_amount: amount, currency: currency, source: "auto_matched")
      entry
    end

    def statement(user)
      IncomeStatement.new(Family.find(@family.id), user: User.find(user.id))
    end

    # A fresh statement each time, as each page load has.
    def reader(name, user: @owner, period: @month, interval: "month", statement: nil)
      lambda do
        figures = statement || send(:statement, user)
        case name
        when :daily_series then figures.daily_expense_series(period: period).map(&:to_h)
        when :daily_by_category then figures.daily_expense_series(period: period, category_ids: [ @food.id ]).map(&:to_h)
        when :family_stats then figures.median_expense(interval: interval)
        when :category_stats then figures.avg_expense(interval: interval, category: @food)
        when :period_totals then figures.expense_totals(period: period).total
        when :all_totals then figures.totals(date_range: period.date_range)
        when :scoped_totals then figures.totals_for(period, account_ids: [ @own.id, @shared.id ])
        when :tagged_totals then figures.totals_for(period, tag_ids: [ @tag.id ])
        when :bill_totals then figures.bill_expense_totals(period: period).total
        when :monthly_totals then figures.monthly_income_expense_totals(period: period)
        end
      end
    end
end
