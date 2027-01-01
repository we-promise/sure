require "test_helper"

class IbkrAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(
      name: "IBKR Brokerage",
      balance: 0,
      cash_balance: 0,
      currency: "USD",
      accountable: Investment.new(subtype: "brokerage")
    )
    @ibkr_account = @family.ibkr_items.create!(
      name: "IBKR",
      query_id: "QUERY123",
      token: "TOKEN123"
    ).ibkr_accounts.create!(
      name: "Main",
      ibkr_account_id: "U1234567",
      currency: "USD",
      report_date: Date.new(2026, 5, 8)
    )
    @ibkr_account.ensure_account_provider!(@account)
  end

  test "imports crypto and commodity positions alongside stocks" do
    @ibkr_account.update!(raw_holdings_payload: [ stock_position, crypto_position, metal_position ])

    IbkrAccount::HoldingsProcessor.new(@ibkr_account).process

    assert_equal %w[AAPL CMDTY:USGOLD CRYPTO:BTC], holdings_by_ticker.keys.sort

    bitcoin = holdings_by_ticker["CRYPTO:BTC"]
    assert_equal 0.5, bitcoin.qty
    assert_equal 60_000, bitcoin.price
    assert_equal 30_000, bitcoin.amount

    gold = holdings_by_ticker["CMDTY:USGOLD"]
    assert_equal 2, gold.qty
    assert_equal 4_000, gold.amount
  end

  # The crypto namespace is quotable, so the row stays eligible for the price
  # history every other integration sharing it expects. A spot metal is quoted
  # by nobody, and offline keeps the daily fetch off it.
  test "crypto is bound to the crypto price provider and a commodity is offline" do
    @ibkr_account.update!(raw_holdings_payload: [ crypto_position, metal_position ])

    IbkrAccount::HoldingsProcessor.new(@ibkr_account).process

    bitcoin = Security.find_by!(ticker: "CRYPTO:BTC")
    assert_not_predicate bitcoin, :offline?
    assert_equal "binance_public", bitcoin.price_provider
    assert_equal Provider::BinancePublic::BINANCE_MIC, bitcoin.exchange_operating_mic
    assert_equal "BITCOIN", bitcoin.name

    gold = Security.find_by!(ticker: "CMDTY:USGOLD")
    assert_predicate gold, :offline?
    assert_equal "ibkr_commodity", gold.offline_reason
    assert_equal "Gold (London Fix) USD/oz", gold.name
  end

  # Securities are global: whichever flow created the row chose its pricing.
  test "an unlisted position reuses an existing security as it stands" do
    existing = Security.create!(
      ticker: "CRYPTO:BTC",
      name: "Bitcoin",
      exchange_operating_mic: "XCBS",
      price_provider: "twelve_data"
    )
    @ibkr_account.update!(raw_holdings_payload: [ crypto_position ])

    assert_no_difference -> { Security.count } do
      IbkrAccount::HoldingsProcessor.new(@ibkr_account).process
    end

    assert_equal existing, holdings_by_ticker["CRYPTO:BTC"].security
    existing.reload
    assert_equal "twelve_data", existing.price_provider
    assert_equal "XCBS", existing.exchange_operating_mic
  end

  # A holding is keyed on (security, date, currency), so two groups for one
  # security would overwrite each other rather than sum.
  test "one symbol reported under two conids sums into a single holding" do
    @ibkr_account.update!(raw_holdings_payload: [
      crypto_position,
      crypto_position.merge("conid" => "641027225", "position" => "1.5", "cost_basis_price" => "50000.00")
    ])

    bitcoin = process_and_find("CRYPTO:BTC")

    assert_equal 1, @account.holdings.count
    assert_equal 2, bitcoin.qty
    assert_equal 120_000, bitcoin.amount
  end

  # A group holds every lot of one asset, and IBKR marks each conid on its own.
  test "each lot is valued at its own mark price" do
    @ibkr_account.update!(raw_holdings_payload: [
      crypto_position,
      crypto_position.merge("conid" => "641027225", "position" => "1.5", "mark_price" => "40000.00")
    ])

    bitcoin = process_and_find("CRYPTO:BTC")

    assert_equal 2, bitcoin.qty
    assert_equal 90_000, bitcoin.amount, "0.5 at 60,000 plus 1.5 at 40,000"
    assert_equal 45_000, bitcoin.price, "the weighted average the amount implies"
  end

  # supported_position? only asks that mark_price be present, and a group's
  # other lots carry it past that check, so an unparseable one would otherwise
  # add its quantity to the group at no value.
  test "a lot with an unusable mark price does not inflate its group's quantity" do
    @ibkr_account.update!(raw_holdings_payload: [
      crypto_position,
      crypto_position.merge("mark_price" => "N/A", "position" => "9"),
      crypto_position.merge("mark_price" => "", "position" => "7")
    ])

    bitcoin = process_and_find("CRYPTO:BTC")

    assert_equal 0.5, bitcoin.qty
    assert_equal 30_000, bitcoin.amount
  end

  # A group that cannot be imported must not leave a security behind with no
  # holding on it.
  test "an unparseable mark price creates no security" do
    @ibkr_account.update!(raw_holdings_payload: [ crypto_position.merge("mark_price" => "N/A") ])

    assert_no_difference -> { Security.count } do
      IbkrAccount::HoldingsProcessor.new(@ibkr_account).process
    end

    assert_empty @account.holdings
  end

  # Only the securityID requirement is lifted for an unlisted position.
  test "unsupported categories and incomplete rows are still skipped" do
    @ibkr_account.update!(raw_holdings_payload: [
      crypto_position.merge("asset_category" => "OPT"),
      crypto_position.merge("symbol" => "ETH", "conid" => "99", "side" => "Short"),
      crypto_position.merge("symbol" => "SOL", "conid" => "98", "mark_price" => "")
    ])

    IbkrAccount::HoldingsProcessor.new(@ibkr_account).process

    assert_empty @account.holdings
  end

  # The Open Positions section can report a row per lot besides the summary
  # row, when its level of detail has Lot ticked as well as Summary. The
  # summary row already holds the whole position.
  test "lot rows are not added to the summary row of the same position" do
    process_report!(<<~XML)
      #{open_position_xml("SUMMARY", position: "30", cost_basis_price: "100.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "20", cost_basis_price: "105.00", mark_price: "150.00")}
    XML

    holding = holdings_by_ticker.fetch("AAPL")
    assert_equal 30, holding.qty
    assert_equal 4_500, holding.amount
    assert_equal 100, holding.cost_basis
  end

  test "a bond's lot rows are not added to its summary row" do
    process_report!(<<~XML)
      #{bond_position_xml("SUMMARY", position: "10000", position_value: "9850.00", cost_basis_money: "9725.00")}
      #{bond_position_xml("LOT", position: "4000", position_value: "3940.00", cost_basis_money: "3880.00")}
      #{bond_position_xml("LOT", position: "6000", position_value: "5910.00", cost_basis_money: "5845.00")}
    XML

    holding = holdings_by_ticker.fetch("BOND:SURCO 3 1/2 06/15/30:900003")
    assert_equal 100, holding.qty
    assert_equal 9_850, holding.amount
    assert_equal 9_725, holding.qty * holding.cost_basis
  end

  test "the summary row wins wherever it sits among the lot rows" do
    process_report!(<<~XML)
      #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      #{open_position_xml("SUMMARY", position: "30", cost_basis_price: "100.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "20", cost_basis_price: "105.00", mark_price: "150.00")}
    XML

    assert_equal 30, holdings_by_ticker.fetch("AAPL").qty
  end

  # Lot is a choice IBKR offers on its own, and the lots then are the position.
  test "lot rows with no summary row are the position" do
    process_report!(<<~XML)
      #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "20", cost_basis_price: "105.00", mark_price: "150.00")}
    XML

    holding = holdings_by_ticker.fetch("AAPL")
    assert_equal 30, holding.qty
    assert_equal 4_500, holding.amount
  end

  test "a lot row is kept for a position that has no summary row of its own" do
    process_report!(<<~XML)
      #{open_position_xml("SUMMARY", position: "30", cost_basis_price: "100.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "7", cost_basis_price: "50.00", mark_price: "20.00", conid: "272093", symbol: "MSFT", security_id: "US5949181045")}
    XML

    assert_equal 30, holdings_by_ticker.fetch("AAPL").qty
    assert_equal 7, holdings_by_ticker.fetch("MSFT").qty
  end

  # A summary row that would not be imported cannot stand for the position.
  test "lot rows are kept when their summary row cannot be imported" do
    process_report!(<<~XML)
      #{open_position_xml("SUMMARY", position: "30", cost_basis_price: "N/A", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "20", cost_basis_price: "105.00", mark_price: "150.00")}
    XML

    assert_equal 30, holdings_by_ticker.fetch("AAPL").qty
  end

  test "lot rows are kept when their summary row reports no position" do
    process_report!(<<~XML)
      #{open_position_xml("SUMMARY", position: "0", cost_basis_price: "100.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      #{open_position_xml("LOT", position: "20", cost_basis_price: "105.00", mark_price: "150.00")}
    XML

    assert_equal 30, holdings_by_ticker.fetch("AAPL").qty
  end

  # Without a category the summary row is skipped, so it cannot hide the lots.
  test "lot rows are kept when their summary row has no asset category" do
    process_report!(<<~XML)
      #{bond_position_xml("SUMMARY", position: "10000", position_value: "9850.00", cost_basis_money: "9725.00", asset_category: nil)}
      #{bond_position_xml("LOT", position: "10000", position_value: "9850.00", cost_basis_money: "9725.00")}
    XML

    holding = holdings_by_ticker.fetch("BOND:SURCO 3 1/2 06/15/30:900003")
    assert_equal [ 100, 9_850 ], [ holding.qty, holding.amount ]
    assert_nil DebugLogEntry.find_by(provider_key: "ibkr", message: "Skipped IBKR positions of unsupported types")
  end

  test "a skipped position with lot rows is reported once" do
    process_report!(<<~XML)
      #{open_position_xml("SUMMARY", position: "30", cost_basis_price: "1.00", mark_price: "2.00", asset_category: "OPT", security_id: "")}
      #{open_position_xml("LOT", position: "10", cost_basis_price: "1.00", mark_price: "2.00", asset_category: "OPT", security_id: "")}
      #{open_position_xml("LOT", position: "20", cost_basis_price: "1.00", mark_price: "2.00", asset_category: "OPT", security_id: "")}
      #{open_position_xml("SUMMARY", position: "5", cost_basis_price: "1.00", mark_price: "2.00", asset_category: "WAR", conid: "7")}
      #{open_position_xml("LOT", position: "5", cost_basis_price: "1.00", mark_price: "2.00", asset_category: "WAR", conid: "7")}
      #{open_position_xml("LOT", position: "1", cost_basis_price: "1.00", mark_price: "2.00", asset_category: "FUT", conid: "8")}
      #{open_position_xml("LOT", position: "2", cost_basis_price: "1.00", mark_price: "2.00", asset_category: "FUT", conid: "8")}
    XML

    assert_empty @account.holdings
    entry = DebugLogEntry.find_by!(provider_key: "ibkr", message: "Skipped IBKR positions of unsupported types")
    assert_equal({ "OPT" => 1, "WAR" => 1, "FUT" => 1 }, entry.metadata["skipped_position_types"])
  end

  test "a summary row with no side is not reported when its lot rows are imported" do
    summary = open_position_xml("SUMMARY", position: "30", cost_basis_price: "100.00", mark_price: "150.00").sub(%( side="Long"), "")

    process_report!(<<~XML)
      #{summary}
      #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
    XML

    assert_equal 10, holdings_by_ticker.fetch("AAPL").qty
    assert_nil DebugLogEntry.find_by(provider_key: "ibkr", message: "Skipped IBKR positions of unsupported types")
  end

  test "a short position is reported even when the same contract has an imported long" do
    short_summary = open_position_xml("SUMMARY", position: "2", cost_basis_price: "100.00", mark_price: "150.00").sub('side="Long"', 'side="Short"')
    short_lot = open_position_xml("LOT", position: "2", cost_basis_price: "100.00", mark_price: "150.00").sub('side="Long"', 'side="Short"')
    process_report!(<<~XML)
      #{open_position_xml("SUMMARY", position: "10", cost_basis_price: "100.00", mark_price: "150.00")}
      #{short_summary}
      #{short_lot}
    XML

    assert_equal 10, holdings_by_ticker.fetch("AAPL").qty
    entry = DebugLogEntry.find_by!(provider_key: "ibkr", message: "Skipped IBKR positions of unsupported types")
    assert_equal({ "STK Short" => 1 }, entry.metadata["skipped_position_types"])
  end

  # The zero summary row holds nothing, so only its lots say what was paid.
  test "a zero summary row adds no cost to its lots" do
    process_report!(<<~XML)
      #{bond_position_xml("SUMMARY", position: "0", position_value: "0", cost_basis_money: "9725.00")}
      #{bond_position_xml("LOT", position: "10000", position_value: "9850.00", cost_basis_money: "9725.00")}
    XML

    holding = holdings_by_ticker.fetch("BOND:SURCO 3 1/2 06/15/30:900003")
    assert_equal [ 100, 9_850, BigDecimal("97.25") ], [ holding.qty, holding.amount, holding.cost_basis ]
  end

  # A holding takes no negative mark price, a figure that is not a finite
  # number is no figure at all, and one too large or too small for the holding's
  # columns cannot be stored.
  [ [ :mark_price, "-1" ], [ :mark_price, "NaN" ], [ :mark_price, "Infinity" ], [ :cost_basis_price, "NaN" ],
    [ :cost_basis_price, "Infinity" ], [ :position, "NaN" ], [ :position, "Infinity" ], [ :mark_price, "1E15" ],
    [ :cost_basis_price, "1E20" ], [ :position, "1E20" ], [ :position, "1E-30" ] ].each do |figure, value|
    test "lot rows are kept when their summary row reports #{figure} #{value}" do
      summary = { position: "30", cost_basis_price: "100.00", mark_price: "150.00" }.merge(figure => value)

      process_report!(<<~XML)
        #{open_position_xml("SUMMARY", **summary)}
        #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      XML

      holding = holdings_by_ticker.fetch("AAPL")
      assert_equal [ 10, 1_500, 90 ], [ holding.qty, holding.amount, holding.cost_basis ]
    end
  end

  # A bond is valued from positionValue and costed from costBasisMoney.
  [ [ :position_value, "1E30" ], [ :cost_basis_money, "1E30" ] ].each do |figure, value|
    test "lot rows are kept when their bond summary row reports #{figure} #{value}" do
      summary = { position: "10000", position_value: "9850.00", cost_basis_money: "9725.00" }.merge(figure => value)

      process_report!(<<~XML)
        #{bond_position_xml("SUMMARY", **summary)}
        #{bond_position_xml("LOT", position: "4000", position_value: "3940.00", cost_basis_money: "3880.00")}
      XML

      holding = holdings_by_ticker.fetch("BOND:SURCO 3 1/2 06/15/30:900003")
      assert_equal [ 40, 3_940, 97 ], [ holding.qty, holding.amount, holding.cost_basis ]
    end
  end

  # The database rounds a figure to its column's scale before checking the size.
  {
    "mark price" => { position: "1", mark_price: "999999999999999.99999", cost_basis_price: "100.00" },
    "quantity" => { position: "9999999999999999.9999999999999999999", mark_price: "0.01", cost_basis_price: "0.01" }
  }.each do |figure, summary|
    test "lot rows are kept when their summary row's #{figure} rounds past its column" do
      process_report!(<<~XML)
        #{open_position_xml("SUMMARY", **summary)}
        #{open_position_xml("LOT", position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      XML

      holding = holdings_by_ticker.fetch("AAPL")
      assert_equal [ 10, 1_500, 90 ], [ holding.qty, holding.amount, holding.cost_basis ]
    end
  end

  test "a row with a negative mark price does not stop the rest of the sync" do
    process_report!(<<~XML, processor: IbkrAccount::Processor)
      #{open_position_xml("SUMMARY", position: "30", cost_basis_price: "100.00", mark_price: "-1")}
      #{open_position_xml("SUMMARY", position: "7", cost_basis_price: "50.00", mark_price: "20.00", conid: "272093", symbol: "MSFT", security_id: "US5949181045")}
    XML

    assert_equal [ "MSFT" ], holdings_by_ticker.keys
    assert_equal 12_345, @account.reload.balance
  end

  test "rows without a level of detail are all counted, as before" do
    process_report!(<<~XML)
      #{open_position_xml(nil, position: "10", cost_basis_price: "90.00", mark_price: "150.00")}
      #{open_position_xml(nil, position: "20", cost_basis_price: "105.00", mark_price: "150.00")}
    XML

    assert_equal 30, holdings_by_ticker.fetch("AAPL").qty
  end

  private

    # A report parsed and processed the way a sync does it.
    def process_report!(open_positions, processor: IbkrAccount::HoldingsProcessor)
      xml = <<~XML
        <FlexQueryResponse queryName="Sure Test" type="AF">
          <FlexStatements count="1">
            <FlexStatement accountId="U1234567" fromDate="2025-05-08" toDate="2026-05-08" whenGenerated="2026-05-08;12:00:00">
              <AccountInformation accountId="U1234567" currency="USD" />
              <EquitySummaryInBase>
                <EquitySummaryByReportDateInBase currency="USD" reportDate="2026-05-08" total="12345" />
              </EquitySummaryInBase>
              <OpenPositions>
                #{open_positions}
              </OpenPositions>
            </FlexStatement>
          </FlexStatements>
        </FlexQueryResponse>
      XML

      statement = IbkrItem::ReportParser.new(xml).parse[:accounts].first
      @ibkr_account.upsert_from_ibkr_statement!(statement)
      processor.new(@ibkr_account).process
    end

    def open_position_xml(level, position:, cost_basis_price:, mark_price:, conid: "265598", symbol: "AAPL", security_id: "US0378331005", asset_category: "STK")
      level_attribute = %( levelOfDetail="#{level}") if level
      %(<OpenPosition assetCategory="#{asset_category}" conid="#{conid}" securityID="#{security_id}" securityIDType="ISIN" symbol="#{symbol}" position="#{position}" markPrice="#{mark_price}" costBasisPrice="#{cost_basis_price}" currency="USD" fxRateToBase="1" reportDate="2026-05-08" side="Long"#{level_attribute} />)
    end

    def bond_position_xml(level, position:, position_value:, cost_basis_money:, asset_category: "BOND")
      category_attribute = %( assetCategory="#{asset_category}") if asset_category
      %(<OpenPosition#{category_attribute} conid="900003" securityID="XX0000000037" securityIDType="ISIN" symbol="SURCO 3 1/2 06/15/30" description="SURCO 3 1/2 06/15/30" position="#{position}" multiplier="1" markPrice="98.50" positionValue="#{position_value}" costBasisPrice="97.25" costBasisMoney="#{cost_basis_money}" currency="USD" fxRateToBase="1" reportDate="2026-05-08" side="Long" levelOfDetail="#{level}" />)
    end

    def process_and_find(ticker)
      IbkrAccount::HoldingsProcessor.new(@ibkr_account).process
      holdings_by_ticker.fetch(ticker)
    end

    def holdings_by_ticker
      @account.holdings.includes(:security).index_by { |holding| holding.security.ticker }
    end

    def stock_position
      {
        "asset_category" => "STK",
        "conid" => "265598",
        "security_id" => "US0378331005",
        "security_id_type" => "ISIN",
        "symbol" => "AAPL",
        "description" => "APPLE INC",
        "position" => "10",
        "mark_price" => "150.00",
        "currency" => "USD",
        "fx_rate_to_base" => "1",
        "cost_basis_price" => "125.50",
        "report_date" => "2026-05-08",
        "side" => "Long"
      }
    end

    # IBKR sends securityID and securityIDType through empty for both of these.
    # Rows as reported in #3946.
    def crypto_position
      {
        "asset_category" => "CRYPTO",
        "conid" => "530091182",
        "security_id" => "",
        "security_id_type" => "",
        "symbol" => "BTC",
        "description" => "BITCOIN",
        "position" => "0.5",
        "mark_price" => "60000.00",
        "currency" => "USD",
        "fx_rate_to_base" => "1",
        "cost_basis_price" => "40000.00",
        "report_date" => "2026-05-08",
        "side" => "Long"
      }
    end

    def metal_position
      {
        "asset_category" => "CMDTY",
        "conid" => "474636065",
        "security_id" => "",
        "security_id_type" => "",
        "symbol" => "USGOLD",
        "description" => "Gold (London Fix) USD/oz",
        "position" => "2",
        "mark_price" => "2000.00",
        "currency" => "USD",
        "fx_rate_to_base" => "1",
        "cost_basis_price" => "1800.00",
        "report_date" => "2026-05-08",
        "side" => "Long"
      }
    end
end
