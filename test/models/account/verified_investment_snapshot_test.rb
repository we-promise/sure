require "test_helper"

class Account::VerifiedInvestmentSnapshotTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Brokerage", currency: "USD", balance: 100, accountable: Investment.new)
    @item = @family.simplefin_items.create!(name: "SimpleFIN", access_url: "https://example.com/access")
    @provider = @item.simplefin_accounts.create!(
      account_id: "brokerage", name: "Brokerage", currency: "USD", account_type: "investment", current_balance: 900
    )
    @link = AccountProvider.create!(account: @account, provider: @provider)
    @security = Security.create!(ticker: "VSI", offline: true)
    @position = { security_id: @security.id, qty: 2, price: 45, amount: 90, cost_basis: 30 }
    @publisher = Account::VerifiedInvestmentSnapshot.new(@account)
  end

  test "selects only the verified date and securities without altering existing ledger history" do
    stale = @account.holdings.create!(security: @security, account_provider: @link, date: Date.current - 1,
      currency: "USD", qty: 1, price: 30, amount: 30)
    publish

    h = @account.current_holdings.sole
    assert_equal Date.current, h.date
    assert_equal 2.to_d, h.qty
    assert_equal 30.to_d, h.avg_cost.amount
    assert_nil h.account_provider_id
    assert_equal [ h.id ], Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation.pluck(:id)
    assert_equal 1.to_d, stale.reload.qty
    assert_equal 100.to_d, @account.current_anchor_balance
    assert_equal Date.current, @account.current_anchor_date
    assert_equal 10.to_d, @account.balances.find_by!(date: Date.current).end_cash_balance
  end

  test "keeps the verified pair across balances-only and full SimpleFIN processing" do
    publish
    [ nil, [], [ { "id" => "partial", "symbol" => "VSI", "quantity" => "0", "market_value" => "25" } ] ].each do |payload|
      @provider.update!(raw_holdings_payload: payload)
      assert_no_changes -> { @account.holdings.order(:id).pluck(:id, :qty, :amount) } do
        SimplefinAccount::Investments::HoldingsProcessor.new(@provider).process
        SimplefinAccount::Processor.new(@provider).process
        Account::ProviderImportAdapter.new(@account).update_balance(balance: 1_200, cash_balance: 1_200, source: "simplefin")
        Balance::Materializer.new(@account, strategy: :reverse).materialize_balances
      end
      assert_equal [ 100.to_d, 10.to_d ], [ @account.reload.balance, @account.cash_balance ]
    end
  end

  test "publication excludes both additional and replacement connectors" do
    stale = Account.find(@account.id)
    publish
    [ plaid_accounts(:one), ibkr_accounts(:main_account) ].each do |provider|
      link = AccountProvider.new(account: stale, provider: provider)
      refute link.save
      assert_includes link.errors[:account], I18n.t("verified_investment_snapshot.read_only")
      @link.destroy! unless @link.destroyed?
    end
  end

  test "a successor SimpleFIN source can continue activity on the same verified account" do
    publish
    successor = @provider.dup
    successor.update!(account_id: "replacement")
    @link.update!(provider: successor)
    assert_equal @account.id, successor.reload.current_account.id
    assert_equal 100, @account.reload.balance
  end

  test "coarse charts use a verified close for gains but not as a contribution opening" do
    start = Date.current - 10
    lay_balance account: @account, date: start, opening: 80, closing: 80
    publish(date: start + 2)
    period = Period.custom(start_date: start, end_date: Date.current)
    gains = @account.balance_series(period: period, interval: "1 week", view: :gains)
    contributions = @account.balance_series(period: period, interval: "1 week", view: :net_contributions)
    assert_equal [ start + 2, start + 7, Date.current ], gains.values.map(&:date)
    assert_equal [ 30, 30, 30 ], gains.values.map { |point| point.value.amount }
    assert_equal %w[flat flat flat], gains.values.map { |point| point.trend.direction }
    daily = @account.balance_series(period: period, interval: "1 day", view: :gains)
    assert_equal "flat", daily.values.first.trend.direction
    publish(date: Date.current, position: @position.merge(cost_basis: 20))
    monthly = @account.reload.balance_series(period: period, interval: "1 month", view: :gains)
    assert_equal [ 30, 50 ], monthly.values.map { |point| point.value.amount }
    assert_equal 20, monthly.values.last.trend.value.amount
    assert_equal [ 80, 80, 80 ], contributions.values.map { |point| point.value.amount }
  end

  test "a changed source currency cannot relabel activity in a verified account" do
    publish
    travel_to 15.days.ago do
      SimplefinItem::Syncer.new(@item).send(:mark_completed, Sync.create!(syncable: @item))
    end
    cursor = @item.reload.last_synced_at
    assert_not_nil cursor
    sync = Sync.create!(syncable: @item)
    importer = SimplefinItem::Importer.new(@item, simplefin_provider: nil, sync: sync)
    payload = { id: @provider.account_id, name: "Brokerage", currency: "EUR", balance: "900",
      transactions: [ { id: "foreign", posted: Date.yesterday.to_time.to_i, amount: "-10", description: "Fee" } ] }
    importer.send(:import_account, payload)
    assert_equal "USD", @provider.reload.currency
    assert_empty @provider.raw_transactions_payload.to_a
    assert_equal "USD", @account.reload.currency
    SimplefinItem::Syncer.new(@item).send(:mark_completed, sync.reload)
    assert_predicate sync.reload, :failed?
    assert_equal cursor, @item.reload.last_synced_at

    retry_sync = Sync.create!(syncable: @item)
    retry_importer = SimplefinItem::Importer.new(@item, simplefin_provider: nil, sync: retry_sync)
    assert_operator retry_importer.send(:determine_sync_start_date), :<=, cursor
    retry_importer.send(:import_account, payload.merge(currency: "USD"))
    assert_equal "foreign", @provider.reload.raw_transactions_payload.sole["id"]
    SimplefinItem::Syncer.new(@item).send(:mark_completed, retry_sync.reload)
    assert_operator @item.reload.last_synced_at, :>, cursor
  end

  test "activity on or after the first verified close cannot erase chart history" do
    @publisher.publish!(date: Date.yesterday, total: 1000, cash: 1000, positions: [])
    period = Period.custom(start_date: Date.yesterday, end_date: Date.current)
    [ Date.current, Date.yesterday ].each do |day|
      deposit(account: @account, date: day, amount: 100).update!(source: "simplefin")
      values = @account.reload.balance_series(period: period).values
      assert_equal [ Date.yesterday, Date.current ], values.map(&:date)
      assert_equal [ 1000, 1000 ], values.map { |point| point.value.amount }
      assert_equal Date.yesterday, Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_for([ @account.id ], :common)
    end
  end

  test "the contribution comparison stops at the verified close" do
    publish(date: Date.yesterday)
    refute @account.net_contributions_comparable?(value_dates: [ Date.yesterday ])
    refute @account.net_contributions_comparable?(value_dates: [ Date.yesterday, Date.current ])
  end

  test "the first verified close cannot measure the return on its own deposit day" do
    deposit account: @account, date: Date.yesterday, amount: 100
    @publisher.publish!(date: Date.yesterday, total: 1100, cash: 1100, positions: [])
    @publisher.publish!(date: Date.current, total: 1100, cash: 1100, positions: [])
    [ Date.yesterday, Date.current - 2 ].each do |start|
      result = Portfolio::Performance.new(family: @family, account_ids: [ @account.id ],
        period: Period.custom(start_date: start, end_date: Date.current))
      assert_includes result.suppressed_dates, Date.yesterday
      assert_equal 0, result.twr
      assert_equal 0, result.max_drawdown
      refute_includes result.index_series.map(&:first), Date.yesterday
    end
  end

  test "a period starting on a verified deposit day opens at the previous close" do
    @publisher.publish!(date: Date.current - 2, total: 1000, cash: 1000, positions: [])
    deposit account: @account, date: Date.yesterday, amount: 100
    @publisher.publish!(date: Date.yesterday, total: 1100, cash: 1100, positions: [])
    @publisher.publish!(date: Date.current, total: 1100, cash: 1100, positions: [])

    result = Portfolio::Performance.new(family: @family, account_ids: [ @account.id ],
      period: Period.custom(start_date: Date.yesterday, end_date: Date.current))
    assert_equal 1000, result.daily_returns.rows.first.value_open
    assert_equal 100, result.daily_returns.rows.first.external_flow
    assert_equal 0, result.twr
    assert_equal 0, result.max_drawdown
  end

  test "cannot publish after deletion was scheduled" do
    @account.mark_for_deletion!
    error = assert_raises(ArgumentError) { publish }
    assert_match(/deletion/, error.message)
    assert_nil @account.reload.verified_investment_snapshot_date
  end

  test "cannot activate between a cache clear and the queued rebuild" do
    Family::MarketDataRefresher.any_instance.stubs(:refresh)
    DataCacheClearJob.perform_now(@family)
    error = assert_raises(ArgumentError) { publish }
    assert_match(/household sync/, error.message)
    assert_nil @account.reload.verified_investment_snapshot_date
  end

  test "clearing caches keeps the whole history of a verified investment only" do
    Family::MarketDataRefresher.any_instance.stubs(:refresh)
    publish(date: Date.yesterday)
    @publisher.publish!(date: Date.current, total: 100, cash: 100, positions: [])
    ordinary = @family.accounts.create!(name: "Savings", currency: "USD", balance: 20, accountable: Depository.new)
    ordinary.balances.create!(date: Date.current, balance: 20, currency: "USD")
    assert_no_changes -> { [ @account.holdings.order(:id).ids, @account.balances.order(:id).ids ] } do
      DataCacheClearJob.perform_now(@family)
    end
    assert_empty ordinary.balances.reload
  end

  test "full import saves the feed without recomputing verified cash or queuing holdings" do
    publish
    @provider.update!(raw_holdings_payload: [ { "id" => "old" } ])
    importer = SimplefinItem::Importer.new(@item, simplefin_provider: nil)
    SimplefinHoldingsApplyJob.expects(:perform_later).never
    payload = { id: @provider.account_id, name: "Brokerage", currency: "USD", balance: "900", holdings: [] }
    importer.send(:import_account, payload)
    assert_equal [], @provider.reload.raw_holdings_payload
    importer.send(:import_account_minimal_and_balance, payload)
    assert_equal [ 100, 10 ], [ @account.reload.balance, @account.cash_balance ]
  end

  test "gains follow each complete close, including unknown basis and cash-only dates" do
    prior = Security.create!(ticker: "OLDVSI", offline: true)
    @account.holdings.create!(security: prior, account_provider: @link, date: Date.current - 4,
      currency: "USD", qty: 1, price: 30, amount: 30, cost_basis: 10)
    publish(date: Date.current - 3)
    publish(date: Date.current - 2, position: @position.merge(cost_basis: nil))
    @publisher.publish!(date: Date.current - 1, total: 100, cash: 100, positions: [])
    publish(position: @position.merge(cost_basis: 0))
    chart = Balance::ChartSeriesBuilder.new(account_ids: [ @account.id ], currency: "USD",
      period: Period.custom(start_date: Date.current - 4, end_date: Date.current), interval: "1 day")
    assert_equal [ 20, 30, 0, 0, 90 ], chart.gains_series.map { |point| point.value.amount }
  end

  test "rejects inconsistent, duplicate, future and competing observations atomically" do
    assert_no_difference [ "Holding.count", "Balance.count" ] do
      assert_raises(ArgumentError) { @publisher.publish!(date: Date.current, total: 500, cash: 10, positions: [ @position ]) }
      assert_raises(ArgumentError) { @publisher.publish!(date: Date.current, total: 190, cash: 10, positions: [ @position, @position ]) }
      assert_raises(ArgumentError) { publish(date: Date.current + 1) }
    end
    @account.holdings.create!(security: @security, account_provider: @link, date: Date.current, currency: "USD", qty: 1, price: 5, amount: 5)
    assert_raises(ArgumentError) { publish }
    assert_nil @account.reload.verified_investment_snapshot_date
  end

  test "a new snapshot can close a position; zero or unknown basis is not inferred" do
    publish(date: Date.current - 2, position: @position.merge(cost_basis: nil))
    assert_nil @account.current_holdings.sole.avg_cost
    publish(date: Date.current - 1, position: @position.merge(cost_basis: 0))
    assert_equal 0.to_d, @account.current_holdings.sole.avg_cost.amount

    @publisher.publish!(date: Date.current, total: 100, cash: 100, positions: [])
    assert_empty @account.current_holdings
    assert_empty Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation
    assert_equal 2, @account.holdings.count
  end

  test "does not apply the override to an unverified SimpleFIN investment" do
    SimplefinAccount::Processor.new(@provider).process
    assert_equal 900.to_d, @account.reload.balance
    assert_nil @account.verified_investment_snapshot_date
  end

  private

    def publish(date: Date.current, position: @position)
      @publisher.publish!(date: date, total: 100, cash: 10, positions: [ position ])
    end
end
