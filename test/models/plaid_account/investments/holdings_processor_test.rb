require "test_helper"

class PlaidAccount::Investments::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @plaid_account = plaid_accounts(:one)
    @security_resolver = PlaidAccount::Investments::SecurityResolver.new(@plaid_account)
  end

  test "creates holding records from Plaid holdings snapshot" do
    test_investments_payload = {
      securities: [], # mocked
      holdings: [
        {
          "security_id" => "123",
          "quantity" => 100,
          "institution_price" => 100,
          "iso_currency_code" => "USD",
          "institution_price_as_of" => 1.day.ago.to_date
        },
        {
          "security_id" => "456",
          "quantity" => 200,
          "institution_price" => 200,
          "iso_currency_code" => "USD"
        }
      ],
      transactions: [] # not relevant for test
    }

    @plaid_account.update!(raw_holdings_payload: test_investments_payload)

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "123")
                      .returns(
                        OpenStruct.new(
                          security: securities(:aapl),
                          cash_equivalent?: false,
                          brokerage_cash?: false
                        )
                      )

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "456")
                      .returns(
                        OpenStruct.new(
                          security: securities(:msft),
                          cash_equivalent?: false,
                          brokerage_cash?: false
                        )
                      )

    processor = PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: @security_resolver)

    assert_difference "Holding.count", 2 do
      processor.process
    end

    # Both rows share the snapshot's date, so they are found by security
    # rather than by their position in a date order
    holdings = Holding.where(account: @plaid_account.current_account)
    dated = holdings.find_by!(security: securities(:aapl))
    undated = holdings.find_by!(security: securities(:msft))

    assert_equal 100, dated.qty
    assert_equal 100, dated.price
    assert_equal "USD", dated.currency
    assert_equal 1.day.ago.to_date, dated.date

    assert_equal 200, undated.qty
    assert_equal 200, undated.price
    assert_equal "USD", undated.currency
    # The undated entry is written on the snapshot's date, not on today
    assert_equal 1.day.ago.to_date, undated.date
  end

  test "uses the supplied snapshot currency when a holding omits its own currency" do
    account = @plaid_account.current_account
    account.update!(currency: "USD")
    holding_date = 5.days.ago.to_date
    @plaid_account.update!(
      currency: "EUR",
      raw_holdings_payload: {
        securities: [],
        holdings: [
          {
            "security_id" => "123",
            "quantity" => 1,
            "institution_price" => 10,
            "institution_price_as_of" => holding_date
          }
        ],
        transactions: []
      }
    )

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "123")
                      .returns(
                        OpenStruct.new(
                          security: securities(:aapl),
                          cash_equivalent?: false,
                          brokerage_cash?: false
                        )
                      )

    processor = PlaidAccount::Investments::HoldingsProcessor.new(
      @plaid_account,
      security_resolver: @security_resolver,
      currency: @plaid_account.currency
    )
    processor.process

    holding = Holding.find_by!(account: account, security: securities(:aapl), date: holding_date)
    assert_equal "EUR", holding.currency
  end

  # Users cannot delete Plaid holdings (PlaidAdapter#can_delete_holdings? is
  # false), but a sync retires Plaid's own rows dated after its snapshot: they
  # would stay the newest provider date and hide the snapshot just written.
  test "retires Plaid's own holdings later than the snapshot" do
    account = @plaid_account.current_account

    # Create account_provider
    account_provider = AccountProvider.create!(
      account: account,
      provider: @plaid_account
    )

    # Create a third security for testing
    third_security = Security.create!(ticker: "GOOGL", name: "Google", exchange_operating_mic: "XNAS", country_code: "US")

    # A later AAPL row from an earlier sync whose snapshot was today
    future_aapl_holding = account.holdings.create!(
      security: securities(:aapl),
      date: Date.current,
      qty: 80,
      price: 180,
      amount: 14400,
      currency: "USD",
      account_provider_id: account_provider.id
    )

    # Plaid returns holdings priced one and two days ago, so the snapshot is
    # yesterday's and today's holding is later than it
    test_investments_payload = {
      securities: [],
      holdings: [
        {
          "security_id" => "current",
          "quantity" => 50,
          "institution_price" => 50,
          "iso_currency_code" => "USD",
          "institution_price_as_of" => 1.day.ago.to_date
        },
        {
          "security_id" => "clean",
          "quantity" => 75,
          "institution_price" => 75,
          "iso_currency_code" => "USD",
          "institution_price_as_of" => 2.days.ago.to_date
        },
        {
          "security_id" => "past",
          "quantity" => 100,
          "institution_price" => 100,
          "iso_currency_code" => "USD",
          "institution_price_as_of" => 2.days.ago.to_date
        }
      ],
      transactions: []
    }

    @plaid_account.update!(raw_holdings_payload: test_investments_payload)

    # Mock security resolver for all three securities
    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "current")
                      .returns(OpenStruct.new(security: securities(:msft), cash_equivalent?: false, brokerage_cash?: false))

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "clean")
                      .returns(OpenStruct.new(security: third_security, cash_equivalent?: false, brokerage_cash?: false))

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "past")
                      .returns(OpenStruct.new(security: securities(:aapl), cash_equivalent?: false, brokerage_cash?: false))

    processor = PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: @security_resolver)
    processor.process

    assert_equal 3, account.holdings.count
    assert_not account.holdings.exists?(future_aapl_holding.id)
    assert_equal 1.day.ago.to_date, account.latest_provider_holdings_snapshot_date

    # Should have the correct holdings from Plaid
    assert account.holdings.exists?(security: securities(:msft), date: 1.day.ago.to_date, qty: 50)
    assert account.holdings.exists?(security: third_security, date: 1.day.ago.to_date, qty: 75)
    assert account.holdings.exists?(security: securities(:aapl), date: 1.day.ago.to_date, qty: 100)
  end

  test "continues processing other holdings when security resolution fails" do
    test_investments_payload = {
      securities: [],
      holdings: [
        {
          "security_id" => "fail",
          "quantity" => 100,
          "institution_price" => 100,
          "iso_currency_code" => "USD"
        },
        {
          "security_id" => "success",
          "quantity" => 200,
          "institution_price" => 200,
          "iso_currency_code" => "USD"
        }
      ],
      transactions: []
    }

    @plaid_account.update!(raw_holdings_payload: test_investments_payload)

    # First security fails to resolve
    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "fail")
                      .returns(OpenStruct.new(security: nil))

    # Second security succeeds
    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "success")
                      .returns(OpenStruct.new(security: securities(:aapl)))

    processor = PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: @security_resolver)

    # Should create only 1 holding (the successful one)
    assert_difference "Holding.count", 1 do
      processor.process
    end

    # Should have created the successful holding
    assert @plaid_account.current_account.holdings.exists?(security: securities(:aapl), qty: 200)
  end

  test "handles string values and computes amount using BigDecimal arithmetic" do
    test_investments_payload = {
      securities: [],
      holdings: [
        {
          "security_id" => "string_values",
          "quantity" => "10.5",
          "institution_price" => "150.75",
          "iso_currency_code" => "USD",
          "institution_price_as_of" => "2025-01-15"
        }
      ],
      transactions: []
    }

    @plaid_account.update!(raw_holdings_payload: test_investments_payload)

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "string_values")
                      .returns(OpenStruct.new(security: securities(:aapl)))

    processor = PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: @security_resolver)

    assert_difference "Holding.count", 1 do
      processor.process
    end

    holding = @plaid_account.current_account.holdings.find_by(
      security: securities(:aapl),
      date: Date.parse("2025-01-15"),
      currency: "USD"
    )

    assert_not_nil holding, "Expected to find holding for AAPL on 2025-01-15"
    assert_equal BigDecimal("10.5"), holding.qty
    assert_equal BigDecimal("150.75"), holding.price
    assert_equal BigDecimal("1582.875"), holding.amount  # 10.5 * 150.75 using BigDecimal
    assert_equal Date.parse("2025-01-15"), holding.date
  end

  test "skips holdings with nil quantity or price" do
    test_investments_payload = {
      securities: [],
      holdings: [
        {
          "security_id" => "missing_quantity",
          "quantity" => nil,
          "institution_price" => 100,
          "iso_currency_code" => "USD"
        },
        {
          "security_id" => "missing_price",
          "quantity" => 100,
          "institution_price" => nil,
          "iso_currency_code" => "USD"
        },
        {
          "security_id" => "valid",
          "quantity" => 50,
          "institution_price" => 50,
          "iso_currency_code" => "USD"
        }
      ],
      transactions: []
    }

    @plaid_account.update!(raw_holdings_payload: test_investments_payload)

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "missing_quantity")
                      .returns(OpenStruct.new(security: securities(:aapl)))

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "missing_price")
                      .returns(OpenStruct.new(security: securities(:msft)))

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "valid")
                      .returns(OpenStruct.new(security: securities(:aapl)))

    processor = PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: @security_resolver)

    # Should create only 1 holding (the valid one)
    assert_difference "Holding.count", 1 do
      processor.process
    end

    # Should have created only the valid holding
    assert @plaid_account.current_account.holdings.exists?(security: securities(:aapl), qty: 50, price: 50)
    assert_not @plaid_account.current_account.holdings.exists?(security: securities(:msft))
  end

  test "uses account currency as fallback when Plaid omits iso_currency_code" do
    account = @plaid_account.current_account

    # Ensure the account has a currency
    account.update!(currency: "EUR")

    test_investments_payload = {
      securities: [],
      holdings: [
        {
          "security_id" => "no_currency",
          "quantity" => 100,
          "institution_price" => 100,
          "iso_currency_code" => nil,  # Plaid omits currency
          "institution_price_as_of" => Date.current
        }
      ],
      transactions: []
    }

    @plaid_account.update!(raw_holdings_payload: test_investments_payload)

    @security_resolver.expects(:resolve)
                      .with(plaid_security_id: "no_currency")
                      .returns(OpenStruct.new(security: securities(:aapl)))

    processor = PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: @security_resolver)

    assert_difference "Holding.count", 1 do
      processor.process
    end

    holding = account.holdings.find_by(security: securities(:aapl))
    assert_equal "EUR", holding.currency  # Should use account's currency
  end

  # Plaid dates each holding by its own price date. These run the processor on
  # a payload and read the result through the readers of "current holdings",
  # which take the provider rows on the account's single newest date.

  test "holdings priced on different days all land on the snapshot date and are current" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    link_account_provider!

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 5, "institution_price_as_of" => (snapshot_date - 3).to_s } ]
    )

    assert_equal [ a.id, b.id ].sort, account.current_holdings.pluck(:security_id).sort
    assert_equal [ snapshot_date ], account.holdings.distinct.pluck(:date)

    snapshot = Holding::PortfolioSnapshot.new(account)
    assert_equal 5, snapshot.to_h[b.id]
    assert_equal snapshot_date, snapshot.effective_dates[b.id]
  end

  test "a holding reported at zero with a lagging price date lands on the snapshot date and is not current" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    link_account_provider!

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 0, "institution_price_as_of" => (snapshot_date - 3).to_s } ]
    )

    b_holding = account.holdings.find_by!(security: b)
    assert_equal snapshot_date, b_holding.date
    assert_equal 0, b_holding.qty
    assert_equal [ a.id ], account.current_holdings.pluck(:security_id)

    snapshot = Holding::PortfolioSnapshot.new(account)
    assert_equal 0, snapshot.to_h.fetch(b.id)
    assert_equal snapshot_date, snapshot.effective_dates[b.id]
  end

  test "a security sold to zero replaces its earlier quantity on the snapshot date" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    account_provider = link_account_provider!
    account.holdings.create!(
      security: b, date: snapshot_date, qty: 10, price: 50, amount: 500,
      currency: "USD", account_provider_id: account_provider.id
    )
    assert_includes account.current_holdings.pluck(:security_id), b.id

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 0, "institution_price_as_of" => (snapshot_date - 3).to_s } ]
    )

    assert_not_includes account.current_holdings.pluck(:security_id), b.id
    assert_equal 0, account.holdings.find_by!(security: b, date: snapshot_date).qty
  end

  test "a holding priced ahead of today lands on the snapshot date" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    link_account_provider!

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 5, "institution_price_as_of" => (Date.current + 1).to_s } ]
    )

    assert_equal [ a.id, b.id ].sort, account.current_holdings.pluck(:security_id).sort
    assert_equal [ snapshot_date ], account.holdings.distinct.pluck(:date)
    assert_equal snapshot_date, account.latest_provider_holdings_snapshot_date
  end

  test "an undated holding takes the snapshot date, not today" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    link_account_provider!

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 5 } ]
    )

    assert_equal [ a.id, b.id ].sort, account.current_holdings.pluck(:security_id).sort
    assert_equal [ snapshot_date ], account.holdings.distinct.pluck(:date)
  end

  test "a security from an earlier snapshot is not current and its row is kept" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    c = Security.create!(ticker: "GOOGL", name: "Google", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: c, date: snapshot_date - 1, qty: 3, price: 50, amount: 150,
      currency: "USD", account_provider_id: account_provider.id
    )

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 5, "institution_price_as_of" => (snapshot_date - 3).to_s } ]
    )

    assert_not_includes account.current_holdings.pluck(:security_id), c.id
    assert_equal 3, earlier.reload.qty
    assert_equal snapshot_date - 1, earlier.date
  end

  test "a position an earlier sync that day put on another security is retired" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    other = Security.create!(ticker: "AAPLUSD", name: "Unrelated pair", exchange_operating_mic: "BNCX")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: other, date: snapshot_date, qty: 10, price: 50, amount: 500,
      currency: "USD", account_provider_id: account_provider.id
    )
    unowned = account.holdings.create!(
      security: other, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "EUR"
    )

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 5, "institution_price_as_of" => snapshot_date.to_s } ]
    )

    assert_not Holding.exists?(earlier.id)
    assert Holding.exists?(unowned.id)
    assert_equal [ a.id, b.id ].sort, account.holdings.where(account_provider_id: account_provider.id).pluck(:security_id).sort
  end

  test "a locked cost basis on a row an earlier sync that day put on another exchange moves to the new row" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD",
      account_provider_id: account_provider.id, cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )

    process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    assert_not Holding.exists?(earlier.id)
    row = account.holdings.find_by!(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal nasdaq, row.security
    assert row.cost_basis_locked?
    assert_equal 42, row.cost_basis
    assert_equal "manual", row.cost_basis_source
  end

  test "a security the user locked on a row an earlier sync that day put on another exchange is kept" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    chosen = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNYS", country_code: "US")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: chosen, provider_security: iex, security_locked: true, date: snapshot_date,
      qty: 10, price: 50, amount: 500, currency: "USD", account_provider_id: account_provider.id
    )

    process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    rows = account.holdings.where(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal 1, rows.count
    assert_equal chosen, rows.first.security
    assert rows.first.security_locked?
    assert_equal nasdaq.id, rows.first.provider_security_id
    assert_equal 10, rows.first.qty
  end

  test "a moved cost basis lock keeps the quantity, figure and time it was set for" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD",
      account_provider_id: account_provider.id
    )
    earlier.set_manual_cost_basis!(42)
    locked_at = earlier.reload.cost_basis_locked_at

    process_holdings("acme" => [ nasdaq, { "quantity" => 15, "institution_price_as_of" => snapshot_date.to_s } ])

    row = account.holdings.find_by!(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal nasdaq, row.security
    assert_equal 15, row.qty
    assert_equal 10, row.cost_basis_locked_qty
    assert_equal 42, row.cost_basis_locked_unit_cost
    assert_equal locked_at, row.cost_basis_locked_at
    assert_not row.cost_basis_carried?
  end

  test "a correction in another currency does not move to the new row" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    account.holdings.create!(
      security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "EUR",
      account_provider_id: account_provider.id, cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )

    process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    row = account.holdings.find_by!(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal "USD", row.currency
    assert_not row.cost_basis_locked?
    assert_not_equal 42, row.cost_basis
  end

  test "a remap in another currency does not take the new row from a correction in its own" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    chosen = securities(:msft)
    account_provider = link_account_provider!
    held = account.holdings.create!(security: chosen, date: snapshot_date, qty: 3, price: 50, amount: 150, currency: "USD")
    # Ids fix the order the corrections are moved in: the remap first.
    account.holdings.create!(
      id: "00000000-0000-4000-8000-000000000001", security: chosen, provider_security: iex, security_locked: true,
      date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "EUR", account_provider_id: account_provider.id
    )
    account.holdings.create!(
      id: "00000000-0000-4000-8000-000000000002", security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500,
      currency: "USD", account_provider_id: account_provider.id, cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )

    process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    row = account.holdings.find_by!(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal nasdaq, row.security
    assert_equal 42, row.cost_basis
    assert row.cost_basis_locked?
    assert_equal 3, held.reload.qty
  end

  test "a later cost basis lock on the written row is kept" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier, written = [ iex, nasdaq ].map do |security|
      account.holdings.create!(security: security, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider_id: account_provider.id)
    end
    travel_to(2.hours.ago) { earlier.set_manual_cost_basis!(42) }
    travel_to(1.hour.ago) { written.set_manual_cost_basis!(60) }
    locked_at = written.reload.cost_basis_locked_at

    earlier.delete
    Account::ProviderImportAdapter.new(account).carry_corrections_onto(from: earlier, target: written)

    written.reload
    assert_equal [ 60, 60, locked_at ], [ written.cost_basis, written.cost_basis_locked_unit_cost, written.cost_basis_locked_at ]
    assert written.cost_basis_locked?
  end

  test "a cost basis lock carried onto the new row gives way to one set on the old row" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier, previous = { iex => snapshot_date, nasdaq => snapshot_date - 1 }.map do |security, date|
      account.holdings.create!(security: security, date: date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider_id: account_provider.id)
    end
    travel_to(2.hours.ago) { previous.set_manual_cost_basis!(60) }
    travel_to(1.hour.ago) { earlier.set_manual_cost_basis!(42) }

    process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    written = account.holdings.find_by!(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal nasdaq, written.security
    assert_equal 42, written.cost_basis
    assert_equal 42, written.cost_basis_locked_unit_cost
  end

  test "a remap on the written row is kept, and still takes the old row's cost basis" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    earlier_choice, later_choice = %w[ACMEC ACMED].map do |ticker|
      Security.create!(ticker: ticker, name: ticker, exchange_operating_mic: "XNAS", country_code: "US")
    end
    account_provider = link_account_provider!
    earlier, previous = { iex => snapshot_date, nasdaq => snapshot_date - 1 }.map do |security, date|
      account.holdings.create!(security: security, date: date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider_id: account_provider.id)
    end
    earlier.set_manual_cost_basis!(42)
    earlier.remap_security!(earlier_choice)
    previous.remap_security!(later_choice)

    2.times do
      process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

      holding = account.holdings.where(account_provider_id: account_provider.id, date: snapshot_date).sole
      assert_equal [ later_choice.id, nasdaq.id, true ], [ holding.security_id, holding.provider_security_id, holding.security_locked ]
      assert_equal 42, holding.cost_basis
      assert holding.cost_basis_locked?
    end
  end

  test "the day's rows are locked as they are read, before any is deleted" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    account.holdings.create!(
      security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider_id: account_provider.id
    )

    queries = capture_sql_queries do
      process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])
    end

    before_delete = queries.take_while { |sql| !sql.start_with?('DELETE FROM "holdings"') }
    assert_operator before_delete.size, :<, queries.size
    assert_match(/FOR UPDATE\z/, before_delete.reverse.find { |sql| sql.start_with?('SELECT "holdings".*') })
  end

  test "a correction does not move between listings whose exchanges are unknown" do
    snapshot_date = Date.current - 1
    first = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "ZZZ1")
    second = Security.create!(ticker: "ACME", name: "Another Acme", exchange_operating_mic: "ZZZ2")
    account_provider = link_account_provider!
    account.holdings.create!(
      security: first, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD",
      account_provider_id: account_provider.id, cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )

    assert_difference -> { DebugLogEntry.where(category: "provider_sync", provider_key: "plaid").count }, 1 do
      process_holdings("acme" => [ second, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])
    end

    assert_not account.holdings.find_by!(security: second, date: snapshot_date).cost_basis_locked?
  end

  test "a correction does not move to another listing Plaid had already reported" do
    snapshot_date = Date.current - 1
    nasdaq, nyse = %w[XNAS XNYS].map do |mic|
      Security.create!(ticker: "ACME", name: "Acme #{mic}", exchange_operating_mic: mic, country_code: "US")
    end
    account_provider = link_account_provider!
    sold, held = [ nasdaq, nyse ].map do |security|
      account.holdings.create!(security: security, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider_id: account_provider.id)
    end
    sold.set_manual_cost_basis!(42)
    sold.remap_security!(securities(:msft))

    assert_difference -> { DebugLogEntry.where(category: "provider_sync", provider_key: "plaid").count }, 1 do
      process_holdings("nyse" => [ nyse, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])
    end

    row = account.holdings.where(account_provider_id: account_provider.id, date: snapshot_date).sole
    assert_equal [ held.id, nyse.id ], [ row.id, row.security_id ]
    assert_not row.cost_basis_locked?
    assert_not row.security_locked?
  end

  test "a correction that could belong to either of two new rows moves to neither" do
    snapshot_date = Date.current - 1
    iex, nasdaq, nyse = %w[IEXG XNAS XNYS].map do |mic|
      Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: mic, country_code: "US")
    end
    account_provider = link_account_provider!
    account.holdings.create!(
      security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD",
      account_provider_id: account_provider.id, cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )

    process_holdings(
      "nasdaq" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "nyse" => [ nyse, { "quantity" => 5, "institution_price_as_of" => snapshot_date.to_s } ]
    )

    rows = account.holdings.where(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal [ nasdaq.id, nyse.id ].sort, rows.map(&:security_id).sort
    assert rows.none?(&:cost_basis_locked?)
    assert_equal 2, DebugLogEntry.where(category: "provider_sync", provider_key: "plaid").sole.metadata["matching_positions"]
  end

  test "two positions that resolve to one listing are added up" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    link_account_provider!

    process_holdings(
      "nasdaq" => [ a, { "quantity" => 10, "institution_price" => 50, "institution_price_as_of" => snapshot_date.to_s } ],
      "nyse" => [ a, { "quantity" => 30, "institution_price" => 54, "institution_price_as_of" => snapshot_date.to_s } ],
      "euro" => [ a, { "quantity" => 1, "institution_price" => 45, "iso_currency_code" => "EUR", "institution_price_as_of" => snapshot_date.to_s } ]
    )

    dollars, euros = %w[USD EUR].map { |currency| account.holdings.find_by!(security: a, date: snapshot_date, currency: currency) }
    assert_equal [ 40, 2120, 53 ], [ dollars.qty, dollars.amount, dollars.price ]
    assert_equal [ 1, 45 ], [ euros.qty, euros.amount ]
  end

  test "positions added up to no value are priced at zero" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    link_account_provider!

    process_holdings(
      "nasdaq" => [ a, { "quantity" => 0, "institution_price" => 50, "institution_price_as_of" => snapshot_date.to_s } ],
      "nyse" => [ a, { "quantity" => 10, "institution_price" => 0, "institution_price_as_of" => snapshot_date.to_s } ]
    )

    holding = account.holdings.find_by!(security: a, date: snapshot_date)
    assert_equal [ 10, 0, 0 ], [ holding.qty, holding.amount, holding.price ]
  end

  test "a carry that fails keeps the corrected row, and a retry moves its correction" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD",
      account_provider_id: account_provider.id, cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )
    Account::ProviderImportAdapter.any_instance.stubs(:carry_corrections_onto).raises(ActiveRecord::QueryCanceled)

    assert_raises(ActiveRecord::QueryCanceled) do
      process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])
    end

    rows = account.holdings.where(account_provider_id: account_provider.id, date: snapshot_date)
    assert_equal earlier, rows.sole
    assert_equal 42, rows.sole.cost_basis

    Account::ProviderImportAdapter.any_instance.unstub(:carry_corrections_onto)
    process_holdings("acme" => [ nasdaq, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    assert_equal [ nasdaq, 42, true ], [ rows.reload.sole.security, rows.sole.cost_basis, rows.sole.cost_basis_locked? ]
  end

  test "an incomplete sync keeps the old row, and the next complete one moves its correction" do
    snapshot_date = Date.current - 1
    iex = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "IEXG", country_code: "US")
    nasdaq = Security.create!(ticker: "ACME", name: "Acme", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: iex, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD",
      account_provider_id: account_provider.id, cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true
    )
    dated = { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s }
    acme, other = [ nasdaq, dated ], [ securities(:msft), dated ]
    rows = account.holdings.where(account_provider_id: account_provider.id, date: snapshot_date)

    assert_difference -> { DebugLogEntry.where(category: "provider_sync", provider_key: "plaid").count }, 1 do
      process_holdings("acme" => acme, "other" => other, "unresolved" => [ nil, dated ])
    end
    assert_equal [ iex.id, securities(:msft).id ].sort, rows.pluck(:security_id).sort
    assert Holding.exists?(earlier.id)

    process_holdings("acme" => acme, "other" => other)
    assert_equal [ nasdaq.id, securities(:msft).id ].sort, rows.pluck(:security_id).sort
    assert_equal [ 42, true ], rows.find_by!(security: nasdaq).then { |row| [ row.cost_basis, row.cost_basis_locked? ] }
  end

  test "an incomplete sync writes a second listing reported beside the first" do
    snapshot_date = Date.current - 1
    nasdaq, nyse = %w[XNAS XNYS].map do |mic|
      Security.create!(ticker: "ACME", name: "Acme #{mic}", exchange_operating_mic: mic, country_code: "US")
    end
    account_provider = link_account_provider!
    dated = { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s }
    account.holdings.create!(security: nasdaq, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD", account_provider_id: account_provider.id)

    process_holdings("nasdaq" => [ nasdaq, dated ], "nyse" => [ nyse, dated ], "unresolved" => [ nil, dated ])

    assert_equal [ nasdaq.id, nyse.id ].sort, account.holdings.where(account_provider_id: account_provider.id, date: snapshot_date).pluck(:security_id).sort
  end

  test "the account is locked before the day's rows are written, as a remap locks it" do
    link_account_provider!

    queries = capture_sql_queries do
      process_holdings("a" => [ securities(:aapl), { "quantity" => 10, "institution_price_as_of" => (Date.current - 1).to_s } ])
    end

    lock = queries.index { |sql| sql.match?(/\ASELECT "accounts"\."id" .*FOR UPDATE\z/) }
    assert lock
    assert_operator lock, :<, queries.index { |sql| sql.match?(/\A(INSERT INTO|UPDATE|DELETE FROM) "holdings"/) }
  end

  test "a locked row for a position Plaid no longer reports is retired" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    gone = Security.create!(ticker: "GONE", exchange_operating_mic: "XNAS", country_code: "US")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: gone, date: snapshot_date, qty: 10, price: 50, amount: 500, currency: "USD",
      account_provider_id: account_provider.id, cost_basis: 42, cost_basis_locked: true
    )

    process_holdings("a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    assert_not Holding.exists?(earlier.id)
    assert_not account.holdings.find_by!(security: a, date: snapshot_date).cost_basis_locked?
  end

  test "a sync that could not write every position keeps the day's other rows" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    other = Security.create!(ticker: "AAPLUSD", name: "Unrelated pair", exchange_operating_mic: "BNCX")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: other, date: snapshot_date, qty: 10, price: 50, amount: 500,
      currency: "USD", account_provider_id: account_provider.id
    )

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "unresolved" => [ nil, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ]
    )

    assert Holding.exists?(earlier.id)
  end

  test "brokerage cash does not stop the day's other rows from being retired" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    other = Security.create!(ticker: "AAPLUSD", name: "Unrelated pair", exchange_operating_mic: "BNCX")
    account_provider = link_account_provider!
    earlier = account.holdings.create!(
      security: other, date: snapshot_date, qty: 10, price: 50, amount: 500,
      currency: "USD", account_provider_id: account_provider.id
    )
    @security_resolver.stubs(:resolve).with(plaid_security_id: "cash")
                      .returns(OpenStruct.new(security: nil, cash_equivalent?: true, brokerage_cash?: true))

    process_holdings(
      "a" => [ a, { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ],
      "cash" => [ :brokerage_cash, { "quantity" => 7, "institution_price" => 1 } ]
    )

    assert_not Holding.exists?(earlier.id)
  end

  test "a payload priced on one day is written on that day" do
    price_date = Date.current - 4
    link_account_provider!

    process_holdings(
      "a" => [ securities(:aapl), { "quantity" => 10, "institution_price_as_of" => price_date.to_s } ],
      "b" => [ securities(:msft), { "quantity" => 5, "institution_price_as_of" => price_date.to_s } ]
    )

    assert_equal [ price_date, price_date ], account.holdings.pluck(:date)
  end

  test "with no usable price date, holdings land on today" do
    c = Security.create!(ticker: "GOOGL", name: "Google", exchange_operating_mic: "XNAS", country_code: "US")
    link_account_provider!

    process_holdings(
      "a" => [ securities(:aapl), { "quantity" => 10 } ],
      "b" => [ securities(:msft), { "quantity" => 5, "institution_price_as_of" => "not a date" } ],
      "c" => [ c, { "quantity" => 3, "institution_price_as_of" => (Date.current + 1).to_s } ]
    )

    assert_equal [ Date.current ] * 3, account.holdings.pluck(:date)
  end

  # A malformed price date is dropped from the snapshot date silently, and with
  # nothing else usable the whole sync lands on today. Support needs to see why.
  test "an unparseable price date is recorded once per sync for support" do
    account_provider = link_account_provider!

    assert_difference -> { DebugLogEntry.where(category: "provider_sync", provider_key: "plaid").count }, 1 do
      process_holdings(
        "a" => [ securities(:aapl), { "quantity" => 10, "institution_price_as_of" => "not a date" } ],
        "b" => [ securities(:msft), { "quantity" => 5, "institution_price_as_of" => "31/02/2026" } ]
      )
    end

    entry = DebugLogEntry.where(provider_key: "plaid").order(:created_at).last
    assert_equal "warn", entry.level
    assert_equal account_provider, entry.account_provider
    assert_equal account.family, entry.family
    assert_equal [ "not a date", "31/02/2026" ], entry.metadata["unparseable_dates"]
    assert_equal Date.current.iso8601, entry.metadata["snapshot_date"]
  end

  test "missing, blank and future price dates record nothing" do
    link_account_provider!

    assert_no_difference -> { DebugLogEntry.where(provider_key: "plaid").count } do
      process_holdings(
        "a" => [ securities(:aapl), { "quantity" => 10 } ],
        "b" => [ securities(:msft), { "quantity" => 5, "institution_price_as_of" => "" } ],
        "c" => [ Security.create!(ticker: "GOOGL", name: "Google", exchange_operating_mic: "XNAS", country_code: "US"),
                 { "quantity" => 3, "institution_price_as_of" => (Date.current + 1).to_s } ]
      )
    end
  end

  # A sync can be dated before the last one: one with no usable price date
  # lands on today, and the next, dated, sync goes on its newest price date.
  test "a snapshot dated before the last sync becomes the current one" do
    snapshot_date = Date.current - 1
    a, b = securities(:aapl), securities(:msft)
    link_account_provider!

    process_holdings("a" => [ a, { "quantity" => 10 } ], "b" => [ b, { "quantity" => 5 } ])
    assert_equal Date.current, account.latest_provider_holdings_snapshot_date

    process_holdings(
      "a" => [ a, { "quantity" => 12, "institution_price_as_of" => snapshot_date.to_s } ],
      "b" => [ b, { "quantity" => 7, "institution_price_as_of" => snapshot_date.to_s } ]
    )

    assert_equal snapshot_date, account.latest_provider_holdings_snapshot_date
    assert_equal({ a.id => 12, b.id => 7 }, account.current_holdings.to_h { |holding| [ holding.security_id, holding.qty.to_i ] })
  end

  # The retired rows were the current ones, so a correction the user made
  # there is moved onto the snapshot row rather than lost with them.
  test "a cost basis locked on a retired row moves to the snapshot row" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    link_account_provider!
    process_holdings("a" => [ a, { "quantity" => 10 } ])
    account.holdings.find_by!(security: a, date: Date.current).set_manual_cost_basis!(42)

    process_holdings("a" => [ a, { "quantity" => 12, "institution_price_as_of" => snapshot_date.to_s } ])

    holding = account.current_holdings.sole
    assert_equal snapshot_date, holding.date
    assert_equal [ 42, "manual", true ], [ holding.cost_basis.to_i, holding.cost_basis_source, holding.cost_basis_locked ]
  end

  test "a security remapped on a retired row stays remapped on the snapshot row" do
    snapshot_date = Date.current - 1
    msft = securities(:msft)
    chosen = Security.create!(ticker: "MSFT2", name: "Chosen", exchange_operating_mic: "XNAS", country_code: "US")
    link_account_provider!
    process_holdings("b" => [ msft, { "quantity" => 5 } ])
    account.holdings.find_by!(security: msft, date: Date.current).remap_security!(chosen)

    process_holdings("b" => [ msft, { "quantity" => 7, "institution_price_as_of" => snapshot_date.to_s } ])

    holding = account.current_holdings.sole
    assert_equal [ snapshot_date, chosen.id, msft.id, true, 7 ],
                 [ holding.date, holding.security_id, holding.provider_security_id, holding.security_locked, holding.qty.to_i ]
  end

  # The snapshot date can already hold a row of the chosen security. The
  # snapshot row is then merged into it, as remap_security! merges, instead
  # of taking the same security and date and failing the sync on the index.
  test "a remap carried onto a date that already holds the chosen security merges into it" do
    snapshot_date = Date.current - 1
    msft = securities(:msft)
    chosen = Security.create!(ticker: "MSFT2", name: "Chosen", exchange_operating_mic: "XNAS", country_code: "US")
    link_account_provider!
    process_holdings("b" => [ msft, { "quantity" => 5 } ])
    account.holdings.find_by!(security: msft, date: Date.current).remap_security!(chosen)
    existing = account.holdings.create!(security: chosen, date: snapshot_date, qty: 3, price: 50, amount: 150, currency: "USD")

    process_holdings("b" => [ msft, { "quantity" => 7, "institution_price_as_of" => snapshot_date.to_s } ])

    on_snapshot = account.holdings.where(date: snapshot_date)
    assert_equal [ existing.id ], on_snapshot.pluck(:id)
    existing.reload
    assert_equal [ chosen.id, 10, 500, msft.id, true ],
                 [ existing.security_id, existing.qty.to_i, existing.amount.to_i, existing.provider_security_id, existing.security_locked ]
  end

  # Another provider's row is that provider's position; a carried remap must
  # not fold Plaid's units into it.
  test "a remap carried onto a date where another provider holds the chosen security leaves that row alone" do
    snapshot_date = Date.current - 1
    msft = securities(:msft)
    chosen = Security.create!(ticker: "MSFT2", name: "Chosen", exchange_operating_mic: "XNAS", country_code: "US")
    plaid = link_account_provider!
    item = SimplefinItem.create!(family: account.family, name: "SF", access_url: "https://example.com/access")
    simplefin_account = SimplefinAccount.create!(simplefin_item: item, name: "Broker", account_id: "sf_1",
                                                 currency: "USD", account_type: "investment", current_balance: 0)
    other_provider = AccountProvider.create!(account: account, provider: simplefin_account)
    process_holdings("b" => [ msft, { "quantity" => 5 } ])
    account.holdings.find_by!(security: msft, date: Date.current).remap_security!(chosen)
    other = account.holdings.create!(security: chosen, date: snapshot_date, qty: 3, price: 50, amount: 150,
                                     currency: "USD", account_provider_id: other_provider.id)

    process_holdings("b" => [ msft, { "quantity" => 7, "institution_price_as_of" => snapshot_date.to_s } ])

    other.reload
    assert_equal [ 3, 150, false, other_provider.id ], [ other.qty.to_i, other.amount.to_i, other.security_locked, other.account_provider_id ]
    plaid_row = account.holdings.find_by!(date: snapshot_date, account_provider_id: plaid.id)
    assert_equal [ msft.id, 7 ], [ plaid_row.security_id, plaid_row.qty.to_i ]
  end

  test "later rows are locked as they are read, before any is deleted" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    link_account_provider!
    process_holdings("a" => [ a, { "quantity" => 5 } ])

    queries = capture_sql_queries do
      process_holdings("a" => [ a, { "quantity" => 7, "institution_price_as_of" => snapshot_date.to_s } ])
    end

    last_delete = queries.rindex { |sql| sql.start_with?('DELETE FROM "holdings"') }
    read = queries.first(last_delete).reverse.find { |sql| sql.start_with?('SELECT "holdings".*') && sql.include?("date > ") }
    assert_match(/FOR UPDATE\z/, read)
  end

  test "of several retired rows, the latest correction wins" do
    snapshot_date = Date.current - 2
    a = securities(:aapl)
    provider = link_account_provider!
    [ [ Date.current - 1, 30 ], [ Date.current, 42 ] ].each do |date, basis|
      account.holdings.create!(security: a, date: date, qty: 10, price: 50, amount: 500, currency: "USD",
                               account_provider_id: provider.id, provider_security_id: a.id,
                               cost_basis: basis, cost_basis_source: "manual", cost_basis_locked: true)
    end

    process_holdings("a" => [ a, { "quantity" => 12, "institution_price_as_of" => snapshot_date.to_s } ])

    assert_equal 42, account.current_holdings.sole.cost_basis.to_i
  end

  test "an uncorrected retired row leaves the snapshot row as the sync wrote it" do
    snapshot_date = Date.current - 1
    a = securities(:aapl)
    provider = link_account_provider!
    account.holdings.create!(security: a, date: Date.current, qty: 10, price: 50, amount: 500, currency: "USD",
                             account_provider_id: provider.id, provider_security_id: a.id,
                             cost_basis: 30, cost_basis_source: "provider")

    process_holdings("a" => [ a, { "quantity" => 12, "institution_price_as_of" => snapshot_date.to_s } ])

    holding = account.current_holdings.sole
    assert_equal [ nil, false, false ], [ holding.cost_basis, holding.cost_basis_locked, holding.security_locked ]
  end

  test "later rows of another provider or with no provider are kept" do
    snapshot_date = Date.current - 1
    link_account_provider!
    item = SimplefinItem.create!(family: account.family, name: "SF", access_url: "https://example.com/access")
    simplefin_account = SimplefinAccount.create!(simplefin_item: item, name: "Broker", account_id: "sf_1",
                                                 currency: "USD", account_type: "investment", current_balance: 0)
    other_provider = AccountProvider.create!(account: account, provider: simplefin_account)
    google = Security.create!(ticker: "GOOGL", name: "Google", exchange_operating_mic: "XNAS", country_code: "US")
    other = account.holdings.create!(security: google, date: Date.current, qty: 3, price: 50, amount: 150,
                                     currency: "USD", account_provider_id: other_provider.id)
    calculated = account.holdings.create!(security: google, date: Date.current + 1, qty: 3, price: 50, amount: 150, currency: "USD")

    process_holdings("a" => [ securities(:aapl), { "quantity" => 10, "institution_price_as_of" => snapshot_date.to_s } ])

    assert account.holdings.exists?(other.id)
    assert account.holdings.exists?(calculated.id)
  end

  # Without an account provider the rows are written with none, like
  # calculated rows; nothing later may be removed by matching a nil provider.
  test "with no account provider no later row is removed" do
    google = Security.create!(ticker: "GOOGL", name: "Google", exchange_operating_mic: "XNAS", country_code: "US")
    calculated = account.holdings.create!(security: google, date: Date.current, qty: 3, price: 50, amount: 150, currency: "USD")

    process_holdings("a" => [ securities(:aapl), { "quantity" => 10, "institution_price_as_of" => (Date.current - 1).to_s } ])

    assert account.holdings.exists?(calculated.id)
  end

  private
    def account
      @plaid_account.current_account
    end

    def link_account_provider!
      AccountProvider.create!(account: account, provider: @plaid_account).tap { @plaid_account.reload }
    end

    # entries: { plaid_security_id => [security, holding attributes] }
    def process_holdings(entries)
      holdings = entries.map do |plaid_security_id, (security, attributes)|
        unless security == :brokerage_cash
          @security_resolver.stubs(:resolve)
                            .with(plaid_security_id: plaid_security_id)
                            .returns(OpenStruct.new(security: security))
        end

        { "security_id" => plaid_security_id, "institution_price" => 50, "iso_currency_code" => "USD" }.merge(attributes)
      end

      @plaid_account.update!(raw_holdings_payload: { "holdings" => holdings })
      PlaidAccount::Investments::HoldingsProcessor.new(@plaid_account, security_resolver: @security_resolver).process
    end
end
