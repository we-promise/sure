require "test_helper"

# New figures replace a family's cached ones in place, and never cross between
# users who may see different accounts.
class BalanceSheet::CacheEntriesTest < ActiveSupport::TestCase
  include BalanceTestHelper, CacheEntriesTestHelper

  CHARTS = %i[net_worth_series net_worth_breakdown].freeze
  CACHES = [ *CHARTS, :account_totals, :sync_status ].freeze

  setup do
    # Ahead of every fixture's timestamps, so each change is the newest.
    travel_to (Date.current.next_month.beginning_of_month + 14).to_time(:utc) + 12.hours
    ExchangeRate.delete_all

    @family = families(:empty)
    @owner = users(:empty)
    @member = users(:new_email)
    @past = Period.custom(start_date: Date.current - 20, end_date: Date.current - 5)

    @own = create_account("Own", 1000)
    @shared = create_account("Shared", 200)
    @also_shared = create_account("Also shared", 30)
    @euro = create_account("Euro", 7, currency: "EUR")
    AccountShare.where(user: @member).delete_all
    @older_share = @shared.account_shares.create!(user: @member, permission: "read_only")
    later { @newer_share = @also_shared.account_shares.create!(user: @member, permission: "read_only") }
    later
  end

  CACHES.each do |name|
    test "#{name}: an unchanged family is served from the cache" do
      assert_served_from_cache reader(name)
    end

    test "#{name}: a data change shows without adding an entry" do
      assert_replaced_in_place(reader(name)) do
        later do
          case name
          when :account_totals then create_account("New", 5)
          when :sync_status then @own.syncs.create!
          else
            @own.balances.update_all("start_cash_balance = start_cash_balance + 500")
            complete_sync
          end
        end
      end
    end

    test "#{name}: a new exchange rate shows without adding an entry" do
      assert_replaced_in_place(reader(name), changes: CHARTS.include?(name)) { later { store_rate } }
    end

    test "#{name}: a new day adds no entry" do
      assert_replaced_in_place(reader(name), changes: false) { later(1.day) }
    end

    test "#{name}: a family that has never synced refreshes after its first sync" do
      @family.update_columns(latest_sync_completed_at: nil, latest_sync_activity_at: nil)

      assert_replaced_in_place(reader(name), changes: name != :account_totals) do
        later do
          @own.balances.update_all("start_cash_balance = start_cash_balance + 500")
          name == :sync_status ? @own.syncs.create! : complete_sync
        end
      end
    end
  end

  (CACHES - [ :sync_status ]).each do |name|
    test "#{name}: users who see different accounts never share an entry" do
      owner = reader(name, user: @owner).call
      owner_keys = cache_keys - sync_status_keys
      member = reader(name, user: @member).call

      assert_not_equal owner, member
      assert_empty owner_keys - cache_keys
      assert_operator (cache_keys - sync_status_keys).size, :>, owner_keys.size
      assert_equal uncached { reader(name, user: @owner).call }, reader(name, user: @owner).call
      assert_equal uncached { reader(name, user: @member).call }, reader(name, user: @member).call
    end

    test "#{name}: a new share shows at once" do
      read = reader(name, user: @member)
      before = read.call
      later { @own.account_shares.create!(user: @member, permission: "read_only") }

      assert_not_equal before, read.call
      assert_fresh read
    end

    # The newest share's timestamp stays where it was, so it can't be what
    # notices the removal.
    test "#{name}: removing the older of two shares takes effect at once" do
      read = reader(name, user: @member)
      before = read.call
      @older_share.destroy!

      assert_not_equal before, read.call
      assert_equal uncached { read.call }, read.call
    end
  end

  CHARTS.each do |name|
    test "#{name}: a share left out of the user's finances takes effect at once" do
      read = reader(name, user: @member)
      before = read.call
      # Bypasses the share's own timestamp: the account ids must catch it.
      @older_share.update_columns(include_in_finances: false)

      assert_not_equal before, read.call
      assert_equal uncached { read.call }, read.call
    end

    test "#{name}: each period and currency has its own entry" do
      wider = Period.custom(start_date: @past.start_date - 400, end_date: @past.end_date)
      reader(name).call
      assert_difference(-> { cache_keys.size }, 1) { assert_fresh reader(name, period: wider) }

      @family.update_columns(currency: "EUR")
      assert_difference(-> { cache_keys.size }, 1) { assert_fresh reader(name) }
    end

    # Figures read before a sync finishes are stored as what they are, so the
    # next reader rebuilds them.
    test "#{name}: a sync completing while the series is built isn't missed" do
      build = Balance::ChartSeriesBuilder.method(:new)
      synced = false
      during_build = lambda do |**args|
        built = build.call(**args)
        series = built.balance_series
        unless synced
          synced = true
          later do
            @own.balances.update_all("start_cash_balance = start_cash_balance + 500")
            complete_sync
          end
        end
        stub(balance_series: series)
      end

      Balance::ChartSeriesBuilder.stub(:new, during_build) { reader(name).call }

      assert synced
      assert_fresh reader(name)
    end

    test "#{name}: an account disabled once the accounts are loaded isn't missed" do
      load_scope = BalanceSheet::HistoricalAccountScope.method(:new)
      during_load = lambda do |*args, **options|
        accounts = load_scope.call(*args, **options).relation.to_a
        later { @own.update!(status: "disabled", disabled_at: @past.start_date + 5) }
        stub(relation: accounts)
      end

      stale = BalanceSheet::HistoricalAccountScope.stub(:new, during_load) { reader(name).call }

      assert_not_equal stale, reader(name).call
      assert_fresh reader(name)
    end

    # A builder loads its accounts once, and may be asked for several periods.
    test "#{name}: an account disabled between two periods from one builder isn't missed" do
      earlier = Period.custom(start_date: @past.start_date - 10, end_date: @past.end_date)
      builder = builder_for(name, Family.find(@family.id), User.find(@owner.id))
      build_series(name, builder, earlier)
      later { @own.update!(status: "disabled", disabled_at: @past.start_date + 5) }
      stale = build_series(name, builder, @past)

      assert_not_equal stale, reader(name).call
      assert_fresh reader(name)
    end

    test "#{name}: a slower reader from before a sync only costs a rebuild" do
      family_before = Family.find(@family.id)
      later do
        @own.balances.update_all("start_cash_balance = start_cash_balance + 500")
        complete_sync
      end
      reader(name).call
      keys = cache_keys
      reader(name, family: family_before).call

      assert_fresh reader(name)
      assert_equal keys, cache_keys
    end
  end

  test "net_worth_series: a subset of accounts has its own entry" do
    subset = ->(ids) { BalanceSheet::NetWorthSeriesBuilder.new(Family.find(@family.id), accounts: Account.where(id: ids)).net_worth_series(period: @past).to_json }
    all = reader(:net_worth_series, user: nil).call
    one = subset.call([ @own.id ])
    other = subset.call([ @shared.id ])

    assert_equal 3, [ all, one, other ].uniq.size
    assert_equal 3, cache_keys.size
    assert_equal uncached { subset.call([ @own.id ]) }, one
  end

  private
    def create_account(name, balance, currency: "USD")
      @family.accounts.create!(name: name, balance: balance, currency: currency, owner: @owner, accountable: Depository.new).tap do |account|
        create_balance(account: account, date: @past.start_date, balance: balance)
      end
    end

    def store_rate
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @past.start_date, rate: 2)
    end

    def complete_sync
      @family.reload.touch(:latest_sync_completed_at, :latest_sync_activity_at)
    end

    def sync_status_keys
      cache_keys.grep(/sync_status/)
    end

    def builder_for(name, family, user)
      (name == :net_worth_series ? BalanceSheet::NetWorthSeriesBuilder : BalanceSheet::NetWorthBreakdownSeriesBuilder).new(family, user: user)
    end

    def build_series(name, builder, period)
      (name == :net_worth_series ? builder.net_worth_series(period: period) : builder.breakdown_series(period: period)).to_json
    end

    # A fresh family and user each time, as each page load has.
    def reader(name, user: @owner, period: @past, family: nil)
      lambda do
        fresh_family = family || Family.find(@family.id)
        fresh_user = user && User.find(user.id)
        case name
        when *CHARTS
          build_series(name, builder_for(name, fresh_family, fresh_user), period)
        when :account_totals
          BalanceSheet.new(fresh_family, user: fresh_user).assets.account_groups.flat_map { |group| group.accounts.map(&:name) }.sort
        when :sync_status
          monitor = BalanceSheet::SyncStatusMonitor.new(fresh_family)
          [ @own, @shared ].map { |account| monitor.account_syncing?(account) }
        end
      end
    end
end
