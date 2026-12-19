require "test_helper"

class Trading212HoldingsProcessorTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @trading212_item = trading212_items(:configured_item)
    @trading212_account = trading212_accounts(:main_account)

    # Link to an investment account
    @account = @family.accounts.create!(
      name: "Test T212 Investment",
      balance: 0,
      cash_balance: 0,
      currency: "USD",
      accountable: Investment.new
    )
    @trading212_account.ensure_account_provider!(@account)
    @trading212_account.reload
  end

  # === process ===

  test "processor creates holdings from raw positions payload" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "AAPL_US_EQ",
            "isin" => "US0378331005",
            "name" => "Apple Inc.",
            "currency" => "USD"
          },
          "quantity" => "50",
          "currentPrice" => "175.00",
          "averagePricePaid" => "150.00"
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)
    processor.process

    security = Security.find_by(ticker: "AAPL")
    assert_not_nil security

    holding = @account.holdings.find_by(security: security)
    assert_not_nil holding
    assert_equal BigDecimal("50"), holding.qty
    assert_equal BigDecimal("175.00"), holding.price
  end

  test "processor stores cost basis when available" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "TSLA_US_EQ",
            "name" => "Tesla Inc."
          },
          "quantity" => "25",
          "currentPrice" => "250.00",
          "averagePricePaid" => "200.00"
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)
    processor.process

    security = Security.find_by(ticker: "TSLA")
    holding = @account.holdings.find_by(security: security)
    assert_not_nil holding
    assert_equal BigDecimal("200.00"), holding.cost_basis
    assert_equal "provider", holding.cost_basis_source
  end

  test "processor stores a pence-quoted position in pounds" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "SGLNl_EQ",
            "name" => "iShares Physical Gold",
            "currency" => "GBX"
          },
          "quantity" => "4",
          "currentPrice" => "6141.0",
          "averagePricePaid" => "5000.0"
        }
      ]
    )

    Trading212Account::HoldingsProcessor.new(@trading212_account).process

    holding = @account.holdings.find_by(security: Security.find_by(ticker: "SGLNL"))
    assert_equal "GBP", holding.currency
    assert_equal BigDecimal("61.41"), holding.price
    assert_equal BigDecimal("245.64"), holding.amount
    assert_equal BigDecimal("50"), holding.cost_basis
  end

  test "processor stores a known instrument under its shortName" do
    @trading212_item.update!(raw_instruments_payload: [
      { "ticker" => "GARENA_US_EQ", "shortName" => "SE", "name" => "Sea", "currencyCode" => "USD" }
    ])
    @trading212_account.reload
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "GARENA_US_EQ",
            "isin" => "US81141R1005",
            "name" => "Sea",
            "currency" => "USD"
          },
          "quantity" => "12",
          "currentPrice" => "120.00"
        }
      ]
    )

    Trading212Account::HoldingsProcessor.new(@trading212_account).process

    security = Security.find_by(ticker: "SE")
    assert_not_nil security
    assert_nil Security.find_by(ticker: "GARENA")
    assert_not_nil @account.holdings.find_by(security: security)
  end

  test "a ticker change carries the original correction through an intervening snapshot" do
    original = sync_sea(3.days.ago)
    travel_to(3.days.ago) { original.set_manual_cost_basis!(85) }
    # Earlier provider imports copied the figure without the terms of the lock.
    sync_sea(2.days.ago).update!(cost_basis_locked_qty: nil, cost_basis_locked_unit_cost: nil, cost_basis_locked_at: nil)

    holding = sync_sea(1.day.ago, short_name: "SE", qty: 15)

    assert_equal "SE", holding.security.ticker
    assert holding.cost_basis_locked?
    assert holding.cost_basis_carried?
    assert_equal 85, holding.cost_basis
    assert_equal 12, holding.cost_basis_locked_qty
    assert_equal 85, holding.cost_basis_locked_unit_cost
    assert_equal original.reload.cost_basis_locked_at, holding.cost_basis_locked_at
    assert_not original.cost_basis_carried?
  end

  test "the calculator applies the original correction only to the units it covered" do
    original = sync_sea(2.days.ago)
    travel_to(2.days.ago) { original.set_manual_cost_basis!(85) }
    holding = sync_sea(Time.current, short_name: "SE")
    create_trade(holding.security, account: @account, qty: 3, price: 105, date: original.date)

    calculator = Holding::ReverseCalculator.new(@account, portfolio_snapshot: Holding::PortfolioSnapshot.new(@account),
      security_ids: [ holding.security_id ])
    today = calculator.calculate.find { |row| row.date == Date.current }

    assert_equal 90, today.cost_basis, "9 corrected shares at 85 and 3 entered later at 105"
  end

  test "unlocking a migrated correction releases the old ticker on same-day sync and fallback" do
    original = sync_sea(2.days.ago)
    original.set_manual_cost_basis!(85)
    migrated = sync_sea(1.day.ago, short_name: "SE")
    migrated.unlock_cost_basis!

    assert_not original.reload.cost_basis_locked?
    assert_nil original.cost_basis_locked_at
    [ sync_sea(1.day.ago, short_name: "SE"), sync_sea(Time.current) ].each do |holding|
      assert_not holding.cost_basis_locked?
      assert_not holding.cost_basis_carried?
      assert_equal "provider", holding.cost_basis_source
      assert_equal 90, holding.cost_basis
    end
  end

  test "unlocking a migrated position leaves other providers, currencies and raw tickers alone" do
    original = sync_sea(1.day.ago)
    original.set_manual_cost_basis!(85)
    migrated = sync_sea(Time.current, short_name: "SE")
    other_provider = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:vanguard_ira))
    unrelated = [
      [ other_provider, "USD", "GARENA_US_EQ" ],
      [ migrated.account_provider, "EUR", "GARENA_US_EQ" ],
      [ migrated.account_provider, "USD", "GARENA_US_EQ_OTHER" ]
    ].map.with_index do |(provider, currency, ticker), index|
      date = (index + 2).days.ago.to_date
      row = @account.holdings.create!(
        account_provider: provider, security: migrated.security, currency: currency,
        external_id: "trading212_position_#{@trading212_account.trading212_account_id}_#{ticker}_#{date}",
        date: date, qty: 1, price: 100, amount: 100
      )
      row.set_manual_cost_basis!(70)
      row
    end

    migrated.unlock_cost_basis!

    assert_not original.reload.cost_basis_locked?
    unrelated.each { |row| assert row.reload.cost_basis_locked? }
  end

  test "a newer correction wins when metadata disappears and survives an earlier unlock" do
    original = sync_sea(2.days.ago)
    original.set_manual_cost_basis!(85)
    migrated = sync_sea(1.day.ago, short_name: "SE")
    migrated.set_manual_cost_basis!(95)

    assert_equal 95, sync_sea(1.day.ago, short_name: "SE").cost_basis
    fallback = sync_sea(Time.current)
    assert_equal "GARENA", fallback.security.ticker
    assert_equal 95, fallback.cost_basis
    assert fallback.cost_basis_carried?

    original.reload.unlock_cost_basis!
    assert migrated.reload.cost_basis_locked?
    assert fallback.reload.cost_basis_locked?
  end

  test "processor does not carry a locked cost basis into another currency" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => { "ticker" => "SGLNl_EQ", "name" => "iShares Physical Gold" },
          "quantity" => "4",
          "currentPrice" => "6141.0",
          "averagePricePaid" => "5000.0"
        }
      ]
    )
    day_one = 2.days.ago
    day_two = day_one + 1.day

    travel_to(day_one) { Trading212Account::HoldingsProcessor.new(@trading212_account).process }
    @account.holdings.find_by!(security: Security.find_by!(ticker: "SGLNL")).set_manual_cost_basis!(85)

    @trading212_item.update!(raw_instruments_payload: [
      { "ticker" => "SGLNl_EQ", "shortName" => "SGLN", "name" => "iShares Physical Gold", "currencyCode" => "GBX" }
    ])
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => { "ticker" => "SGLNl_EQ", "name" => "iShares Physical Gold", "currency" => "GBX" },
          "quantity" => "4",
          "currentPrice" => "6141.0",
          "averagePricePaid" => "5000.0"
        }
      ]
    )
    @trading212_account.reload
    travel_to(day_two) { Trading212Account::HoldingsProcessor.new(@trading212_account).process }

    holding = @account.holdings.find_by!(date: day_two.to_date)
    assert_equal "GBP", holding.currency
    assert_not holding.cost_basis_locked?
    assert_equal BigDecimal("50"), holding.cost_basis
  end

  test "processor does not carry a locked cost basis onto another provider's row" do
    sync_sea(2.days.ago).set_manual_cost_basis!(85)
    other_provider = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:vanguard_ira))
    others = @account.holdings.create!(
      security: Security.create!(ticker: "SE", name: "Sea"), account_provider: other_provider,
      date: Date.current, currency: "USD", qty: 5, price: 100, amount: 500, cost_basis: 77, cost_basis_source: "provider"
    )
    sync_sea(Time.current, short_name: "SE")

    others.reload
    assert_equal BigDecimal("77"), others.cost_basis
    assert_not others.cost_basis_locked?
  end

  test "processor skips position with blank ticker" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "",
            "name" => "No Ticker"
          },
          "quantity" => "100",
          "currentPrice" => "50.00"
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)

    assert_nothing_raised do
      processor.process
    end

    assert_equal 0, @account.holdings.count
  end

  test "processor skips position with zero quantity" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "MSFT_US_EQ",
            "name" => "Microsoft"
          },
          "quantity" => "0",
          "currentPrice" => "400.00"
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)
    processor.process

    assert_equal 0, @account.holdings.count
  end

  test "processor skips position with nil price" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "GOOGL_US_EQ",
            "name" => "Alphabet"
          },
          "quantity" => "10",
          "currentPrice" => nil
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)
    processor.process

    assert_equal 0, @account.holdings.count
  end

  test "processor is idempotent - does not duplicate holdings" do
    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => {
            "ticker" => "NVDA_US_EQ",
            "name" => "Nvidia"
          },
          "quantity" => "30",
          "currentPrice" => "800.00",
          "averagePricePaid" => "600.00"
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)
    2.times { processor.process }

    security = Security.find_by(ticker: "NVDA")
    assert_equal 1, @account.holdings.where(security: security).count
  end

  test "processor handles empty positions payload" do
    @trading212_account.update!(raw_positions_payload: [])

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)
    processor.process

    assert_equal 0, @account.holdings.count
  end

  test "processor returns early when no account linked" do
    @trading212_account.account_provider.destroy!

    @trading212_account.update!(
      raw_positions_payload: [
        {
          "instrument" => { "ticker" => "AAPL_US_EQ", "name" => "Apple" },
          "quantity" => "10",
          "currentPrice" => "150.00"
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)
    processor.process

    assert_equal 0, @account.holdings.count
  end

  test "processor gracefully handles individual position errors" do
    # Position without instrument at all
    @trading212_account.update!(
      raw_positions_payload: [
        {
          # Missing instrument key entirely
          "quantity" => "10",
          "currentPrice" => "150.00"
        }
      ]
    )

    processor = Trading212Account::HoldingsProcessor.new(@trading212_account)

    assert_nothing_raised do
      processor.process
    end
  end

  private
    def sync_sea(time, short_name: nil, qty: 12)
      ticker = "GARENA_US_EQ"
      instruments = short_name ? [ { "ticker" => ticker, "shortName" => short_name } ] : []
      @trading212_item.update!(raw_instruments_payload: instruments)
      @trading212_account.reload.update!(raw_positions_payload: [
        {
          "instrument" => { "ticker" => ticker, "name" => "Sea", "currency" => "USD" },
          "quantity" => qty, "currentPrice" => "120.00", "averagePricePaid" => "90.00"
        }
      ])

      travel_to(time) { Trading212Account::HoldingsProcessor.new(@trading212_account).process }
      @account.holdings.find_by!(date: time.to_date)
    end
end
