require "test_helper"
require "ostruct"

class TradeImportTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper, ImportInterfaceTest

  setup do
    @subject = @import = imports(:trade)
    @provider = mock
    Security.stubs(:provider).returns(@provider)
  end

  test "csv_template uses ISO dates" do
    first_row = @import.csv_template.first

    assert_equal "2024-05-15", first_row["date*"]
  end

  test "generates rows from legacy quantity header with template labels" do
    import_csv = <<~CSV
      date,ticker,quantity,price,account_name
      2024-05-15,AAPL,10,150.00,Trading Account
    CSV

    @import.update!(
      raw_file_str: import_csv,
      date_col_label: "date*",
      ticker_col_label: "ticker*",
      qty_col_label: "qty*",
      price_col_label: "price*",
      account_col_label: "account",
      date_format: "%Y-%m-%d",
      signage_convention: "inflows_positive"
    )

    @import.generate_rows_from_csv
    row = @import.rows.reload.first

    assert row.valid?
    assert_equal "Trading Account", row.account
    assert_equal "10", row.qty
    assert_equal BigDecimal("1500"), row.signed_amount
  end

  test "imports trades and accounts" do
    aapl_resolver = mock
    googl_resolver = mock

    Security::Resolver.expects(:new)
                      .with("AAPL", exchange_operating_mic: nil)
                      .returns(aapl_resolver)
                      .once

    Security::Resolver.expects(:new)
                      .with("GOOGL", exchange_operating_mic: "XNAS")
                      .returns(googl_resolver)
                      .once

    aapl = securities(:aapl)
    googl = Security.create!(ticker: "GOOGL", exchange_operating_mic: "XNAS")

    aapl_resolver.stubs(:resolve).returns(aapl)
    googl_resolver.stubs(:resolve).returns(googl)

    import = <<~CSV
      date,ticker,qty,price,currency,account,name,exchange_operating_mic
      01/01/2024,AAPL,10,150.00,USD,TestAccount1,Apple Purchase,
      01/02/2024,GOOGL,5,2500.00,USD,TestAccount1,Google Purchase,XNAS
    CSV

    @import.update!(
      account: accounts(:depository),
      raw_file_str: import,
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      exchange_operating_mic_col_label: "exchange_operating_mic",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )

    @import.generate_rows_from_csv

    @import.mappings.create! key: "TestAccount1", create_when_empty: true, type: "Import::AccountMapping"

    @import.reload

    assert_difference -> { Entry.count } => 2,
                      -> { Trade.count } => 2,
                      -> { Account.count } => 1 do
      @import.publish
    end

    assert_equal "complete", @import.status
  end

  test "auto-assigns investment activity labels to buy and sell trades" do
    aapl = securities(:aapl)
    aapl_resolver = mock
    aapl_resolver.stubs(:resolve).returns(aapl)
    Security::Resolver.stubs(:new).returns(aapl_resolver)

    account = accounts(:depository)

    import = <<~CSV
      date,ticker,qty,price,currency,name
      01/01/2024,AAPL,10,150.00,USD,Apple Buy
      01/02/2024,AAPL,-5,160.00,USD,Apple Sell
    CSV

    @import.update!(
      account: account,
      raw_file_str: import,
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )

    @import.generate_rows_from_csv
    @import.reload

    assert_difference -> { Trade.count } => 2 do
      @import.publish
    end

    # Find trades created by this import
    imported_trades = Trade.joins(:entry).where(entries: { import_id: @import.id })
    buy_trade = imported_trades.find { |t| t.qty.positive? }
    sell_trade = imported_trades.find { |t| t.qty.negative? }

    assert_not_nil buy_trade, "Buy trade should have been created"
    assert_not_nil sell_trade, "Sell trade should have been created"
    assert_equal "Buy", buy_trade.investment_activity_label, "Buy trade should have 'Buy' activity label"
    assert_equal "Sell", sell_trade.investment_activity_label, "Sell trade should have 'Sell' activity label"
  end

  test "mapping_steps includes Import::SecurityMapping for trade imports" do
    assert_includes @import.mapping_steps, Import::SecurityMapping
  end

  test "mapping_steps excludes Import::SecurityMapping for non-trade imports" do
    transaction_import = imports(:transaction)
    assert_not_includes transaction_import.mapping_steps, Import::SecurityMapping
  end

  test "clean-ticker CSV publishes trades with all securities auto-matched" do
    aapl = securities(:aapl)

    import = <<~CSV
      date,ticker,qty,price,currency,name
      01/01/2024,AAPL,10,150.00,USD,Apple Buy
    CSV

    @import.update!(
      account: accounts(:depository),
      raw_file_str: import,
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )

    @import.generate_rows_from_csv
    @import.sync_mappings
    @import.reload

    security_mapping = @import.mappings.securities.find_by(key: "AAPL")
    assert_equal aapl, security_mapping.mappable, "clean ticker should be auto-matched with no user action"

    # An auto-matched mapping must survive publication without re-resolving:
    # import! runs create_mappable! over every mapping, which must be a no-op
    # for an untouched (blank-value) auto-match.
    Security::Resolver.expects(:new).never

    assert_difference -> { Trade.count } => 1 do
      @import.publish
    end

    assert_equal "complete", @import.status
    trade = Trade.joins(:entry).find_by(entries: { import_id: @import.id })
    assert_equal aapl, trade.security
  end

  test "descriptive-label CSV publishes a trade referencing the user-mapped security" do
    bnd = Security.create!(ticker: "BND", exchange_operating_mic: "XNAS", name: "Vanguard Total Bond ETF")

    import = <<~CSV
      date,ticker,qty,price,currency,name
      01/01/2024,VANGUARD TOTAL BOND ETF MARKET,10,80.00,USD,Bond Buy
    CSV

    @import.update!(
      account: accounts(:depository),
      raw_file_str: import,
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )

    @import.generate_rows_from_csv
    @import.sync_mappings
    @import.reload

    mapping = @import.mappings.securities.find_by(key: "VANGUARD TOTAL BOND ETF MARKET")
    assert_nil mapping.mappable, "descriptive label should not auto-match"

    # The user maps the label to BND via the combobox.
    assert mapping.select!("BND|XNAS|")

    assert_difference -> { Trade.count } => 1 do
      @import.publish
    end

    trade = Trade.joins(:entry).find_by(entries: { import_id: @import.id })
    assert_equal bnd, trade.security
    assert_not trade.security.offline?, "mapped security should not be marked offline for a descriptive label"
  end

  test "import is not publishable while a descriptive label is unresolved" do
    @import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price,currency,name\n01/01/2024,VANGUARD TOTAL BOND ETF MARKET,10,80.00,USD,Bond Buy\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )

    @import.generate_rows_from_csv
    @import.sync_mappings
    @import.reload

    mapping = @import.mappings.securities.find_by(key: "VANGUARD TOTAL BOND ETF MARKET")
    assert_nil mapping.mappable
    assert_not mapping.valid?
    assert_not @import.publishable?, "an unresolved security label must block publishing"
  end

  test "a new ticker absent from the local DB must be mapped once before publishing" do
    @import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price,currency,name\n01/01/2024,TSLA,2,700.00,USD,Tesla Buy\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )

    @import.generate_rows_from_csv
    @import.sync_mappings
    @import.reload

    mapping = @import.mappings.securities.find_by(key: "TSLA")
    assert_nil mapping.mappable, "a ticker absent from the local DB is not auto-matched"
    assert_not @import.publishable?, "an unresolved security must block publishing (hard gate)"

    # The user picks the provider's listing, which creates the security once
    # the provider confirms it.
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "TSLA", exchange_operating_mic: "XNAS", name: "Tesla", price_provider: "twelve_data")
    ])
    assert mapping.select!("TSLA|XNAS|twelve_data")
    tsla = mapping.reload.mappable
    assert_equal [ "TSLA", "XNAS", "twelve_data" ], [ tsla.ticker, tsla.exchange_operating_mic, tsla.price_provider ]
    @import.reload

    assert @import.publishable?, "once mapped, the import is publishable"

    assert_difference -> { Trade.count } => 1 do
      @import.publish
    end

    assert_equal "complete", @import.status
    trade = Trade.joins(:entry).find_by(entries: { import_id: @import.id })
    assert_equal tsla, trade.security
  end

  test "publishing brings an offline listing the provider confirmed back online" do
    tsla = Security.create!(ticker: "TSLA", exchange_operating_mic: "XNAS", name: "Tesla", offline: true, offline_reason: "health_check_failed")
    @import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price,currency,name\n01/01/2024,TESLA INC,2,700.00,USD,Tesla Buy\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    @import.generate_rows_from_csv
    @import.sync_mappings
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([
      Security.new(ticker: "TSLA", exchange_operating_mic: "XNAS", price_provider: "twelve_data")
    ])

    assert @import.mappings.securities.find_by!(key: "TESLA INC").select!("TSLA|XNAS|twelve_data")
    assert tsla.reload.offline?

    @import.reload.publish

    assert_equal tsla, Trade.joins(:entry).find_by!(entries: { import_id: @import.id }).security
    assert_not tsla.reload.offline?
  end

  test "a security mapping cleared after queueing fails the import instead of guessing a ticker" do
    tsla = Security.create!(ticker: "TSLA", exchange_operating_mic: "XNAS", name: "Tesla")
    @import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price,currency,name\n01/01/2024,TESLA INC,2,700.00,USD,Tesla Buy\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    @import.generate_rows_from_csv
    @import.sync_mappings
    mapping = @import.mappings.securities.find_by!(key: "TESLA INC")
    assert mapping.select!("TSLA|XNAS|")
    assert_equal tsla, mapping.reload.mappable
    @import.reload.update!(status: :importing)

    mapping.clear_selection!

    assert_no_difference [ "Security.count", "Trade.count" ] do
      @import.reload.publish
    end
    assert_equal "failed", @import.reload.status
    assert_equal "These securities aren't mapped: TESLA INC. Map them and publish again.", @import.error
  end

  test "publishing takes the same number of queries however many securities are mapped" do
    assert_equal publish_query_count(securities: 2), publish_query_count(securities: 5)
  end

  test "editing a row doesn't restore an auto-match the user failed to replace" do
    @import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price,currency,name\n01/01/2024,AAPL,2,180.00,USD,Apple Buy\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    @import.generate_rows_from_csv
    @import.sync_mappings
    mapping = @import.mappings.securities.find_by!(key: "AAPL")
    assert_equal securities(:aapl), mapping.mappable
    Security.stubs(:providers).returns([ :provider ])
    Security.stubs(:search_provider).returns([])

    assert_not mapping.select!("AAPX|XNAS|twelve_data")
    @import.rows.first.update!(name: "Apple Buy, edited")
    @import.reload.sync_mappings

    assert_nil mapping.reload.mappable
    assert_not @import.reload.publishable?
  end

  test "a dividend row imports as an income trade with its amount" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,0,0,12.34,Dividend,Apple dividend
    CSV

    assert_difference -> { Trade.count } => 1 do
      @import.publish
    end

    trade = imported_trades.sole
    assert_equal "Dividend", trade.investment_activity_label
    assert_equal 0, trade.qty
    assert_equal 0, trade.price
    assert_equal BigDecimal("-12.34"), trade.entry.amount
    assert_equal securities(:aapl), trade.security
  end

  test "an interest row imports as income" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,0,0,4.50,Interest,Interest
    CSV

    @import.publish

    trade = imported_trades.sole
    assert_equal "Interest", trade.investment_activity_label
    assert_equal BigDecimal("-4.5"), trade.entry.amount
  end

  test "a fee row imports as an outflow" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,0,0,-2.00,Fee,Custody fee
    CSV

    @import.publish

    trade = imported_trades.sole
    assert_equal "Fee", trade.investment_activity_label
    assert_equal BigDecimal("2"), trade.entry.amount
  end

  test "the label column is read case-insensitively" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,0,0,12.34,dividend,Apple dividend
      2024-03-02,AAPL,0,0,1.00,INTEREST,Interest
    CSV

    @import.publish

    assert_equal [ "Dividend", "Interest" ], imported_trades.sort_by { |t| t.entry.date }.map(&:investment_activity_label)
  end

  test "the income sign does not follow the buy signage convention" do
    csv = <<~CSV
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,0,0,12.34,Dividend,Apple dividend
    CSV

    amounts = %w[inflows_positive inflows_negative].map do |convention|
      @import = imports(:trade).family.imports.create!(type: "TradeImport")
      import_income_csv(csv, signage_convention: convention)
      @import.publish
      imported_trades.sole.entry.amount
    end

    assert_equal [ BigDecimal("-12.34"), BigDecimal("-12.34") ], amounts
  end

  test "a buy row ignores the amount column" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,10,150,1505,,Apple buy
    CSV

    @import.publish

    trade = imported_trades.sole
    assert_equal "Buy", trade.investment_activity_label
    assert_equal BigDecimal("1500"), trade.entry.amount
  end

  test "an import with no label column behaves as before" do
    import_income_csv(<<~CSV, entity_type_col_label: nil, amount_col_label: nil)
      date,ticker,qty,price,amount,type,name
      2024-03-01,AAPL,10,150,1505,Dividend,Apple buy
      2024-03-02,AAPL,0,0,12.34,Dividend,Apple dividend
    CSV

    @import.publish

    buy, zero = imported_trades.sort_by { |t| t.entry.date }
    assert_equal [ "Buy", BigDecimal("1500") ], [ buy.investment_activity_label, buy.entry.amount ]
    assert_equal [ nil, BigDecimal("0") ], [ zero.investment_activity_label, zero.entry.amount ]
  end

  test "a Buy/Sell label sets the trade's direction" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,10,150,1505,Buy,Apple buy
      2024-03-02,AAPL,5,160,795,SELL,Sell with a positive quantity
      2024-03-03,AAPL,-1,170,170,buy,Buy with a negative quantity
      2024-03-04,AAPL,-2,170,,,Unlabelled sell
    CSV

    assert @import.rows.all?(&:valid?), @import.rows.map { |r| r.errors.full_messages }.inspect

    @import.publish

    trades = imported_trades.sort_by { |t| t.entry.date }
    assert_equal [ "Buy", "Sell", "Buy", "Sell" ], trades.map(&:investment_activity_label)
    assert_equal [ 10, -5, 1, -2 ], trades.map { |t| t.qty.to_i }
    assert_equal [ 1500, -800, 170, -340 ].map { |n| BigDecimal(n) }, trades.map { |t| t.entry.amount }
  end

  test "a Buy label sets the direction under either signage convention" do
    import_income_csv(<<~CSV, signage_convention: "inflows_negative")
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,-10,150,,Buy,Apple buy
    CSV

    @import.publish

    trade = imported_trades.sole
    assert_equal [ "Buy", 10, BigDecimal("1500") ], [ trade.investment_activity_label, trade.qty.to_i, trade.entry.amount ]
  end

  test "a labelled income row has no quantity or price whatever the file says" do
    account = accounts(:investment)
    aapl = securities(:aapl)
    date = 2.days.ago.to_date
    held_today = -> { Holding::ForwardCalculator.new(account.reload, security_ids: [ aapl.id ]).calculate.select { |h| h.security_id == aapl.id && h.date == Date.current }.sum(&:qty) }

    held_before = held_today.call

    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      #{date.iso8601},AAPL,100,0.24,24,Dividend,Apple dividend
    CSV
    @import.publish

    assert_equal held_before, held_today.call

    trade = imported_trades.sole
    assert_equal [ 0, 0, BigDecimal("-24") ], [ trade.qty, trade.price, trade.entry.amount ]
  end

  test "an income row reads only the mapped amount column" do
    import_income_csv(<<~CSV, amount_col_label: "Amount")
      date,ticker,qty,price,Amount,Balance,activity,name
      2024-03-01,AAPL,0,0,,15230.11,Dividend,Apple dividend
    CSV

    row = @import.rows.sole
    assert_not row.valid?
    assert row.errors.added?(:amount, :required_for_trade_activity), row.errors.full_messages.inspect
  end

  test "a blank mapped activity cell does not fall back to a type column" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,Type,name
      2024-03-01,AAPL,10,150,,,Stock,Apple buy
    CSV

    row = @import.rows.sole
    assert_equal "", row.entity_type
    assert row.valid?, row.errors.full_messages.inspect
  end

  test "an unknown label is an invalid row" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,0,0,12.34,Bonus,Apple bonus
    CSV

    row = @import.rows.sole
    assert_not row.valid?
    assert row.errors.added?(:entity_type, :unsupported_trade_activity)
    assert_not @import.publishable?
    assert_raises(RuntimeError) { @import.publish_later }
  end

  test "an income row without an amount is invalid" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,0,0,,Dividend,Apple dividend
    CSV

    row = @import.rows.sole
    assert_not row.valid?
    assert row.errors.added?(:amount, :required_for_trade_activity)
  end

  test "an income row needs no quantity or price" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,,,24,Dividend,Apple dividend
    CSV

    row = @import.rows.sole
    assert_equal [ "", "" ], [ row.qty, row.price ]
    assert row.valid?, row.errors.full_messages.inspect

    @import.publish

    trade = imported_trades.sole
    assert_equal [ 0, 0 ], [ trade.qty, trade.price ]
    assert_equal BigDecimal("-24"), trade.entry.amount
  end

  test "an income row still needs a ticker and a date" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      ,,,,24,Dividend,Apple dividend
    CSV

    row = @import.rows.sole
    assert_not row.valid?
    assert row.errors.added?(:ticker, "is required")
    assert row.errors.added?(:date, "is required")
  end

  test "a buy row without a quantity or price is still invalid" do
    import_income_csv(<<~CSV)
      date,ticker,qty,price,amount,activity,name
      2024-03-01,AAPL,,,24,Buy,Apple buy
    CSV

    row = @import.rows.sole
    assert_not row.valid?
    assert row.errors.added?(:qty, "is required")
    assert row.errors.added?(:price, "is required")
  end

  test "a transaction import is unaffected by the trade-only validation" do
    import = imports(:transaction)
    import.update!(
      raw_file_str: "date,amount,name,type\n2024-03-01,10,Coffee,Bonus\n2024-03-02,4,Tea,Dividend\n",
      date_col_label: "date",
      amount_col_label: "amount",
      name_col_label: "name",
      entity_type_col_label: "type",
      date_format: "%Y-%m-%d"
    )
    import.generate_rows_from_csv

    rows = import.rows.reload.order(:source_row_number)
    assert_equal [ "Bonus", "Dividend" ], rows.map(&:entity_type)
    assert rows.all?(&:valid?), rows.map { |r| r.errors.full_messages }.inspect
  end

  test "column keys and template include amount and activity" do
    assert_includes @import.column_keys, :amount
    assert_includes @import.column_keys, :entity_type
    assert_equal %w[amount type], @import.csv_template.headers.last(2)
    dividend = @import.csv_template.find { |row| row["type"] == "Dividend" }
    assert_equal [ "0", "0", "12.34" ], [ dividend["qty*"], dividend["price*"], dividend["amount"] ]
  end

  private
    def import_income_csv(csv, **overrides)
      resolver = mock
      resolver.stubs(:resolve).returns(securities(:aapl))
      Security::Resolver.stubs(:new).returns(resolver)

      @import.update!({
        account: accounts(:investment),
        raw_file_str: csv,
        date_col_label: "date",
        ticker_col_label: "ticker",
        qty_col_label: "qty",
        price_col_label: "price",
        amount_col_label: "amount",
        entity_type_col_label: "activity",
        name_col_label: "name",
        date_format: "%Y-%m-%d",
        signage_convention: "inflows_positive"
      }.merge(overrides))

      @import.generate_rows_from_csv
      @import.reload
    end

    def imported_trades
      Trade.joins(:entry).where(entries: { import_id: @import.id }).to_a
    end

  private
    # Publishes an import with one row per security, each under a descriptive
    # label the user mapped, across two accounts, and counts its queries.
    def publish_query_count(securities:)
      import = @import.family.imports.create!(type: "TradeImport")
      lines = Array.new(securities) do |i|
        Security.find_or_create_by!(ticker: "QC#{i}", exchange_operating_mic: "XNAS") { |security| security.name = "Company #{i}" }
        "2024-01-01,COMPANY #{i} INC,1,10.00,USD,#{i.even? ? "Brokerage" : "Second"}"
      end
      import.update!(
        raw_file_str: "date,ticker,qty,price,currency,account\n#{lines.join("\n")}\n",
        date_col_label: "date",
        ticker_col_label: "ticker",
        qty_col_label: "qty",
        price_col_label: "price",
        account_col_label: "account",
        date_format: "%Y-%m-%d",
        signage_convention: "inflows_positive"
      )
      import.generate_rows_from_csv
      import.sync_mappings
      import.mappings.accounts.each { |mapping| mapping.update!(mappable: accounts(:investment)) }
      securities.times { |i| assert import.mappings.securities.find_by!(key: "COMPANY #{i} INC").select!("QC#{i}|XNAS|") }

      # The family sync it queues dedupes against earlier ones, which isn't
      # this import's work.
      Family.any_instance.stubs(:sync_later)
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name].in?([ "SCHEMA", "TRANSACTION" ]) || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        assert_difference -> { Trade.count } => securities do
          import.reload.publish
        end
      end
      assert_equal "complete", import.reload.status
      count
    end
end
