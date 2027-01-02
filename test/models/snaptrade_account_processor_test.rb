require "test_helper"

class SnaptradeAccountProcessorTest < ActiveSupport::TestCase
  fixtures :families, :snaptrade_items, :snaptrade_accounts, :accounts, :securities

  setup do
    @family = families(:dylan_family)
    @snaptrade_item = snaptrade_items(:configured_item)
    @snaptrade_account = snaptrade_accounts(:fidelity_401k)

    # Create and link a Sure investment account
    @account = @family.accounts.create!(
      name: "Test Investment",
      balance: 50000,
      cash_balance: 1500,
      currency: "USD",
      accountable: Investment.new
    )
    @snaptrade_account.ensure_account_provider!(@account)
    @snaptrade_account.reload
  end

  # === HoldingsProcessor Tests ===

  test "holdings processor creates holdings from raw payload" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => security.ticker, "description" => security.name }
          },
          "units" => "100.5",
          "price" => "150.25",
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account)
    processor.process

    holding = @account.holdings.find_by(security: security)
    assert_not_nil holding
    assert_equal BigDecimal("100.5"), holding.qty
    assert_equal BigDecimal("150.25"), holding.price
  end

  test "holdings processor stores cost basis when available" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => security.ticker, "description" => security.name }
          },
          "units" => "50",
          "price" => "175.00",
          "average_purchase_price" => "125.50",
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account)
    processor.process

    holding = @account.holdings.find_by(security: security)
    assert_not_nil holding
    assert_equal BigDecimal("125.50"), holding.cost_basis
    assert_equal "provider", holding.cost_basis_source
  end

  test "holdings processor does not overwrite manual cost basis" do
    security = securities(:aapl)

    # Create holding with manual cost basis
    holding = @account.holdings.create!(
      security: security,
      date: Date.current,
      currency: "USD",
      qty: 50,
      price: 175.00,
      amount: 8750.00,
      cost_basis: 100.00,
      cost_basis_source: "manual"
    )

    @snaptrade_account.update!(
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => security.ticker }
          },
          "units" => "50",
          "price" => "175.00",
          "average_purchase_price" => "125.50",
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account)
    processor.process

    holding.reload
    assert_equal BigDecimal("100.00"), holding.cost_basis
    assert_equal "manual", holding.cost_basis_source
  end

  test "holdings processor skips entries without ticker" do
    @snaptrade_account.update!(
      raw_holdings_payload: [
        {
          "symbol" => { "symbol" => {} },  # Missing ticker
          "units" => "100",
          "price" => "50.00"
        }
      ]
    )

    processor = SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account)

    assert_nothing_raised do
      processor.process
    end
    assert_equal 0, @account.holdings.count
  end

  test "a GBX position has the same holding and fallback balance as the GBP quote" do
    position = stock_position(units: "17").merge("currency" => { "code" => "GBX" }, "price" => "1064.6", "average_purchase_price" => "920.5")
    sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0)

    holding = @account.holdings.sole
    assert_equal [ "GBP", 17, BigDecimal("10.646"), BigDecimal("180.982"), BigDecimal("9.205") ],
                 [ holding.currency, holding.qty, holding.price, holding.amount, holding.cost_basis ]
    assert_equal BigDecimal("180.982"), @account.reload.balance
    assert_equal "1064.6", @snaptrade_account.reload.raw_holdings_payload.first["price"]

    pounds = position.merge("currency" => "GBP", "price" => "10.646", "average_purchase_price" => "9.205")
    sync_positions!([ pounds ], total: nil, currency: "GBP", cash_balance: 0)
    assert_equal holding.id, @account.holdings.reload.sole.id
    assert_equal BigDecimal("180.982"), @account.reload.balance
    assert_equal BigDecimal("9.205"), holding.reload.cost_basis
  end

  test "a pence quote uses the declared contract size and preserves a locked basis on refresh" do
    position = option_position(OCC, "CALL", units: "2", price: "450", cost_basis: "365", multiplier: "10", currency: "GBX")
    sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 10)
    holding = @account.holdings.sole
    assert_equal [ "GBP", 45, 90, BigDecimal("36.5") ], [ holding.currency, holding.price, holding.amount, holding.cost_basis ]
    assert_equal 100, @account.reload.balance

    holding.update!(cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true)
    sync_positions!([ position.merge("price" => "510") ], total: nil, currency: "GBP", cash_balance: 10)
    assert_equal [ 51, 42, "manual" ], [ holding.reload.price, holding.cost_basis, holding.cost_basis_source ]
  end

  test "a cash-equivalent pence position offsets only sterling cash at its pound value" do
    position = stock_position(units: "5").except("currency").merge("price" => "250", "cash_equivalent" => true)
    position["instrument"]["currency"] = "GBX"
    sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 30, raw_balances_payload: [])

    assert_equal BigDecimal("12.5"), @snaptrade_account.cash_equivalent_position_value("GBP")
    assert_equal 0, @snaptrade_account.cash_equivalent_position_value("USD")
    assert_equal BigDecimal("17.5"), @account.reload.cash_balance
    assert_equal 30, @account.balance
  end

  test "a GBX quote does not override the API total in another currency" do
    position = stock_position(units: "5").merge("currency" => "GBX", "price" => "250")
    sync_positions!([ position ], total: 20, currency: "USD", cash_balance: 4)
    assert_equal 20, @account.reload.balance
    holding = @account.holdings.sole
    assert_equal [ "GBP", BigDecimal("12.5") ], [ holding.currency, holding.amount ]
  end

  test "a second sync reuses a GBX row from before the fix without changing its locked quantity" do
    prior = @account.holdings.create!(security: securities(:aapl), account_provider: @snaptrade_account.account_provider,
      date: Date.current, currency: "GBX", qty: 17, price: "1064.6", amount: "18098.2")
    prior.set_manual_cost_basis!(920)

    position = stock_position(units: "17").merge("currency" => "GBX", "price" => "1100", "average_purchase_price" => "930")
    2.times { sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0) }

    assert_equal prior.id, @account.reload.current_holdings.sole.id
    assert_equal [ "GBP", 11, 187 ], [ prior.reload.currency, prior.price, prior.amount ]
    assert_predicate prior, :cost_basis_locked?
    assert_equal [ "manual", BigDecimal("9.2"), BigDecimal("9.2"), 17 ],
      [ prior.cost_basis_source, prior.cost_basis, prior.cost_basis_locked_unit_cost, prior.cost_basis_locked_qty ]
  end

  test "pence history is converted once for this provider only and existing pound rows are left alone" do
    attrs = { security: securities(:aapl), account_provider: @snaptrade_account.account_provider,
      currency: "GBX", qty: 2, price: "1050", amount: "2100", cost_basis: "975", cost_basis_source: "provider" }
    old = @account.holdings.create!(**attrs, date: 3.days.ago.to_date)
    other = @account.holdings.create!(**attrs, account_provider: nil, date: 2.days.ago.to_date)
    overlap = @account.holdings.create!(**attrs, date: Date.yesterday)
    pounds = @account.holdings.create!(**attrs, date: Date.yesterday, currency: "GBP", price: 11, amount: 22, cost_basis: 10)

    position = stock_position(units: "2").merge("currency" => "GBX", "price" => "1125")
    2.times { sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0) }

    assert_equal [ "GBP", BigDecimal("10.5"), 21, BigDecimal("9.75") ], [ old.reload.currency, old.price, old.amount, old.cost_basis ]
    assert_equal [ "GBX", 2100 ], [ other.reload.currency, other.amount ]
    assert_equal [ "GBX", 2100 ], [ overlap.reload.currency, overlap.amount ]
    assert_equal [ "GBP", 22 ], [ pounds.reload.currency, pounds.amount ]
  end

  test "a pence position cannot claim another provider's pound row" do
    plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    other = @account.holdings.create!(security: securities(:aapl), account_provider: plaid,
      date: Date.current, currency: "GBP", qty: 3, price: 10, amount: 30)
    position = stock_position(units: "17").merge("currency" => "GBX", "price" => "1064.6", "average_purchase_price" => "920.5")
    DebugLogEntry.expects(:capture).with(has_entries(level: "warn", provider_key: "snaptrade", message: regexp_matches(/another provider/)))
    sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0)

    assert_equal [ plaid.id, 3, 30, nil ], [ other.reload.account_provider_id, other.qty, other.amount, other.cost_basis ]
  end

  test "converting GBX history preserves the investment statement's latest import day" do
    prior = travel_to(2.days.ago) do
      @account.holdings.create!(security: securities(:aapl), account_provider: @snaptrade_account.account_provider,
        date: Date.current, currency: "GBX", qty: 2, price: 1050, amount: 2100)
    end
    imported_at = prior.reload.updated_at
    position = stock_position(units: "2").merge("currency" => "GBX", "price" => "1100")

    sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0)

    current = Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation
    assert_equal [ Date.current ], current.pluck(:date)
    assert_equal 22, current.sum(:amount)
    assert_equal [ "GBP", 21, imported_at ], [ prior.reload.currency, prior.amount, prior.updated_at ]
  end

  test "a cached GBX position reuses the original locked row" do
    prior = @account.holdings.create!(security: securities(:aapl), account_provider: @snaptrade_account.account_provider,
      date: Date.current, currency: "GBX", qty: 2, price: 1050, amount: 2100)
    prior.set_manual_cost_basis!(920)
    position = stock_position(units: "2").merge("currency" => "GBX", "price" => "1100")

    sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0, last_holdings_sync: 2.hours.ago)

    assert_equal [ prior.id ], @account.reload.current_holdings.pluck(:id)
    assert_equal [ "GBP", 11, 22, BigDecimal("9.2") ], [ prior.reload.currency, prior.price, prior.amount, prior.cost_basis ]
    assert_predicate prior, :cost_basis_locked?
  end

  test "a remapped GBX position skips a pound collision on the locked security" do
    prior = @account.holdings.create!(security: securities(:aapl), account_provider: @snaptrade_account.account_provider,
      date: Date.current, currency: "GBX", qty: 2, price: 1050, amount: 2100)
    prior.remap_security!(securities(:msft))
    plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    other = @account.holdings.create!(security: securities(:msft), account_provider: plaid,
      date: Date.current, currency: "GBP", qty: 3, price: 10, amount: 30)
    position = stock_position(units: "2").merge("currency" => "GBX", "price" => "1100")

    sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0)

    assert_equal 2, @account.holdings.reload.count
    assert_equal [ "GBX", 2100, securities(:msft) ], [ prior.reload.currency, prior.amount, prior.security ]
    assert_predicate prior, :security_locked?
    assert_equal [ plaid.id, 3, 30 ], [ other.reload.account_provider_id, other.qty, other.amount ]
  end

  test "a GBX remap and locked basis carry past a historical pound collision" do
    provider = @snaptrade_account.account_provider
    prior, other = travel_to(1.day.ago) do
      row = @account.holdings.create!(security: securities(:aapl), account_provider: provider,
        date: Date.current, currency: "GBX", qty: 2, price: 1050, amount: 2100)
      row.remap_security!(securities(:msft))
      row.reload.set_manual_cost_basis!(920)
      plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
      pounds = @account.holdings.create!(security: securities(:msft), account_provider: plaid,
        date: Date.current, currency: "GBP", qty: 3, price: 10, amount: 30)
      [ row.reload, pounds.reload ]
    end
    history = [ prior.attributes, other.attributes ]
    position = stock_position(units: "2").merge("currency" => "GBX", "price" => "1100", "average_purchase_price" => "940")

    2.times { sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0) }

    today = @account.holdings.where(account_provider: provider, date: Date.current).sole
    assert_equal [ securities(:aapl), securities(:msft) ], [ today.provider_security, today.security ]
    assert_predicate today, :security_locked?
    assert_equal [ "GBP", 11, 22 ], [ today.currency, today.price, today.amount ]
    assert_equal [ "manual", BigDecimal("9.2") ], [ today.cost_basis_source, today.cost_basis ]
    assert_predicate today, :cost_basis_locked?
    assert_predicate today, :cost_basis_carried?
    assert_equal history, [ prior.reload.attributes, other.reload.attributes ]

    today.unlock_cost_basis!
    travel_to(1.day.from_now) do
      sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0)
      latest = @account.holdings.where(account_provider: provider, date: Date.current).sole
      assert_equal securities(:msft), latest.security
      assert_not_predicate latest, :cost_basis_locked?
      assert_equal BigDecimal("9.4"), latest.cost_basis
    end
  end

  test "a locked GBX row replaces today's calculated pound row and passes its basis on" do
    prior = store_shares!("GBX", lock: 920)
    store_shares!("GBP", provider: nil)

    2.times do
      sync_aapl!
      assert_equal prior.id, @account.holdings.reload.sole.id
      assert_locked_pounds "9.2", prior.reload
    end

    travel_to(1.day.from_now) do
      sync_aapl!
      assert_locked_pounds "9.2", @account.reload.current_holdings.sole
    end
  end

  test "a GBX row takes over the locked basis of the calculated pound row it replaces" do
    prior = store_shares!("GBX")
    store_shares!("GBP", provider: nil, lock: 8)

    2.times { sync_aapl! }

    assert_equal prior.id, @account.holdings.reload.sole.id
    assert_locked_pounds "8", prior.reload
    assert_equal [ 2, 8 ], [ prior.cost_basis_locked_qty, prior.cost_basis_locked_unit_cost ]
  end

  test "yesterday's locked GBX row passes its basis on when today already has a calculated pound row" do
    travel_to(1.day.ago) { store_shares!("GBX", lock: 920) }
    store_shares!("GBP", provider: nil)

    2.times { sync_aapl! }

    assert_locked_pounds "9.2", @account.reload.current_holdings.sole
  end

  test "today's calculated pound row keeps its basis when no lock is stored in pence" do
    travel_to(1.day.ago) { store_shares!("GBX") }
    calculated = store_shares!("GBP", provider: nil)
    calculated.update!(cost_basis: 8, cost_basis_source: "calculated")

    sync_aapl!

    assert_equal [ @snaptrade_account.account_provider, 8, "calculated" ],
      [ calculated.reload.account_provider, calculated.cost_basis, calculated.cost_basis_source ]
  end

  test "a locked mixed-case pence row is converted once and keeps its basis" do
    prior = store_shares!("GBx", lock: 920)

    2.times { sync_aapl!(currency: "GBx") }

    assert_equal prior.id, @account.holdings.reload.sole.id
    assert_locked_pounds "9.2", prior.reload
  end

  test "a pence position stored in both spellings for one day becomes one corrected row" do
    prior = store_shares!("GBx", lock: 920)
    prior.remap_security!(securities(:msft))
    store_shares!("GBX")

    2.times { sync_aapl! }

    assert_equal prior.id, @account.holdings.reload.sole.id
    assert_locked_pounds "9.2", prior.reload
    assert_equal securities(:msft), prior.security
  end

  test "pence rows of two positions on one security are left as they are" do
    travel_to(1.day.ago) do
      store_shares!("GBX").remap_security!(securities(:msft))
      store_shares!("GBx", security: securities(:msft), lock: 920)
    end

    assert_no_changes -> { @account.holdings.where(date: ...Date.current).order(:id).map(&:attributes) } do
      sync_aapl!
    end
    assert_equal securities(:msft), @account.holdings.find_by!(date: Date.current).security
  end

  %w[GBx GBP].each do |quote|
    test "a locked pence row another provider keeps from converting passes its basis on to a #{quote} quote" do
      travel_to(1.day.ago) do
        store_shares!("GBx", lock: 920)
        store_shares!("GBP", provider: AccountProvider.create!(account: @account, provider: plaid_accounts(:one)))
      end

      2.times { sync_aapl!(currency: quote) }

      assert_locked_pounds "9.2", @account.holdings.where(account_provider: @snaptrade_account.account_provider, date: Date.current).sole
    end
  end

  test "a skipped pence position does not keep a sold position open" do
    sync_positions!([ stock_position(securities(:msft).ticker) ])
    other = store_shares!("GBP", provider: AccountProvider.create!(account: @account, provider: plaid_accounts(:one)))

    sync_aapl!

    assert_equal [ other.id ], @account.reload.current_holdings.pluck(:id)
  end

  test "a skipped pence position closes once the broker reports no units" do
    prior = store_shares!("GBX")
    other = store_shares!("GBP", provider: AccountProvider.create!(account: @account, provider: plaid_accounts(:one)))

    sync_aapl!
    assert_equal 2, prior.reload.qty

    sync_aapl!(units: "0")
    assert_equal [ other.id ], @account.reload.current_holdings.pluck(:id)
  end

  test "a GBX position with cash in another currency keeps the API total" do
    position = stock_position(units: "10").merge("currency" => "GBX", "price" => "1000")
    balances = [
      { "currency" => { "code" => "GBP" }, "cash" => "10" },
      { "currency" => { "code" => "USD" }, "cash" => "100" }
    ]

    sync_positions!([ position ], total: 190, currency: "GBP", cash_balance: 10, raw_balances_payload: balances)

    assert_equal 190, @account.reload.balance
    assert_equal 10, @account.cash_balance
  end

  test "processor trusts API total for multi-currency holdings" do
    security = securities(:aapl)
    Account.any_instance.stubs(:set_current_balance)

    @snaptrade_account.update!(
      currency: "CHF",
      current_balance: BigDecimal("15000.00"),
      cash_balance: BigDecimal("1000.00"),
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => security.ticker, "description" => security.name }
          },
          "units" => "10",
          "price" => "150.00",
          "currency" => "USD",
          "average_purchase_price" => "125.50"
        }
      ],
      raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    @account.reload
    assert_equal BigDecimal("15000.00"), @account.balance
    assert_equal BigDecimal("1000.00"), @account.cash_balance
    assert_equal "CHF", @account.currency
  end

  # === /positions/all payload shape ===

  test "holdings processor creates holdings from a positions/all payload" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      raw_holdings_payload: [
        {
          "instrument" => {
            "kind" => "stock",
            "symbol" => security.ticker,
            "raw_symbol" => security.ticker,
            "description" => security.name,
            "currency" => "USD",
            "exchange" => "XNAS"
          },
          "units" => "10",
          "price" => "77.885",
          "cost_basis" => "30",
          "currency" => "USD"
        }
      ]
    )

    SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account).process

    holding = @account.holdings.find_by(security: security)
    assert_not_nil holding
    assert_equal BigDecimal("10"), holding.qty
    assert_equal BigDecimal("77.885"), holding.price
  end

  test "holdings processor reads cost_basis as a per-share value" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      raw_holdings_payload: [
        {
          "instrument" => { "kind" => "stock", "symbol" => security.ticker, "currency" => "USD" },
          "units" => "10",
          "price" => "77.885",
          "cost_basis" => "30",
          "currency" => "USD"
        }
      ]
    )

    SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account).process

    holding = @account.holdings.find_by(security: security)
    assert_not_nil holding
    assert_equal BigDecimal("30"), holding.cost_basis
    assert_equal "provider", holding.cost_basis_source
  end

  test "cash-equivalent positions are recognised in a positions/all payload" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      currency: "USD",
      cash_balance: BigDecimal("1000.00"),
      raw_holdings_payload: [
        {
          "instrument" => { "kind" => "mutualfund", "symbol" => security.ticker, "currency" => "USD" },
          "units" => "100",
          "price" => "1.00",
          "currency" => "USD",
          "cash_equivalent" => true
        }
      ]
    )

    assert_equal BigDecimal("100"), @snaptrade_account.cash_equivalent_position_value("USD")
  end

  test "option positions are valued per contract, short ones as a liability" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      currency: "USD",
      current_balance: BigDecimal("9999.00"),
      cash_balance: BigDecimal("1000.00"),
      raw_holdings_payload: [
        { "instrument" => { "kind" => "stock", "symbol" => security.ticker }, "units" => "10", "price" => "150.00", "currency" => "USD" },
        option_position("AAPL  261218C00240000", "CALL", units: "2", price: "5.10", cost_basis: "4.00"),
        option_position("AAPL  261218P00200000", "PUT", units: "-1", price: "2.00")
      ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    # 1500 stock + 2 x 510 long call - 1 x 200 short put + 1000 cash
    assert_equal BigDecimal("3320"), @account.reload.balance

    call = @account.holdings.joins(:security).find_by(securities: { ticker: "AAPL  261218C00240000" })
    assert_equal [ BigDecimal("2"), BigDecimal("510"), BigDecimal("1020"), BigDecimal("400") ],
                 [ call.qty, call.price, call.amount, call.cost_basis ]
    # Holdings cannot be negative, so the short leg only counts in the total
    assert_nil @account.holdings.joins(:security).find_by(securities: { ticker: "AAPL  261218P00200000" })
    assert_nil Security.find_by(ticker: "AAPL  261218P00200000")
  end

  test "a short option on its own reduces the total below a stale cash-only API total" do
    @snaptrade_account.update!(
      currency: "USD",
      current_balance: BigDecimal("1000.00"),
      cash_balance: BigDecimal("1000.00"),
      raw_holdings_payload: [ option_position("AAPL  261218P00200000", "PUT", units: "-1", price: "2.00") ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    # 1000 cash - 1 x 200 short put
    assert_equal BigDecimal("800"), @account.reload.balance
  end

  test "a short option next to an unpriced long keeps the API total" do
    @snaptrade_account.update!(
      currency: "USD",
      current_balance: BigDecimal("20900.00"),
      cash_balance: BigDecimal("1000.00"),
      raw_holdings_payload: [
        { "instrument" => { "kind" => "stock", "symbol" => securities(:aapl).ticker }, "units" => "100", "price" => nil, "currency" => "USD" },
        option_position("AAPL  261218C00240000", "CALL", units: "-1", price: "1.00")
      ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert_equal BigDecimal("20900"), @account.reload.balance
  end

  test "a short option next to a long without units keeps the API total" do
    @snaptrade_account.update!(
      currency: "USD",
      current_balance: BigDecimal("20900.00"),
      cash_balance: BigDecimal("1000.00"),
      raw_holdings_payload: [
        { "instrument" => { "kind" => "stock", "symbol" => securities(:aapl).ticker }, "units" => nil, "price" => "200.00", "currency" => "USD" },
        option_position("AAPL  261218C00240000", "CALL", units: "-1", price: "1.00")
      ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert_equal BigDecimal("20900"), @account.reload.balance
  end

  test "a short option next to cash in another currency keeps the API total" do
    @snaptrade_account.update!(
      currency: "USD",
      current_balance: BigDecimal("1680.00"),
      cash_balance: BigDecimal("1000.00"),
      raw_balances_payload: [
        { "currency" => { "code" => "USD" }, "cash" => "1000.00" },
        { "currency" => { "code" => "EUR" }, "cash" => "800.00" }
      ],
      raw_holdings_payload: [ option_position("AAPL  261218P00200000", "PUT", units: "-1", price: "2.00") ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    # The EUR cash is imported as a holding, not counted in 1000 - 200.
    assert_equal BigDecimal("1680"), @account.reload.balance
  end

  test "a cash-equivalent option is subtracted from cash at contract value" do
    @snaptrade_account.update!(
      raw_holdings_payload: [ option_position("AAPL  261218C00240000", "CALL", units: "2", price: "5.00").merge("cash_equivalent" => true) ]
    )

    assert_equal BigDecimal("1000"), @snaptrade_account.cash_equivalent_position_value("USD")
  end

  test "option positions use the contract multiplier and position currency" do
    @snaptrade_account.update!(
      raw_holdings_payload: [ option_position("XYZ   261218C00050000", "CALL", units: "3", price: "1.50", multiplier: "10", currency: "CAD") ]
    )

    SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account).process

    holding = @account.holdings.joins(:security).find_by!(securities: { ticker: "XYZ   261218C00050000" })
    assert_equal [ BigDecimal("15"), BigDecimal("45"), "CAD" ], [ holding.price, holding.amount, holding.currency ]
  end

  test "an option position without option_type still uses its contract multiplier" do
    @snaptrade_account.update!(raw_holdings_payload: [ option_position("XYZ   261218C00050000", nil, units: "3", price: "1.50") ])

    SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account).process

    holding = @account.holdings.joins(:security).find_by!(securities: { ticker: "XYZ   261218C00050000" })
    assert_equal BigDecimal("450"), holding.amount
  end

  test "position-created option security gets the trade importer's name and exchange" do
    occ = "AAPL  261218C00240000"
    @snaptrade_account.update!(
      currency: "USD",
      raw_holdings_payload: [ option_position(occ, "CALL", units: "2", price: "5.10") ],
      raw_activities_payload: [ {
        "id" => "b1", "type" => "BUY", "units" => 2, "price" => 4, "amount" => -800,
        "settlement_date" => 3.days.ago.to_date.to_s, "currency" => { "code" => "USD" },
        "option_symbol" => {
          "ticker" => occ, "option_type" => "CALL", "strike_price" => 240, "expiration_date" => "2026-12-18",
          "underlying_symbol" => { "symbol" => "AAPL", "exchange" => { "mic_code" => "XNAS" } }
        }
      } ]
    )

    # Holdings run before activities, so the position creates the security
    SnaptradeAccount::Processor.new(@snaptrade_account).process

    security = Security.find_by!(ticker: occ)
    assert_equal 1, Security.where(ticker: occ).count
    assert_equal [ "AAPL $240 CALL (2026-12-18)", "XNAS" ], [ security.name, security.exchange_mic ]
  end

  test "an expired contract is not carried through the reverse history walk" do
    buy = option_trade("b1", "BUY", units: 2, price: 4, amount: -800, date: "2026-12-01")
    expiry = option_trade("x1", "OPTIONEXPIRATION", units: -2, price: 0, amount: 0, date: "2026-12-21")
    travel_to(Date.new(2026, 12, 18)) { sync_positions!([ option_position(OCC, "CALL", units: "2", price: "5.10") ], [ buy ]) }

    travel_to(Date.new(2026, 12, 28)) do
      sync_positions!([], [ buy, expiry ])
      Holding::Materializer.new(@account.reload, strategy: :reverse).materialize_holdings

      assert_equal BigDecimal("2"), @account.holdings.find_by!(date: Date.new(2026, 12, 10)).qty
    end
  end

  test "an empty snapshot clears positions the broker stopped reporting" do
    travel_to(Date.new(2026, 12, 18)) { sync_positions!([ stock_position, option_position(OCC, "CALL", units: "2", price: "5.10") ]) }
    travel_to(Date.new(2026, 12, 28)) { sync_positions!([]) }

    assert_empty current_tickers
  end

  test "a position closed between two syncs on the same day leaves current holdings" do
    sync_positions!([ stock_position, stock_position(securities(:msft).ticker) ])
    sync_positions!([ stock_position, stock_position(securities(:msft).ticker, units: "-5") ]) # now short: no holding

    assert_equal [ securities(:aapl).ticker ], current_tickers
  end

  test "a position that fails to import is not cleared" do
    travel_to(1.day.ago) { sync_positions!([ stock_position ]) }
    SnaptradeAccount::HoldingsProcessor.any_instance.stubs(:process_holding).raises(StandardError)
    sync_positions!([ stock_position ])

    assert_equal [ securities(:aapl).ticker ], current_tickers
  end

  test "a position skipped for a null units or price is not cleared" do
    [ { "price" => nil }, { "units" => nil } ].each do |gap|
      travel_to(1.day.ago) { sync_positions!([ stock_position ]) }
      sync_positions!([ stock_position.merge(gap) ])

      assert_equal [ securities(:aapl).ticker ], current_tickers
    end
  end

  test "an empty snapshot is not trusted while the account total holds non-cash value" do
    travel_to(1.day.ago) { sync_positions!([ stock_position ]) }
    sync_positions!([], total: 2500)

    assert_equal [ securities(:aapl).ticker ], current_tickers
    assert_not @account.holdings.exists?(qty: 0)
  end

  test "an empty snapshot is trusted after 3 days whatever the total" do
    usd_only = [ { "currency" => { "code" => "USD" }, "cash" => 1000 } ]
    # Unlisted futures value, cents of unavailable cash, no total, CAD total vs USD cash
    [ { total: 1000.37 }, { total: 1000.42 }, { total: nil }, { total: 1360, currency: "CAD", raw_balances_payload: usd_only } ].each_with_index do |shape, i|
      travel_to(Date.new(2026, 12, 18) + i.months) { sync_positions!([ stock_position ], **shape) }
      travel_to(Date.new(2026, 12, 21) + i.months) { sync_positions!([], **shape) }
      assert_equal [ securities(:aapl).ticker ], current_tickers, shape.inspect

      travel_to(Date.new(2026, 12, 22) + i.months) { sync_positions!([], **shape) }
      assert_empty current_tickers, shape.inspect
    end
  end

  test "an empty snapshot does not clear positions on an account SnapTrade flags holdings_unavailable" do
    meta = { "sync_status" => { "holdings" => { "holdings_unavailable" => true } } }
    travel_to(Date.new(2026, 12, 18)) { sync_positions!([ stock_position ]) }
    travel_to(Date.new(2026, 12, 28)) { sync_positions!([], institution_metadata: meta) }

    assert_equal [ securities(:aapl).ticker ], current_tickers
  end

  test "a positions list this sync did not fetch does not clear positions" do
    travel_to(Date.new(2026, 12, 18)) { sync_positions!([ stock_position ]) }
    travel_to(Date.new(2026, 12, 28)) { sync_positions!([], last_holdings_sync: 2.hours.ago) }

    assert_equal [ securities(:aapl).ticker ], current_tickers
  end

  test "a row without a symbol that is not cash does not clear the other positions" do
    sync_positions!([ stock_position, stock_position(securities(:msft).ticker) ])
    sync_positions!([ stock_position, { "instrument" => { "kind" => "stock" }, "units" => "5", "price" => "300", "currency" => "USD" } ])

    assert_equal [ securities(:aapl).ticker, securities(:msft).ticker ].sort, current_tickers
  end

  test "a cash row without a symbol still lets sold positions clear" do
    sync_positions!([ stock_position, stock_position(securities(:msft).ticker) ])
    sync_positions!([ stock_position, { "instrument" => { "kind" => "cash", "code" => "USD" }, "units" => "1", "price" => "1", "currency" => "USD" } ])

    assert_equal [ securities(:aapl).ticker ], current_tickers
  end

  test "clearing a sold position leaves another source's row for the same security today" do
    travel_to(1.day.ago) { sync_positions!([ stock_position ]) }
    plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    other = @account.holdings.create!(security: securities(:aapl), date: Date.current, currency: "USD", qty: 5, price: 150, amount: 750,
                                      account_provider_id: plaid.id)
    sync_positions!([])

    assert_equal 5, other.reload.qty
  end

  test "an empty list kept against the account total is logged for support" do
    travel_to(1.day.ago) { sync_positions!([ stock_position ]) }

    Rails.logger.stubs(:warn)
    Rails.logger.expects(:warn).with(regexp_matches(/kept positions/)).at_least_once
    sync_positions!([], total: 2500)
    assert_equal [ securities(:aapl).ticker ], current_tickers
  end

  test "a calculated holding without a provider does not stop a sold position from clearing" do
    travel_to(1.day.ago) { sync_positions!([ stock_position ]) }
    sync_positions!([], total: 2500) # kept: the total still reports holdings
    @account.holdings.create!(security: securities(:aapl), date: Date.current, currency: "USD", qty: 10, price: 150, amount: 1500)
    sync_positions!([])

    assert_empty current_tickers
  end

  test "clearing a remapped position does not collide with today's calculated row" do
    travel_to(Date.new(2026, 12, 17)) do
      sync_positions!([ stock_position ])
      @account.holdings.find_by!(security: securities(:aapl)).remap_security!(securities(:msft))
    end
    travel_to(Time.zone.local(2026, 12, 18, 9)) do
      sync_positions!([], total: 2500)
      Holding::Materializer.new(@account.reload, strategy: :reverse).materialize_holdings
    end
    travel_to(Time.zone.local(2026, 12, 18, 15)) do
      assert_nothing_raised { sync_positions!([], total: 1000) }
      assert_empty current_tickers
    end
  end

  test "clearing a position keeps the user's cost-basis lock" do
    travel_to(Date.new(2026, 12, 17)) do
      sync_positions!([ stock_position ])
      @account.holdings.find_by!(security: securities(:aapl)).update!(cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true)
    end
    travel_to(Time.zone.local(2026, 12, 18, 9)) do
      sync_positions!([], total: 2500)
      Holding::Materializer.new(@account.reload, strategy: :reverse).materialize_holdings
    end
    travel_to(Time.zone.local(2026, 12, 18, 15)) do
      sync_positions!([], total: 1000)
      row = @account.holdings.find_by!(security: securities(:aapl), date: Date.current)
      assert row.cost_basis_locked
      assert_equal 42, row.cost_basis
    end
  end

  test "an empty list from a holdings_unavailable account is not logged" do
    travel_to(Date.new(2026, 12, 17)) { sync_positions!([ stock_position ]) }
    Rails.logger.stubs(:warn)
    Rails.logger.expects(:warn).with(regexp_matches(/kept positions/)).never
    travel_to(Date.new(2026, 12, 18)) do
      sync_positions!([], institution_metadata: { "sync_status" => { "holdings" => { "holdings_unavailable" => true } } })
    end
  end

  test "clearing a remapped position leaves another provider's row on the user's security" do
    travel_to(1.day.ago) do
      sync_positions!([ stock_position ])
      @account.holdings.find_by!(security: securities(:aapl)).remap_security!(securities(:msft))
    end
    plaid = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    other = @account.holdings.create!(security: securities(:msft), date: Date.current, currency: "USD", qty: 5, price: 1, amount: 5,
                                      account_provider_id: plaid.id)

    assert_nothing_raised { sync_positions!([]) }
    assert_equal 5, other.reload.qty
  end

  # === ActivitiesProcessor Tests ===

  test "activities processor maps BUY type to Buy label" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_buy_1",
          "type" => "BUY",
          "symbol" => { "symbol" => security.ticker, "description" => security.name },
          "units" => "10",
          "price" => "150.00",
          "amount" => "1500.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 1, result[:trades]
    trade_entry = @account.entries.find_by(external_id: "activity_buy_1")
    assert_not_nil trade_entry
    assert_equal "Buy", trade_entry.entryable.investment_activity_label
  end

  test "activities processor maps SELL type with negative quantity" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_sell_1",
          "type" => "SELL",
          "symbol" => { "symbol" => security.ticker },
          "units" => "5",
          "price" => "175.00",
          "amount" => "875.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 1, result[:trades]
    trade_entry = @account.entries.find_by(external_id: "activity_sell_1")
    assert trade_entry.entryable.qty.negative?
    assert_equal "Sell", trade_entry.entryable.investment_activity_label
  end

  test "activities processor handles DIVIDEND as cash transaction" do
    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_div_1",
          "type" => "DIVIDEND",
          "symbol" => { "symbol" => "AAPL" },
          "amount" => "25.50",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD",
          "description" => "AAPL Dividend Payment"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    tx_entry = @account.entries.find_by(external_id: "activity_div_1")
    assert_not_nil tx_entry
    assert_equal "Transaction", tx_entry.entryable_type
    assert_equal "Dividend", tx_entry.entryable.investment_activity_label
  end

  test "activities processor normalizes withdrawal as positive outflow amount" do
    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_withdraw_1",
          "type" => "WITHDRAWAL",
          "amount" => "1000.00",  # Provider sends positive
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    tx_entry = @account.entries.find_by(external_id: "activity_withdraw_1")
    assert_equal 1000.00, tx_entry.amount.to_f
  end

  test "activities processor skips activities without external_id" do
    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "type" => "DIVIDEND",
          "amount" => "50.00"
          # Missing "id" field
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 0, result[:transactions]
    assert_equal 0, result[:trades]
  end

  test "activities processor handles unmapped types as Other" do
    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_unknown_1",
          "type" => "UNKNOWN_TYPE_XYZ",
          "amount" => "100.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 1, result[:transactions]
    tx_entry = @account.entries.find_by(external_id: "activity_unknown_1")
    assert_equal "Other", tx_entry.entryable.investment_activity_label
  end

  test "activities processor is idempotent with same external_id" do
    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_idempotent_1",
          "type" => "DIVIDEND",
          "amount" => "75.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    processor.process
    processor.process  # Process again

    entries = @account.entries.where(external_id: "activity_idempotent_1")
    assert_equal 1, entries.count
  end

  test "activities processor handles SPLIT as zero-amount trade" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_split_1",
          "type" => "SPLIT",
          "symbol" => { "symbol" => security.ticker, "description" => security.name },
          "units" => "10",
          "price" => "150.00",
          "amount" => "1500.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 1, result[:trades]
    trade_entry = @account.entries.find_by(external_id: "activity_split_1")
    assert_not_nil trade_entry
    assert_equal "Other", trade_entry.entryable.investment_activity_label
    assert_equal 10, trade_entry.entryable.qty
    assert_equal 0.0, trade_entry.amount.to_f
  end

  test "activities processor handles internal cash transfers with proper inflow and outflow signs" do
    @snaptrade_account.update!(
      raw_activities_payload: [
        {
          "id" => "activity_xfer_in_1",
          "type" => "INTERNAL_CASH_TRANSFER_IN",
          "amount" => "500.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        },
        {
          "id" => "activity_xfer_out_1",
          "type" => "INTERNAL_CASH_TRANSFER_OUT",
          "amount" => "200.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    processor = SnaptradeAccount::ActivitiesProcessor.new(@snaptrade_account)
    result = processor.process

    assert_equal 2, result[:transactions]
    in_entry = @account.entries.find_by(external_id: "activity_xfer_in_1")
    assert_equal "Transfer", in_entry.entryable.investment_activity_label
    assert_equal(-500.00, in_entry.amount.to_f)

    out_entry = @account.entries.find_by(external_id: "activity_xfer_out_1")
    assert_equal "Transfer", out_entry.entryable.investment_activity_label
    assert_equal 200.00, out_entry.amount.to_f
  end

  # === Multi-currency cash (issue #1809) ===

  test "a cash-only deposit whose listing omits its valuation gets today's cash as its balance" do
    @snaptrade_account.update!(current_balance: 100, cash_balance: 100)
    @snaptrade_account.upsert_from_snaptrade!({
      "id" => @snaptrade_account.snaptrade_account_id, "name" => "Savings", "account_category" => "DEPOSIT", "balance" => {}
    })
    @snaptrade_account.upsert_balances!([ { "currency" => { "code" => "USD" }, "cash" => 125 } ])
    @snaptrade_account.take_total_from_cash!

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert_equal 125, @account.reload.balance
  end

  test "an all-cash investment whose listing omits its valuation gets today's cash as its balance" do
    @snaptrade_account.update!(current_balance: 100, cash_balance: 100)
    @snaptrade_account.upsert_from_snaptrade!({
      "id" => @snaptrade_account.snaptrade_account_id, "name" => "Brokerage", "account_category" => "INVESTMENT", "balance" => {}
    })
    @snaptrade_account.upsert_balances!([ { "currency" => { "code" => "USD" }, "cash" => 125 } ])
    @snaptrade_account.take_total_from_cash!

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert_equal 125, @account.reload.balance
  end

  test "an empty positions list does not close a deposit's position when the listing omits its valuation" do
    position = @account.holdings.create!(security: securities(:aapl), date: 1.day.ago.to_date, qty: 1, price: 75, amount: 75,
      currency: "USD", account_provider: @snaptrade_account.account_provider)
    @snaptrade_account.update!(current_balance: 100, cash_balance: 25)
    @snaptrade_account.upsert_from_snaptrade!({
      "id" => @snaptrade_account.snaptrade_account_id, "name" => "Savings", "account_category" => "DEPOSIT", "balance" => {}
    })
    @snaptrade_account.upsert_balances!([ { "currency" => { "code" => "USD" }, "cash" => 25 } ])
    @snaptrade_account.upsert_holdings_snapshot!([])
    @snaptrade_account.take_total_from_cash!

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert_equal 100, @snaptrade_account.reload.current_balance
    assert_not @account.holdings.exists?(security: position.security, qty: 0)
  end

  test "an earlier total that equals today's cash does not close a position when the listing omits its valuation" do
    position = @account.holdings.create!(security: securities(:aapl), date: 1.day.ago.to_date, qty: 1, price: 75, amount: 75,
      currency: "USD", account_provider: @snaptrade_account.account_provider)
    @snaptrade_account.update!(current_balance: 100, cash_balance: 25)
    @snaptrade_account.upsert_from_snaptrade!({
      "id" => @snaptrade_account.snaptrade_account_id, "name" => "Brokerage", "account_category" => "INVESTMENT", "balance" => {}
    })
    @snaptrade_account.upsert_balances!([ { "currency" => { "code" => "USD" }, "cash" => 100 } ])
    @snaptrade_account.upsert_holdings_snapshot!([])

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert_not @account.holdings.exists?(security: position.security, qty: 0)
  end

  test "upsert_balances! persists all entries and keeps the primary currency in cash_balance" do
    @snaptrade_account.update!(currency: "USD")

    # Primary (USD) is intentionally NOT first so this asserts the
    # account-currency selection actually resolves it via dig(:currency, :code)
    # on the string-keyed payload — not the `entries.first` fallback.
    @snaptrade_account.upsert_balances!([
      { "currency" => { "code" => "EUR" }, "cash" => "800.00" },
      { "currency" => { "code" => "USD" }, "cash" => "1500.00" }
    ])

    @snaptrade_account.reload
    assert_equal BigDecimal("1500.00"), @snaptrade_account.cash_balance, "primary (USD) cash stays in cash_balance"
    assert_equal 2, @snaptrade_account.raw_balances_payload.size, "all balance entries are persisted, not just the primary"

    non_primary = @snaptrade_account.non_primary_cash_entries
    assert_equal 1, non_primary.size
    assert_equal "EUR", non_primary.first[:currency]
  end

  test "holdings processor surfaces non-primary-currency cash as a synthetic holding" do
    @snaptrade_account.update!(
      currency: "USD",
      cash_balance: BigDecimal("1500.00"),
      raw_balances_payload: [
        { "currency" => { "code" => "USD" }, "cash" => "1500.00" },
        { "currency" => { "code" => "EUR" }, "cash" => "800.00" }
      ]
    )

    SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account).process

    eur_cash = @account.holdings.joins(:security).where(securities: { kind: "cash" }, currency: "EUR").order(date: :desc).first
    assert_not_nil eur_cash, "EUR cash must be imported as a synthetic cash holding"
    assert_equal BigDecimal("800"), eur_cash.qty
    assert eur_cash.security.cash?, "the holding's security is a synthetic cash security"

    usd_cash = @account.holdings.joins(:security).where(securities: { kind: "cash" }, currency: "USD").exists?
    assert_not usd_cash, "primary (USD) cash stays in cash_balance, not duplicated as a holding"
  end

  test "processor surfaces non-primary cash even when there are no security holdings" do
    @snaptrade_account.update!(
      currency: "USD",
      raw_holdings_payload: [],
      raw_balances_payload: [
        { "currency" => { "code" => "USD" }, "cash" => "1500.00" },
        { "currency" => { "code" => "EUR" }, "cash" => "800.00" }
      ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    eur_cash = @account.holdings.joins(:security).where(securities: { kind: "cash" }, currency: "EUR").exists?
    assert eur_cash, "processor must run the holdings processor so secondary-currency cash is surfaced even with no stock holdings"
  end

  # === Cash-equivalent positions (money market / sweep funds) ===
  #
  # SnapTrade includes money market funds in the balances endpoint's `cash`
  # figure AND returns them as positions with `cash_equivalent: true`.
  # Counting both inflates the account total (e.g. Fidelity SPAXX).

  test "processor does not double count cash-equivalent positions included in cash balance" do
    security = securities(:aapl)
    Account.any_instance.stubs(:set_current_balance)

    @snaptrade_account.update!(
      currency: "USD",
      cash_balance: BigDecimal("5000.00"),
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => "SPAXX", "description" => "Fidelity Government Money Market Fund" }
          },
          "units" => "4000",
          "price" => "1.00",
          "currency" => "USD",
          "cash_equivalent" => true
        },
        {
          "symbol" => {
            "symbol" => { "symbol" => security.ticker, "description" => security.name }
          },
          "units" => "10",
          "price" => "150.00",
          "currency" => "USD"
        }
      ],
      raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    @account.reload
    assert_equal BigDecimal("1000.00"), @account.cash_balance, "cash-equivalent position value must be subtracted from cash"
    assert_equal BigDecimal("6500.00"), @account.balance, "total must count the money market fund only once (1500 stock + 4000 MMF + 1000 cash)"

    spaxx = @account.holdings.joins(:security).where(securities: { ticker: "SPAXX" }).order(date: :desc).first
    assert_not_nil spaxx, "the cash-equivalent position is still imported as a holding"
    assert_equal BigDecimal("4000"), spaxx.amount

    debug_entries = DebugLogEntry.where(category: "provider_sync", provider_key: "snaptrade")
    assert_equal 1, debug_entries.count, "the exclusion is recorded once in /settings/debug"
    assert_equal "4000.0", debug_entries.first.metadata["cash_equivalent_value"]
  end

  test "cash balance may go negative when cash-equivalent value exceeds reported cash and is recorded for support" do
    Account.any_instance.stubs(:set_current_balance)

    # A stale holdings snapshot (or real margin) can make the cash-equivalent
    # value exceed reported cash. No floor is applied — negative cash is
    # legitimate for margin — but before/after values are recorded so support
    # can tell the two apart in /settings/debug.
    @snaptrade_account.update!(
      currency: "USD",
      cash_balance: BigDecimal("100.00"),
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => "SPAXX", "description" => "Fidelity Government Money Market Fund" }
          },
          "units" => "4000",
          "price" => "1.00",
          "currency" => "USD",
          "cash_equivalent" => true
        }
      ],
      raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    @account.reload
    assert_equal BigDecimal("-3900.00"), @account.cash_balance, "negative cash is preserved, not floored"

    entry = DebugLogEntry.where(category: "provider_sync", provider_key: "snaptrade").order(created_at: :desc).first
    assert_equal "100.0", entry.metadata["cash_balance_before"]
    assert_equal "-3900.0", entry.metadata["cash_balance_after"]
  end

  test "cash-equivalent positions are subtracted in the stored cash currency when it falls back to USD" do
    Account.any_instance.stubs(:set_current_balance)

    # CAD account with no CAD cash entry: upsert_balances!' USD fallback means
    # cash_balance is denominated in USD, so the USD money market fund must be
    # subtracted from it even though it doesn't match the account currency.
    @snaptrade_account.update!(
      currency: "CAD",
      current_balance: BigDecimal("10000.00"),
      cash_balance: BigDecimal("5000.00"),
      raw_balances_payload: [
        { "currency" => { "code" => "USD" }, "cash" => "5000.00" }
      ],
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => "SPAXX", "description" => "Fidelity Government Money Market Fund" }
          },
          "units" => "4000",
          "price" => "1.00",
          "currency" => "USD",
          "cash_equivalent" => true
        }
      ],
      raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account).process

    @account.reload
    assert_equal BigDecimal("1000.00"), @account.cash_balance, "USD cash-equivalent position must be subtracted from the USD-denominated cash balance"
    assert_equal BigDecimal("10000.00"), @account.balance, "multi-currency holdings still use the API total"
  end

  test "cash-equivalent positions in a non-primary currency reduce that currency's synthetic cash holding" do
    @snaptrade_account.update!(
      currency: "USD",
      cash_balance: BigDecimal("1500.00"),
      raw_balances_payload: [
        { "currency" => { "code" => "USD" }, "cash" => "1500.00" },
        { "currency" => { "code" => "EUR" }, "cash" => "800.00" }
      ],
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => "EURMM", "description" => "Euro Money Market Fund" }
          },
          "units" => "300",
          "price" => "1.00",
          "currency" => "EUR",
          "cash_equivalent" => true
        }
      ]
    )

    SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account).process

    eur_cash = @account.holdings.joins(:security).where(securities: { kind: "cash" }, currency: "EUR").order(date: :desc).first
    assert_not_nil eur_cash
    assert_equal BigDecimal("500"), eur_cash.qty, "EUR synthetic cash must exclude the EUR cash-equivalent position (800 - 300)"

    eur_mmf = @account.holdings.joins(:security).where(securities: { ticker: "EURMM" }).order(date: :desc).first
    assert_not_nil eur_mmf, "the EUR cash-equivalent position is still imported as a holding"
  end

  test "non-primary cash holding is not duplicated across repeated syncs" do
    @snaptrade_account.update!(
      currency: "USD",
      raw_balances_payload: [
        { "currency" => { "code" => "USD" }, "cash" => "1500.00" },
        { "currency" => { "code" => "EUR" }, "cash" => "800.00" }
      ]
    )

    2.times { SnaptradeAccount::HoldingsProcessor.new(@snaptrade_account).process }

    eur_cash = @account.holdings.joins(:security).where(securities: { kind: "cash" }, currency: "EUR")
    assert_equal 1, eur_cash.select(:external_id).distinct.count
  end

  # === Full Account Sync Integration ===

  test "processor stores a card's negative SnapTrade balance as a positive amount owed" do
    card = @family.accounts.create!(
      name: "Test Card",
      balance: 0,
      currency: "USD",
      accountable: CreditCard.new
    )
    @snaptrade_account.ensure_account_provider!(card)
    @snaptrade_account.update!(
      currency: "USD",
      current_balance: BigDecimal("-1455.44"),
      cash_balance: BigDecimal("-1455.44"),
      raw_holdings_payload: [],
      raw_activities_payload: [
        {
          "id" => "card_purchase",
          "type" => "POSDEBIT",
          "amount" => "-32.73",
          "description" => "Safeway",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    card.reload
    assert_equal BigDecimal("1455.44"), card.balance
    assert_equal BigDecimal("1455.44"), card.cash_balance
    assert_equal BigDecimal("32.73"), card.entries.find_by!(external_id: "card_purchase").amount
  end

  # A card synced before the sign fix holds its reading as SnapTrade sent it.
  test "a card's anchor from before the sign fix is turned around, not kept beside the new reading" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-1400.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-1455.44"), cash_balance: BigDecimal("-1455.44"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    card.reload
    readings = card.entries.where(entryable_type: "Valuation").order(:date).pluck(:amount)
    assert_equal BigDecimal("1455.44"), card.balance
    assert readings.none?(&:negative?), "no reading keeps the old sign: #{readings.map(&:to_s)}"
    assert_includes readings, BigDecimal("1400.00")
    assert_not_nil @snaptrade_account.reload.liability_signs_fixed_at
  end

  test "a card in credit keeps its negative anchor" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-20.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("15.00"), cash_balance: BigDecimal("15.00"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    assert_equal BigDecimal("-15.00"), card.reload.balance
    assert_includes card.entries.where(entryable_type: "Valuation").pluck(:amount), BigDecimal("-20.00")
  end

  test "a card's credit anchor from before the sign fix is turned around" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("20.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-10.00"), cash_balance: BigDecimal("-10.00"),
      raw_holdings_payload: [],
      raw_activities_payload: [
        {
          "id" => "card_purchase",
          "type" => "POSDEBIT",
          "amount" => "-30.00",
          "description" => "Safeway",
          "settlement_date" => (Date.current - 2).to_s,
          "currency" => "USD"
        }
      ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    card.reload
    readings = card.entries.where(entryable_type: "Valuation").pluck(:amount)
    assert_equal BigDecimal("10.00"), card.balance
    assert_includes readings, BigDecimal("-20.00")
    assert_not_includes readings, BigDecimal("20.00")
  end

  test "a card that went from credit to owing keeps its negative anchor" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-20.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-10.00"), cash_balance: BigDecimal("-10.00"),
      raw_holdings_payload: [],
      raw_activities_payload: [
        {
          "id" => "card_purchase",
          "type" => "POSDEBIT",
          "amount" => "-30.00",
          "description" => "Safeway",
          "settlement_date" => (Date.current - 2).to_s,
          "currency" => "USD"
        }
      ]
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    card.reload
    readings = card.entries.where(entryable_type: "Valuation").pluck(:amount)
    assert_equal BigDecimal("10.00"), card.balance
    assert_includes readings, BigDecimal("-20.00")
    assert_not_includes readings, BigDecimal("20.00")
  end

  test "after its first sync since the fix, a card's anchor is never turned around" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-20.00"), date: Date.current - 5)
    # A $30 purchase that never arrived from SnapTrade: the ledger alone would
    # say the card owed money on the anchor's date.
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-10.00"), cash_balance: BigDecimal("-10.00"),
      raw_holdings_payload: [], raw_activities_payload: [], liability_signs_fixed_at: 1.day.ago
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    readings = card.reload.entries.where(entryable_type: "Valuation").pluck(:amount)
    assert_equal BigDecimal("10.00"), card.balance
    assert_includes readings, BigDecimal("-20.00")
    assert_not_includes readings, BigDecimal("20.00")
  end

  test "a sync that finds the correction already done by an overlapping sync leaves the anchor alone" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-1400.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-1455.44"), cash_balance: BigDecimal("-1455.44"),
      raw_holdings_payload: [], raw_activities_payload: []
    )
    processor = SnaptradeAccount::Processor.new(@snaptrade_account.reload)
    SnaptradeAccount.where(id: @snaptrade_account.id).update_all(liability_signs_fixed_at: Time.current)

    processor.process

    assert_includes card.reload.entries.where(entryable_type: "Valuation").pluck(:amount), BigDecimal("-1400.00")
  end

  test "a loan's anchor from before the sign fix is turned around" do
    loan = @family.accounts.create!(name: "Line of credit", balance: 0, currency: "USD", accountable: Loan.new)
    @snaptrade_account.ensure_account_provider!(loan)
    loan.set_current_balance(BigDecimal("-100.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-100.00"), cash_balance: BigDecimal("-100.00"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    readings = loan.reload.entries.where(entryable_type: "Valuation").pluck(:amount)
    assert_equal BigDecimal("100.00"), loan.balance
    assert readings.none?(&:negative?), "no reading keeps the old sign: #{readings.map(&:to_s)}"
    assert_not_nil @snaptrade_account.reload.liability_signs_fixed_at
  end

  test "every reading a card's syncs left before the sign fix is turned around" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-1400.00"), date: Date.current - 6)
    card.set_current_balance(BigDecimal("-1450.00"), date: Date.current - 5)
    assert_equal 1, card.valuations.reconciliation.count
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-1455.44"), cash_balance: BigDecimal("-1455.44"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    readings = card.reload.entries.where(entryable_type: "Valuation").order(:date).pluck(:amount)
    assert_equal [ BigDecimal("1400.00"), BigDecimal("1450.00"), BigDecimal("1455.44") ], readings
  end

  test "a reading entered by hand in Sure's signs is kept while the sync's readings around it are turned" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-1400.00"), date: Date.current - 6)
    card.create_reconciliation(balance: BigDecimal("1420.00"), date: Date.current - 3)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-1455.44"), cash_balance: BigDecimal("-1455.44"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    readings = card.reload.entries.where(entryable_type: "Valuation").order(:date).pluck(:amount)
    assert_equal [ BigDecimal("1400.00"), BigDecimal("1420.00"), BigDecimal("1455.44") ], readings
  end

  test "readings recorded before SnapTrade was linked are left alone" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    card.entries.create!(
      date: Date.current - 7, name: "Manual balance update", amount: BigDecimal("-50.00"), currency: "USD",
      entryable: Valuation.new(kind: "reconciliation"), created_at: 2.days.ago
    )
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-1400.00"), date: Date.current - 6)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-1455.44"), cash_balance: BigDecimal("-1455.44"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    readings = card.reload.entries.where(entryable_type: "Valuation").order(:date).pluck(:amount)
    assert_equal [ BigDecimal("-50.00"), BigDecimal("1400.00"), BigDecimal("1455.44") ], readings
  end

  test "old readings are not judged from an import that left activities out" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    # A credit carried over from before; the $30 purchase since brings it to $10 owed
    card.set_current_balance(BigDecimal("-20.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-10.00"), cash_balance: BigDecimal("-10.00"),
      raw_holdings_payload: [],
      raw_activities_payload: [
        {
          "id" => "card_purchase",
          "type" => "POSDEBIT",
          "amount" => "-30.00",
          "description" => "Safeway",
          "settlement_date" => (Date.current - 2).to_s,
          "currency" => "USD"
        }
      ]
    )

    SnaptradeAccount::ActivitiesProcessor.any_instance.stubs(:process).returns({ trades: 0, transactions: 0, failed: 1 })
    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    assert_includes card.reload.entries.where(entryable_type: "Valuation").pluck(:amount), BigDecimal("-20.00")
    assert_nil @snaptrade_account.reload.liability_signs_fixed_at

    SnaptradeAccount::ActivitiesProcessor.any_instance.unstub(:process)
    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    assert_includes card.reload.entries.where(entryable_type: "Valuation").pluck(:amount), BigDecimal("-20.00")
    assert_not_nil @snaptrade_account.reload.liability_signs_fixed_at
  end

  # A failed fetch keeps the last payload, which can process cleanly but still
  # miss the purchase that explains the change.
  test "old readings are not judged after an activities fetch that failed" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    # A credit carried over from before; an unfetched $30 purchase brings it to $10 owed
    card.set_current_balance(BigDecimal("-20.00"), date: Date.current - 5)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-10.00"), cash_balance: BigDecimal("-10.00"),
      raw_holdings_payload: [], raw_activities_payload: [], activities_fetch_failed: true
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    assert_includes card.reload.entries.where(entryable_type: "Valuation").pluck(:amount), BigDecimal("-20.00")
    assert_nil @snaptrade_account.reload.liability_signs_fixed_at
  end

  # jjmata's example: a refund imported after the latest reading belongs to the
  # interval after it, not also to the one before.
  test "each interval counts only the flows its later reading had seen" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    @snaptrade_account.account_provider.update_columns(created_at: 4.days.ago)
    travel_to 3.days.ago do
      card.set_current_balance(BigDecimal("20.00"), date: Date.current) # a $20 credit, stored pre-fix as +20
    end
    travel_to 2.days.ago do
      card.entries.create!(date: Date.current, name: "Purchase", amount: BigDecimal("30.00"), currency: "USD", entryable: Transaction.new)
      card.set_current_balance(BigDecimal("-10.00"), date: Date.current) # $10 owed, stored pre-fix as -10
    end
    travel_to 2.days.ago + 1.hour do
      card.entries.create!(date: Date.current, name: "Refund", amount: BigDecimal("-50.00"), currency: "USD", entryable: Transaction.new)
    end
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("40.00"), cash_balance: BigDecimal("40.00"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    readings = card.reload.entries.where(entryable_type: "Valuation").order(:date).pluck(:amount)
    assert_equal [ BigDecimal("-20.00"), BigDecimal("10.00"), BigDecimal("-40.00") ], readings
  end

  test "a repair that stops at a reading it can't judge is tried again, not marked done" do
    card = @family.accounts.create!(name: "Test Card", balance: 0, currency: "USD", accountable: CreditCard.new)
    @snaptrade_account.ensure_account_provider!(card)
    card.set_current_balance(BigDecimal("-1400.00"), date: Date.current - 6)
    card.set_current_balance(BigDecimal("-1450.00"), date: Date.current - 5)
    # A flow in another currency between the two readings: the ledger can't judge the older one
    card.entries.create!(date: Date.current - 6, name: "Abroad", amount: BigDecimal("20.00"), currency: "EUR", entryable: Transaction.new)
    @snaptrade_account.update!(
      currency: "USD", current_balance: BigDecimal("-1455.44"), cash_balance: BigDecimal("-1455.44"),
      raw_holdings_payload: [], raw_activities_payload: []
    )

    SnaptradeAccount::Processor.new(@snaptrade_account.reload).process

    readings = card.reload.entries.where(entryable_type: "Valuation").order(:date).pluck(:amount)
    assert_equal [ BigDecimal("-1400.00"), BigDecimal("1450.00"), BigDecimal("1455.44") ], readings
    assert_nil @snaptrade_account.reload.liability_signs_fixed_at
  end

  test "processor synchronizes balances, holdings, and activities end-to-end without cash distortion" do
    security = securities(:aapl)

    @snaptrade_account.update!(
      currency: "USD",
      current_balance: BigDecimal("5000.00"),
      cash_balance: BigDecimal("1500.00"),
      raw_holdings_payload: [
        {
          "symbol" => {
            "symbol" => { "symbol" => security.ticker, "description" => security.name }
          },
          "units" => "20",
          "price" => "175.00",
          "currency" => "USD"
        }
      ],
      raw_activities_payload: [
        {
          "id" => "activity_full_split",
          "type" => "SPLIT",
          "symbol" => { "symbol" => security.ticker },
          "units" => "10",
          "price" => "175.00",
          "amount" => "1750.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        },
        {
          "id" => "activity_full_xfer",
          "type" => "INTERNAL_CASH_TRANSFER_IN",
          "amount" => "300.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    result = SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert result[:holdings_processed]
    assert result[:activities_processed]

    @account.reload
    assert_equal BigDecimal("5000.00"), @account.balance
    assert_equal BigDecimal("1500.00"), @account.cash_balance

    holding = @account.holdings.find_by(security: security)
    assert_not_nil holding
    assert_equal BigDecimal("20"), holding.qty

    split_entry = @account.entries.find_by(external_id: "activity_full_split")
    assert_not_nil split_entry
    assert_equal "Other", split_entry.entryable.investment_activity_label
    assert_equal 0.0, split_entry.amount.to_f

    xfer_entry = @account.entries.find_by(external_id: "activity_full_xfer")
    assert_not_nil xfer_entry
    assert_equal "Transfer", xfer_entry.entryable.investment_activity_label
    assert_equal(-300.00, xfer_entry.amount.to_f)
  end

  test "processor cleanly reclassifies pre-existing activity from transaction to trade on resync" do
    security = securities(:aapl)

    # 1. Simulate an entry already synced as a Transaction under old code
    stale_entry = @account.entries.create!(
      external_id: "resync_split_001",
      source: "snaptrade",
      amount: 1750.00,
      currency: "USD",
      date: Date.current,
      name: "DISTRIBUTION AAPL",
      entryable: Transaction.new(investment_activity_label: "Other")
    )
    stale_id = stale_entry.id

    # 2. Configure raw payloads for the next sync
    @snaptrade_account.update!(
      raw_holdings_payload: [],
      raw_activities_payload: [
        {
          "id" => "resync_split_001",
          "type" => "SPLIT",
          "symbol" => { "symbol" => security.ticker },
          "units" => "10",
          "price" => "0.0",
          "amount" => "1750.00",
          "settlement_date" => Date.current.to_s,
          "currency" => "USD"
        }
      ]
    )

    # 3. Run full account processor
    result = SnaptradeAccount::Processor.new(@snaptrade_account).process

    assert result[:activities_processed]

    # 4. Verify stale entry was reclassified to Trade
    entry = @account.entries.find_by(external_id: "resync_split_001", source: "snaptrade")
    assert_not_nil entry
    assert_not_equal stale_id, entry.id
    assert entry.entryable.is_a?(Trade)
    assert_equal BigDecimal("10"), entry.entryable.qty
    assert_equal 0.0, entry.amount.to_f
    assert_equal 0.0, entry.entryable.price.to_f
  end

  test "reverse-synced history holds shares deposited as OTHER only until they are sold" do
    # Twice, shares vest with no price and no cash, are sold, and the proceeds
    # leave the account; nothing is held now. The second deposit settles before
    # its trade date.
    @snaptrade_account.update!(
      current_balance: 0,
      cash_balance: 0,
      raw_holdings_payload: [],
      raw_activities_payload: [
        snaptrade_activity("vest_1", "OTHER", 40, units: 10, price: 0, amount: 0),
        snaptrade_activity("sale_1", "SELL", 39, units: -10, price: 100, amount: 1000),
        snaptrade_activity("payout_1", "TRANSFER", 37, amount: -1000),
        snaptrade_activity("vest_2", "OTHER", 20, trade_days_ago: 17, units: 5, price: 0, amount: 0),
        snaptrade_activity("sale_2", "SELL", 16, units: -5, price: 90, amount: 449, fee: 1),
        snaptrade_activity("payout_2", "TRANSFER", 14, amount: -449)
      ]
    )

    reverse_sync!

    held = [ 41, 40, 39, 30, 21, 20, 17, 16, 0 ].index_with { |days_ago| held_qty(days_ago) }
    assert_equal({ 41 => 0, 40 => 10, 39 => 0, 30 => 0, 21 => 0, 20 => 5, 17 => 5, 16 => 0, 0 => 0 }, held)

    # With no market prices, a deposit day is valued at the nearest price the
    # account has: the first at the sale that follows it, the second at the
    # last one before it.
    balance = [ 41, 40, 39, 38, 37, 30, 20, 17, 16, 15, 14, 0 ].index_with { |days_ago| balance_on(days_ago) }
    assert_equal({ 41 => 0, 40 => 1000, 39 => 1000, 38 => 1000, 37 => 0, 30 => 0, 20 => 500, 17 => 500, 16 => 449, 15 => 449, 14 => 0, 0 => 0 }, balance,
                 "the shares until their sale, then the proceeds until they leave")
    assert_no_negative_history

    sale = @account.entries.find_by!(external_id: "sale_1").entryable
    assert_nil sale.realized_gain_loss, "shares that arrived at no known cost claim no gain when sold"

    synced_once = synced_series
    reverse_sync!
    assert_equal synced_once, synced_series, "a second sync changes nothing"
  end

  test "a position held across a share movement at no price keeps its value without market prices" do
    @snaptrade_account.update!(
      current_balance: 10945,
      cash_balance: 0,
      raw_holdings_payload: [ snaptrade_position("RSUCO", 99.5, 110) ],
      raw_activities_payload: [
        snaptrade_activity("deposit", "CONTRIBUTION", 61, amount: 10000),
        snaptrade_activity("buy", "BUY", 60, units: 100, price: 100, amount: -10000),
        snaptrade_activity("removed", "OTHER", 30, units: -0.5, price: 0, amount: 0)
      ]
    )

    reverse_sync!

    assert_equal BigDecimal("100"), held_qty(31)
    assert_equal BigDecimal("99.5"), held_qty(30)
    assert_equal 9950, holdings_value(30), "valued at the last price the account has, not at the movement's zero"
    assert_equal 9950, holdings_value(1)
  end

  test "shares kept from a vest with a same-day sell-to-cover are valued at the sale price" do
    @snaptrade_account.update!(
      current_balance: 3600,
      cash_balance: 0,
      raw_holdings_payload: [ snaptrade_position("RSUCO", 60, 60) ],
      raw_activities_payload: [
        snaptrade_activity("vest", "OTHER", 30, units: 100, price: 0, amount: 0),
        snaptrade_activity("sell_to_cover", "SELL", 30, units: -40, price: 50, amount: 2000),
        snaptrade_activity("tax_out", "TRANSFER", 29, amount: -2000)
      ]
    )

    reverse_sync!

    assert_equal BigDecimal("0"), held_qty(31)
    assert_equal BigDecimal("60"), held_qty(30)
    assert_equal 3000, holdings_value(30), "the deposit's zero is not the day's price"
    assert_equal 3000, holdings_value(1)
  end

  test "a same-day journal out and back in leaves the cost basis and realized gain alone" do
    @snaptrade_account.update!(
      current_balance: 12500,
      cash_balance: 6000,
      raw_holdings_payload: [ snaptrade_position("RSUCO", 50, 130) ],
      raw_activities_payload: [
        snaptrade_activity("deposit", "CONTRIBUTION", 61, amount: 10000),
        snaptrade_activity("buy", "BUY", 60, units: 100, price: 100, amount: -10000),
        snaptrade_activity("journal_out", "JOURNAL", 30, units: -100, price: 110, amount: 0),
        snaptrade_activity("journal_in", "JOURNAL", 30, units: 100, price: 110, amount: 0),
        snaptrade_activity("sale", "SELL", 10, units: -50, price: 120, amount: 6000)
      ]
    )

    reverse_sync!

    assert_equal BigDecimal("100"), @account.holdings.find_by!(date: 20.days.ago.to_date).cost_basis
    gain = @account.entries.find_by!(external_id: "sale").entryable.realized_gain_loss
    assert_equal Money.new(1000, "USD"), gain&.value
  end

  test "shares deposited as OTHER and moved out as TRANSFER both move the history" do
    security = Security.create!(ticker: "RSUCO", name: "RSU Co")
    (71.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 100) }

    @snaptrade_account.update!(
      current_balance: 100,
      cash_balance: 100,
      raw_holdings_payload: [],
      raw_activities_payload: [
        snaptrade_activity("deposit", "CONTRIBUTION", 70, amount: 100),
        snaptrade_activity("vest", "OTHER", 40, units: 10, price: 0, amount: 0),
        snaptrade_activity("moved_out", "TRANSFER", 35, units: -10, price: 0)
      ]
    )

    reverse_sync!

    held = [ 50, 41, 40, 36, 35, 0 ].index_with { |days_ago| held_qty(days_ago) }
    assert_equal({ 50 => 0, 41 => 0, 40 => 10, 36 => 10, 35 => 0, 0 => 0 }, held)
    assert_equal 100, balance_on(50)
    assert_equal 1100, balance_on(38)
    assert_no_negative_history
  end

  test "a deposit dated after the sale of its own shares does not leave negative holdings" do
    @snaptrade_account.update!(
      current_balance: 0,
      cash_balance: 0,
      raw_holdings_payload: [],
      raw_activities_payload: [
        snaptrade_activity("vest", "OTHER", 28, trade_days_ago: 30, units: 10, price: 0, amount: 0),
        snaptrade_activity("sale", "SELL", 29, trade_days_ago: 30, units: -10, price: 100, amount: 1000),
        snaptrade_activity("payout", "TRANSFER", 25, amount: -1000)
      ]
    )

    reverse_sync!

    held = [ 31, 30, 29, 28, 0 ].index_with { |days_ago| held_qty(days_ago) }
    assert_equal({ 31 => 0, 30 => 10, 29 => 0, 28 => 0, 0 => 0 }, held)
    assert_equal 1000, balance_on(30)
    assert_no_negative_history
  end

  test "shares moved out are not booked before the buy that delivered them" do
    @snaptrade_account.update!(
      current_balance: 0,
      cash_balance: 0,
      raw_holdings_payload: [],
      raw_activities_payload: [
        snaptrade_activity("deposit", "CONTRIBUTION", 10, amount: 1000),
        snaptrade_activity("buy", "BUY", 4, trade_days_ago: 5, units: 10, price: 100, amount: -1000),
        snaptrade_activity("moved_out", "TRANSFER_OUT", 3, trade_days_ago: 5, units: 10, price: 0)
      ]
    )

    reverse_sync!

    held = [ 5, 4, 3, 0 ].index_with { |days_ago| held_qty(days_ago) }
    assert_equal({ 5 => 0, 4 => 10, 3 => 0, 0 => 0 }, held)
    assert_no_negative_history
  end

  test "shares moved in after the provider priced the position at nothing are not valued at an older price" do
    security = Security.create!(ticker: "RSUCO", name: "RSU Co")
    # An earlier sync's snapshot, once the position had become worthless
    @account.holdings.create!(security: security, date: 20.days.ago.to_date, qty: 100, price: 0, amount: 0, currency: "USD",
                              account_provider: @snaptrade_account.account_provider)

    @snaptrade_account.update!(
      current_balance: 0,
      cash_balance: 0,
      raw_holdings_payload: [ snaptrade_position("RSUCO", 150, 0) ],
      raw_activities_payload: [
        snaptrade_activity("buy", "BUY", 40, units: 100, price: 10, amount: -1000),
        snaptrade_activity("moved_in", "TRANSFER_IN", 10, units: 50, price: 0)
      ]
    )

    reverse_sync!

    assert_equal BigDecimal("150"), held_qty(5)
    assert_equal 0, holdings_value(5), "the provider's zero, not the price paid before it"
  end

  private

    OCC = "AAPL  261218C00240000".freeze

    def sync_positions!(positions, activities = [], total: 1000, **attrs)
      @snaptrade_account.update!(currency: "USD", cash_balance: 1000, current_balance: total, last_holdings_sync: Time.current,
        raw_holdings_payload: positions, raw_activities_payload: activities, **attrs)
      SnaptradeAccount::Processor.new(@snaptrade_account.reload).process
    end

    # 2 shares today at 10.50 pounds each, stored in the given currency
    def store_shares!(currency, security: securities(:aapl), provider: @snaptrade_account.account_provider, lock: nil)
      price = currency == "GBP" ? BigDecimal("10.5") : 1050
      holding = @account.holdings.create!(security: security, account_provider: provider,
        date: Date.current, currency: currency, qty: 2, price: price, amount: 2 * price)
      holding.set_manual_cost_basis!(lock) if lock
      holding
    end

    # The same shares quoted at 11 pounds each, bought at 9.40
    def sync_aapl!(currency: "GBX", units: "2")
      price, cost = currency == "GBP" ? %w[11 9.4] : %w[1100 940]
      position = stock_position(units: units).merge("currency" => currency, "price" => price, "average_purchase_price" => cost)
      sync_positions!([ position ], total: nil, currency: "GBP", cash_balance: 0)
    end

    def assert_locked_pounds(cost_basis, holding)
      assert_equal [ Date.current, "GBP", 22, "manual", BigDecimal(cost_basis) ],
        [ holding.date, holding.currency, holding.amount, holding.cost_basis_source, holding.cost_basis ]
      assert_predicate holding, :cost_basis_locked?
    end

    def current_tickers
      @account.reload.current_holdings.map { |h| h.security.ticker }.sort
    end

    def stock_position(ticker = securities(:aapl).ticker, units: "10")
      { "instrument" => { "kind" => "stock", "symbol" => ticker }, "units" => units, "price" => "150.00", "currency" => "USD" }
    end

    def option_trade(id, type, units:, price:, amount:, date:)
      { "id" => id, "type" => type, "units" => units, "price" => price, "amount" => amount, "trade_date" => date,
        "settlement_date" => date, "currency" => { "code" => "USD" },
        "option_symbol" => { "ticker" => OCC, "option_type" => "CALL", "strike_price" => 240, "expiration_date" => "2026-12-18",
          "underlying_symbol" => { "symbol" => "AAPL", "exchange" => { "mic_code" => "XNAS" } } } }
    end

    # Shaped like a SnapTrade /positions/all OptionInstrument position
    def option_position(symbol, option_type, units:, price:, cost_basis: nil, multiplier: "100", currency: "USD")
      {
        "instrument" => {
          "kind" => "option", "symbol" => symbol, "option_type" => option_type,
          "strike_price" => "240", "expiration_date" => "2026-12-18", "multiplier" => multiplier,
          "underlying" => { "kind" => "stock", "symbol" => symbol.split.first, "exchange" => "XNAS", "currency" => currency }
        },
        "units" => units, "price" => price, "cost_basis" => cost_basis, "currency" => currency
      }
    end

    # A SnapTrade activity settling `days_ago`, in the made-up security RSUCO when it has units
    def snaptrade_activity(id, type, days_ago, trade_days_ago: days_ago, units: nil, price: nil, amount: nil, fee: nil)
      {
        "id" => id,
        "type" => type,
        "symbol" => (units ? { "symbol" => "RSUCO", "description" => "RSU Co" } : nil),
        "units" => units,
        "price" => price,
        "amount" => amount,
        "fee" => fee,
        "trade_date" => trade_days_ago.days.ago.to_date.to_s,
        "settlement_date" => days_ago.days.ago.to_date.to_s,
        "currency" => { "code" => "USD" }
      }
    end

    def snaptrade_position(ticker, units, price)
      {
        "symbol" => { "symbol" => { "symbol" => ticker, "description" => "#{ticker} Co" } },
        "units" => units.to_s,
        "price" => price.to_s,
        "currency" => "USD"
      }
    end

    def reverse_sync!
      SnaptradeAccount::Processor.new(@snaptrade_account.reload).process
      Balance::Materializer.new(@account.reload, strategy: :reverse).materialize_balances
    end

    def held_qty(days_ago)
      @account.holdings.where(date: days_ago.days.ago.to_date).sum(:qty)
    end

    def holdings_value(days_ago)
      @account.holdings.where(date: days_ago.days.ago.to_date).sum(:amount)
    end

    def balance_on(days_ago)
      @account.balances.find_by!(date: days_ago.days.ago.to_date).balance
    end

    def assert_no_negative_history
      assert @account.balances.where("balance < 0 OR cash_balance < 0").none?, "no day has a negative balance"
      assert @account.holdings.where("qty < 0").none?, "no day holds negative shares"
    end

    def synced_series
      [
        @account.entries.order(:id).pluck(:id, :amount),
        @account.holdings.order(:date).pluck(:date, :qty, :amount),
        @account.balances.order(:date).pluck(:date, :balance, :cash_balance)
      ]
    end
end
