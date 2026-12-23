require "test_helper"

class PlaidAccount::Investments::HoldingsSnapshotTest < ActiveSupport::TestCase
  setup do
    @plaid_account = plaid_accounts(:one)
    @plaid_account.account.update!(plaid_account_id: nil)
    @plaid_account.reload
    @plaid_account.update!(plaid_type: "investment", plaid_subtype: "brokerage")
    @date = Date.current - 1
  end

  test "numeric components for one security are added instead of overwriting one another" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10), row("cash", 5, 1) ], balance: 55)
    processor.process

    account = @plaid_account.reload.current_account
    assert_equal 5, account.current_holdings.sole.qty
    assert_equal 50, account.current_holdings.sole.amount
    assert_equal 5, account.cash_balance
    assert_equal 55, account.balance
  end

  test "can recover on a later sync after rejecting an unlinked account's first snapshot" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 55)
    assert_no_difference "Account.count" do
      processor.process
    end
    assert_nil @plaid_account.current_account

    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    assert_equal 5, @plaid_account.current_account.current_holdings.sole.qty
  end

  test "combines components at the institution's reported value and retains equal legitimate components" do
    component = row("fund", "0.333333", "10", value: "3.33")
    set_snapshot([ component, component, row("fund", "0.111111", "10", value: "1.11"),
                 row("cash", "1.25", "1") ], balance: "9.02")

    processor.process
    account = @plaid_account.reload.current_account
    holding = account.current_holdings.sole

    assert_equal BigDecimal("0.777777"), holding.qty
    assert_equal BigDecimal("7.77"), holding.amount
    assert_equal @date, holding.date
    assert_equal @date, account.current_anchor_date
    assert_equal BigDecimal("9.02"), account.balance
    assert_equal BigDecimal("1.25"), account.cash_balance
    assert_equal 4, @plaid_account.raw_holdings_payload.fetch("holdings").size

    assert_no_difference -> { account.holdings.count } do
      processor.process
    end
  end

  test "drops exact repeats only when the deduplicated snapshot matches the total" do
    components = [ row("fund", 2, 14), row("fund", 3, 14), row("sweep", 10, 1) ]
    set_snapshot(components * 3, balance: 80, currency: "CAD")

    processor.process
    account = @plaid_account.reload.current_account
    holdings = account.current_holdings.index_by(&:security)

    assert_equal 5, holdings.fetch(securities(:aapl)).qty
    assert_equal 70, holdings.fetch(securities(:aapl)).amount
    assert_equal "CAD", holdings.fetch(securities(:aapl)).currency
    assert_equal 10, holdings.fetch(securities(:msft)).amount
    assert_equal 80, account.balance
    assert_equal 0, account.cash_balance
  end

  test "does not treat an available balance as proof of a complete snapshot" do
    @plaid_account.available_balance = 50
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: nil)
    assert_no_difference "Account.count" do
      processor.process
    end
    assert_equal "account_balance", DebugLogEntry.where(provider_key: "plaid").order(:created_at).last.metadata.fetch("reason")
  end

  test "does not infer that USD brokerage cash is in the account currency" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10), row("cash", 5, 1) ], balance: 55, currency: "CAD")
    assert_no_difference "Account.count" do
      processor.process
    end
    assert_equal "mixed_currencies", DebugLogEntry.where(provider_key: "plaid").order(:created_at).last.metadata.fetch("reason")
  end

  test "does not replace prior positions, cash or anchor when split rows do not reconcile" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10), row("cash", 5, 1) ], balance: 55)
    processor.process
    account = @plaid_account.reload.current_account
    prior = account.current_holdings.sole.attributes
    @date = Date.current
    set_snapshot([ row("fund", 4, 10), row("fund", 6, 10) ], balance: 120)
    PlaidAccount::Investments::TransactionsProcessor.any_instance.expects(:process).once

    assert_difference -> { DebugLogEntry.where(account: account, provider_key: "plaid").count }, 1 do
      processor.process
    end

    assert_equal prior, account.reload.current_holdings.sole.attributes
    assert_equal 55, account.balance
    assert_equal 5, account.cash_balance
    assert_equal @date - 1, account.current_anchor_date
  end

  test "a failed balance write rolls back the same-day position change" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    account = @plaid_account.reload.current_account
    set_snapshot([ row("fund", 2, 10), row("fund", 4, 10) ], balance: 60)
    failure = Account::CurrentBalanceManager::Result.new(success?: false, error: "failed")
    Account::CurrentBalanceManager.any_instance.stubs(:set_current_balance).returns(failure)

    assert_raises(PlaidAccount::Processor::BalanceError) { processor.process }
    assert_equal 50, account.reload.current_holdings.sole.amount
    assert_equal 50, account.balance
  end

  test "a carried remap colliding with a calculated position rejects only the snapshot" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    ledger = @plaid_account.reload.current_account
    ledger.current_holdings.sole.remap_security!(securities(:msft))
    @date += 1
    calculated = ledger.holdings.create!(security: securities(:msft), date: @date, currency: "USD",
      qty: 1, price: 12, amount: 12)
    set_snapshot([ row("fund", 3, 10), row("fund", 4, 10) ], balance: 70)

    assert processor.process.snapshot_rejected
    assert_equal 50, ledger.reload.balance
    assert_equal 12, calculated.reload.amount
    assert_nil calculated.account_provider_id
  end

  test "does not overwrite a position manually remapped onto a different incoming security" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    account = @plaid_account.reload.current_account
    holding = account.current_holdings.sole
    holding.remap_security!(securities(:msft))
    set_snapshot([ row("sweep", 2, 10), row("sweep", 4, 10) ], balance: 60)

    processor.process

    assert_equal 50, account.reload.balance
    assert_equal 5, holding.reload.qty
    assert_equal securities(:aapl), holding.provider_security
    assert holding.security_locked?
  end

  test "retires a position omitted from a reconciled same-day split snapshot without losing its corrections" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10), row("sweep", 5, 1) ], balance: 55)
    processor.process
    account = @plaid_account.reload.current_account
    sweep = account.current_holdings.find_by!(security: securities(:msft))
    sweep.set_manual_cost_basis!(1)
    set_snapshot([ row("fund", 2, 10), row("fund", 4, 10) ], balance: 60)

    processor.process

    assert_equal 60, account.reload.current_holdings.sole.amount
    assert_equal [ 0, 0, 1, true ], [ sweep.reload.qty, sweep.amount, sweep.cost_basis, sweep.cost_basis_locked? ]
  end

  test "retains the newer snapshot when an older split snapshot arrives" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    account = @plaid_account.reload.current_account
    @date -= 1
    set_snapshot([ row("fund", 2, 10), row("fund", 4, 10) ], balance: 60)

    assert_no_difference -> { account.holdings.count } do
      processor.process
    end

    assert_equal 50, account.reload.balance
    assert_equal @date + 1, account.current_anchor_date
  end

  test "does not claim another provider's same-day holding or partially publish the snapshot" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    account = @plaid_account.reload.current_account
    other_item = SimplefinItem.create!(family: account.family, name: "Other feed", access_url: "https://example.com/access")
    other_account = SimplefinAccount.create!(simplefin_item: other_item, name: "Broker", account_id: "broker",
                                             currency: "USD", account_type: "investment", current_balance: 0)
    other_provider = account.account_providers.create!(provider: other_account)
    other_holding = account.holdings.create!(
      account_provider: other_provider, security: securities(:msft), date: @date,
      qty: 1, price: 70, amount: 70, currency: "USD"
    )
    prior = account.holdings.order(:id).map(&:attributes)
    set_snapshot([ row("fund", 2, 10), row("fund", 4, 10), row("sweep", 1, 70) ], balance: 130)

    processor.process

    assert_equal prior, account.holdings.order(:id).map(&:attributes)
    assert_equal other_provider.id, other_holding.reload.account_provider_id
    assert_equal 50, account.reload.balance
  end

  test "publishes reconciled brokerage cash when there is no previous position to displace" do
    set_snapshot([ row("cash", 40, 1), row("cash", 60, 1) ], balance: 100)
    processor.process
    account = @plaid_account.reload.current_account
    assert_equal 100, account.balance
    assert_equal 100, account.cash_balance
    assert_equal @date, account.current_anchor_date
    assert_empty account.holdings
  end

  [ [ 5 ], [ 2, 3 ] ].each do |quantities|
    test "fresh #{quantities.size}-row quantities cover a trade after the price date but cached ones do not advance coverage" do
      set_snapshot(quantities.map { |qty| row("fund", qty, 10) }, balance: 50)
      @plaid_account.upsert_plaid_holdings_snapshot!(@plaid_account.raw_holdings_payload)
      processor.process(schedule_sync: false)
      ledger = @plaid_account.reload.current_account
      assert_equal @date, ledger.current_holdings.sole.date
      adapter = Account::ProviderImportAdapter.new(ledger)
      adapter.import_trade(security: securities(:aapl), quantity: 1, price: 10,
        amount: 10, currency: "USD", date: Date.current, external_id: "covered", source: "plaid")
      refute ledger.reload.defer_plaid_materialization?

      travel 1.day do
        adapter.import_trade(security: securities(:aapl), quantity: 1, price: 10,
          amount: 10, currency: "USD", date: Date.current, external_id: "later", source: "plaid")
        processor.process(schedule_sync: false)
        assert ledger.reload.defer_plaid_materialization?
      end
    end
  end

  test "explicit brokerage cash does not count as a missing position" do
    set_snapshot([ row("fund", 5, 10), row("cash", 5, 1) ], balance: 55)
    @plaid_account.upsert_plaid_holdings_snapshot!(@plaid_account.raw_holdings_payload)
    assert_equal 1, processor.process(schedule_sync: false).holdings_processed
    ledger = @plaid_account.reload.current_account
    Account::ProviderImportAdapter.new(ledger).import_trade(security: securities(:aapl), quantity: 1, price: 10,
      amount: 10, currency: "USD", date: Date.current, external_id: "covered", source: "plaid")
    refute ledger.reload.defer_plaid_materialization?
  end

  test "verified cash covers a round trip through the fetch date only" do
    set_snapshot([ row("cash", 100, 1) ], balance: 100)
    @plaid_account.upsert_plaid_holdings_snapshot!(@plaid_account.raw_holdings_payload)
    refute processor.process(schedule_sync: false).snapshot_rejected
    ledger = @plaid_account.reload.current_account
    adapter = Account::ProviderImportAdapter.new(ledger)
    [ 1, -1 ].each do |qty|
      adapter.import_trade(security: securities(:aapl), quantity: qty, price: 10,
        amount: 10, currency: "USD", date: Date.current, external_id: "covered-#{qty}", source: "plaid")
    end
    refute ledger.reload.defer_plaid_materialization?
    travel 1.day do
      processor.process(schedule_sync: false)
      adapter.import_trade(security: securities(:aapl), quantity: 1, price: 10,
        amount: 10, currency: "USD", date: Date.current, external_id: "later", source: "plaid")
      assert ledger.reload.defer_plaid_materialization?
    end
  end

  test "a trade after verified cash coverage defers rebuilding even without holding rows" do
    set_snapshot([ row("cash", 40, 1), row("cash", 60, 1) ], balance: 100)
    refute processor.process.snapshot_rejected
    account = @plaid_account.reload.current_account
    assert_empty account.holdings
    refute account.defer_plaid_materialization?

    Account::ProviderImportAdapter.new(account).import_trade(security: securities(:aapl), quantity: 1, price: 10,
      amount: 10, currency: "USD", date: @date.next_day, external_id: "new-buy", source: "plaid")
    assert account.reload.defer_plaid_materialization?
  end

  test "only a reconciled single cash row covers newer trades after a position closes" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    account = @plaid_account.reload.current_account
    account.current_holdings.sole.update!(qty: 0, amount: 0)
    @date += 1
    Account::ProviderImportAdapter.new(account).import_trade(security: securities(:aapl), quantity: -1, price: 10,
      amount: -10, currency: "USD", date: @date, external_id: "closed", source: "plaid")
    set_snapshot([ row("cash", 100, 1) ], balance: 110)
    processor.process
    assert account.reload.defer_plaid_materialization?
    set_snapshot([ row("cash", 100, 1) ], balance: 100)
    processor.process
    refute account.reload.defer_plaid_materialization?
  end

  test "cash alone advances the anchor after the last position closes" do
    @date -= 1
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    account = @plaid_account.reload.current_account
    account.current_holdings.sole.update!(qty: 0, amount: 0)
    adapter = Account::ProviderImportAdapter.new(account)
    [ 1, -1 ].each do |qty|
      adapter.import_trade(security: securities(:aapl), quantity: qty, price: 10, amount: qty * 10, currency: "USD",
                           date: @date.next_day, external_id: "round-trip-#{qty}", source: "plaid")
    end
    assert account.defer_plaid_materialization?
    @date += 2
    assert_predicate account.set_current_balance(90, date: @date, schedule_sync: false), :success?
    assert account.reload.defer_plaid_materialization?, "a manual balance does not verify provider quantities"
    set_snapshot([ row("cash", 40, 1), row("cash", 60, 1) ], balance: 100)
    processor.process

    assert_equal 100, account.reload.cash_balance
    assert_equal @date, account.current_anchor_date
    assert_equal 0, account.holdings.sole.qty
    refute account.defer_plaid_materialization?
    @plaid_account.reload.upsert_plaid_holdings_snapshot!({ "holdings" => [] })
    refute account.reload.defer_plaid_materialization?, "a fetch alone cannot erase the verified date"
  end

  test "cash alone cannot advance the anchor beyond existing positions" do
    set_snapshot([ row("fund", 2, 10), row("fund", 3, 10) ], balance: 50)
    processor.process
    account = @plaid_account.reload.current_account
    @date += 1
    set_snapshot([ row("cash", 40, 1), row("cash", 60, 1) ], balance: 100)
    assert processor.process.snapshot_rejected
    assert_equal 50, account.reload.balance
    assert_equal @date - 1, account.current_anchor_date
    assert_equal 5, account.current_holdings.sole.qty
  end

  test "rejects positions with incompatible prices, missing securities or currencies without summing them" do
    [
      [ [ row("fund", 4, 10), row("fund", 6, 10, value: "60.00496") ], "storage_precision" ],
      [ [ row("fund", "NaN", 10), row("fund", 10, 10) ], "invalid_holding" ],
      [ [ row("fund", 1, 0), row("fund", 1, 0), row("sweep", 10, 10) ], "invalid_holding" ],
      [ [ row("fund", 2, 10, value: 70), row("fund", 3, 10) ], "invalid_institution_value" ],
      [ [ row("fund", 5, 10), row("fund", 10, 5) ], "inconsistent_prices" ],
      [ [ row("missing", 2, 20), row("missing", 3, 20) ], "unresolved_security" ],
      [ [ row("fund", 2, 10), row("fund", 3, 10), row("foreign", 5, 10, currency: "CAD") ], "mixed_currencies" ],
      [ [ row("fund", 2, 10), row("fund", 3, 10), row("alias", 5, 10) ], "ambiguous_security" ]
    ].each do |rows, reason|
      set_snapshot(rows, balance: 100)

      assert_no_difference "Holding.count" do
        assert_difference "DebugLogEntry.count", 1 do
          processor.process
        end
      end
      assert_equal reason, DebugLogEntry.where(provider_key: "plaid").order(:created_at).last.metadata.fetch("reason")
    end
  end

  private
    def row(id, quantity, price, value: nil, currency: nil)
      { "security_id" => id, "quantity" => quantity, "institution_price" => price, "institution_value" => value,
        "iso_currency_code" => currency, "institution_price_as_of" => @date.iso8601 }
    end

    def set_snapshot(rows, balance:, currency: "USD")
      @plaid_account.update!(currency: currency, current_balance: balance, raw_holdings_payload: {
        "holdings" => rows,
        "securities" => [
          { "security_id" => "fund", "ticker_symbol" => "AAPL" },
          { "security_id" => "alias", "ticker_symbol" => "AAPL" },
          { "security_id" => "sweep", "ticker_symbol" => "MSFT", "is_cash_equivalent" => true },
          { "security_id" => "cash", "ticker_symbol" => "CUR:USD" }
        ]
      })
    end

    def processor
      PlaidAccount::Processor.new(@plaid_account)
    end
end
