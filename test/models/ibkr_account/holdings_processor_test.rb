require "test_helper"

class IbkrAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  include EntriesTestHelper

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

  test "closes positions IBKR no longer reports" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))
    sync_positions([ crypto_position.merge("report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_equal [ "CRYPTO:BTC" ], @account.current_holdings.map(&:ticker)

    sync_positions([], on: Date.new(2026, 5, 12))

    assert_empty @account.current_holdings
    assert_equal 0, @account.holdings.find_by!(security: Security.find_by!(ticker: "CRYPTO:BTC"), date: Date.new(2026, 5, 12)).qty
  end

  test "closes a position imported earlier for the same report date" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([], on: Date.new(2026, 5, 8))

    assert_empty @account.current_holdings
  end

  test "keeps positions when the statement has no Open Positions section" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions(nil, on: Date.new(2026, 5, 11))

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
  end

  test "keeps a position whose row is too incomplete to import" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([ stock_position.merge("mark_price" => "") ], on: Date.new(2026, 5, 11))

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
  end

  test "an older statement does not close newer positions" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    @account.holdings.update_all(updated_at: 2.days.ago)
    sync_positions([ crypto_position.merge("report_date" => "2026-05-05") ], on: Date.new(2026, 5, 5))
    sync_positions([], on: Date.new(2026, 5, 6))

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
    assert_equal [ "AAPL" ], Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation.includes(:security).map { |holding| holding.security.ticker }
    assert_not @account.holdings.where(qty: 0).exists?
  end

  test "a report arriving after a newer empty one does not bring a position back" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([], on: Date.new(2026, 5, 11))
    # Nothing is left to close, so no row records this date
    sync_positions([], on: Date.new(2026, 5, 13))
    assert_equal Date.new(2026, 5, 11), @account.holdings.maximum(:date)

    sync_positions([ crypto_position.merge("report_date" => "2026-05-12") ], on: Date.new(2026, 5, 12))

    assert_empty @account.current_holdings
    assert_empty Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation
    assert_not @account.holdings.joins(:security).exists?(securities: { ticker: "CRYPTO:BTC" })
    assert_empty Holding::PortfolioSnapshot.new(@account).to_h.reject { |_, qty| qty.zero? }
  end

  test "an empty first statement is remembered, so an older one is ignored" do
    sync_positions([], on: Date.new(2026, 5, 11))
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))

    assert_empty @account.holdings
  end

  test "the remembered snapshot date survives the next statement import" do
    sync_positions([], on: Date.new(2026, 5, 11))

    @ibkr_account.upsert_from_ibkr_statement!(
      ibkr_account_id: "U1234567", name: "Main", currency: "USD", report_date: Date.new(2026, 5, 12), open_positions: []
    )

    assert_equal "2026-05-11", @ibkr_account.reload.institution_metadata["holdings_snapshot_date"]
  end

  test "a statement with no Open Positions section does not advance the snapshot" do
    sync_positions(nil, on: Date.new(2026, 5, 11))
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
  end

  test "a statement with a row that names no position does not advance the snapshot" do
    sync_positions([ stock_position.merge("conid" => "") ], on: Date.new(2026, 5, 11))
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
  end

  # The unchanged row keeps the timestamp of the day before.
  test "a corrected statement imported a day later keeps the rows it does not change" do
    travel_to Time.zone.local(2026, 5, 9, 12) do
      sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))
    end
    travel_to Time.zone.local(2026, 5, 10, 12) do
      sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    end

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
    assert_equal [ "AAPL" ], dashboard_tickers
  end

  test "a complete report closes positions a later incomplete one only carried" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([ unidentified_position ], on: Date.new(2026, 5, 11))
    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)

    sync_positions([], on: Date.new(2026, 5, 10))

    assert_empty @account.current_holdings
    assert_empty dashboard_tickers
    assert_empty Holding::PortfolioSnapshot.new(@account).to_h.reject { |_, qty| qty.zero? }
  end

  test "a complete report updates what a later incomplete one carried and keeps what that one confirmed" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))
    sync_positions([ crypto_position.merge("report_date" => "2026-05-11", "position" => "2"), unidentified_position ], on: Date.new(2026, 5, 11))

    sync_positions([ stock_position, crypto_position, metal_position ].map { |row| row.merge("report_date" => "2026-05-10", "position" => "4") }, on: Date.new(2026, 5, 10))

    assert_equal({ "AAPL" => 4, "CRYPTO:BTC" => 2, "CMDTY:USGOLD" => 4 }, @account.current_holdings.to_h { |row| [ row.ticker, row.qty ] })
    assert_equal [ "AAPL", "CMDTY:USGOLD", "CRYPTO:BTC" ], dashboard_tickers

    sync_positions([], on: Date.new(2026, 5, 9))
    assert_equal 3, @account.current_holdings.size, "a report behind the complete one is ignored"

    sync_positions([], on: Date.new(2026, 5, 12))
    assert_empty @account.current_holdings
  end

  # Its row names it and says it is held, though without a price to import it at.
  test "a complete report does not close a position a later incomplete one confirmed" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))
    sync_positions([ stock_position.merge("report_date" => "2026-05-11", "mark_price" => ""), unidentified_position ], on: Date.new(2026, 5, 11))

    sync_positions([], on: Date.new(2026, 5, 10))

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
  end

  test "an incomplete report that carried nothing does not outrank a complete one before it" do
    sync_positions([ crypto_position.merge("report_date" => "2026-05-11"), unidentified_position ], on: Date.new(2026, 5, 11))
    sync_positions([ stock_position.merge("report_date" => "2026-05-10") ], on: Date.new(2026, 5, 10))

    assert_equal [ "AAPL", "CRYPTO:BTC" ], @account.current_holdings.map(&:ticker).sort
    assert_equal [ "AAPL", "CRYPTO:BTC" ], dashboard_tickers
  end

  test "a cost basis the user set on a carried position survives the complete report behind it" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([ unidentified_position ], on: Date.new(2026, 5, 11))
    @account.current_holdings.first.set_manual_cost_basis!(120)

    sync_positions([ stock_position.merge("report_date" => "2026-05-10") ], on: Date.new(2026, 5, 10))

    carried = @account.current_holdings.first
    assert_equal [ Date.new(2026, 5, 11), 120, true ], [ carried.date, carried.cost_basis, carried.cost_basis_locked? ]
  end

  # Each worker loads the account before the other one saves.
  test "a worker holding an older statement does not undo a newer one" do
    @ibkr_account.update!(raw_holdings_payload: [ stock_position ], report_date: Date.new(2026, 5, 8))
    stale = IbkrAccount.find(@ibkr_account.id)
    sync_positions([], on: Date.new(2026, 5, 13))

    IbkrAccount::HoldingsProcessor.new(stale).process

    assert_equal "2026-05-13", @ibkr_account.reload.institution_metadata["holdings_snapshot_date"]
    assert_empty @account.holdings
  end

  test "a statement saved from a stale copy of the account keeps the snapshot date" do
    stale = IbkrAccount.find(@ibkr_account.id)
    sync_positions([], on: Date.new(2026, 5, 13))

    stale.upsert_from_ibkr_statement!(
      ibkr_account_id: "U1234567", name: "Main", currency: "USD", report_date: Date.new(2026, 5, 12), open_positions: [ stock_position ]
    )
    IbkrAccount::HoldingsProcessor.new(stale).process

    assert_equal "2026-05-13", stale.reload.institution_metadata["holdings_snapshot_date"]
    assert_empty @account.holdings
  end

  test "the same report date can be imported again" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([ stock_position.merge("position" => "12") ], on: Date.new(2026, 5, 8))

    assert_equal [ 12 ], @account.current_holdings.map(&:qty)
  end

  test "carries an incomplete position onto the snapshot that closes another" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))
    sync_positions([ stock_position.merge("mark_price" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
    carried = @account.current_holdings.first
    assert_equal Date.new(2026, 5, 11), carried.date
    assert_equal 10, carried.qty
    assert_equal 1500, carried.amount
  end

  test "marks a manual cost basis copied onto a closing snapshot as carried" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))
    @account.current_holdings.find { |h| h.ticker == "AAPL" }.set_manual_cost_basis!(120)
    sync_positions([ stock_position.merge("mark_price" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    carried = @account.current_holdings.first
    assert carried.cost_basis_locked?
    assert carried.cost_basis_carried?
    assert_nil carried.cost_basis_locked_at
    assert_equal 120, carried.cost_basis
  end

  test "keeps a same-day user correction on a calculated row" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    previous = @account.current_holdings.first
    calculated = @account.holdings.create!(security: previous.security, date: Date.new(2026, 5, 11), qty: 10, price: 150, amount: 1500, currency: previous.currency)
    calculated.set_manual_cost_basis!(120)

    sync_positions([], on: Date.new(2026, 5, 11))

    calculated.reload
    assert_equal 0, calculated.qty
    assert_equal 120, calculated.cost_basis
    assert calculated.cost_basis_locked?
    assert_not calculated.cost_basis_carried?
    assert_empty @account.current_holdings
  end

  test "keeps a position reported without a side" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([ stock_position.merge("side" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_equal [ 10 ], @account.current_holdings.map(&:qty)
  end

  test "closes nothing when a row's position key cannot be recovered" do
    sync_positions([ crypto_position ], on: Date.new(2026, 5, 8))
    sync_positions([ crypto_position.merge("symbol" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_equal [ Date.new(2026, 5, 11) ], @account.current_holdings.map(&:date)
    assert @account.current_holdings.first.qty.positive?
  end

  test "keeps the previous snapshot when closing a position fails, so a retry closes it" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))

    Holding.any_instance.stubs(:dup).raises(ActiveRecord::StatementInvalid, "boom")
    assert_raises(ActiveRecord::StatementInvalid) do
      sync_positions([ stock_position.merge("report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))
    end
    Holding.any_instance.unstub(:dup)

    assert_not @account.holdings.exists?(date: Date.new(2026, 5, 11))
    sync_positions([ stock_position.merge("report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))
    assert_equal [ "AAPL" ], @account.current_holdings.map(&:ticker)
  end

  test "imports a position whose ticker changed under the same conid" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    renamed = stock_position.merge("symbol" => "APLX", "report_date" => "2026-05-11")

    sync_positions([ renamed ], on: Date.new(2026, 5, 11))

    assert_equal [ [ "APLX", 10 ] ], @account.current_holdings.map { |h| [ h.ticker, h.qty.to_i ] }
  end

  test "restates a carried position across a stock split" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    security = @account.current_holdings.first.security
    Security::Split.create!(security: security, ex_date: Date.new(2026, 5, 10), numerator: 2, denominator: 1, source: "manual")

    sync_positions([ stock_position.merge("mark_price" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    carried = @account.current_holdings.first
    assert_equal Date.new(2026, 5, 11), carried.date
    assert_equal 20, carried.qty
    assert_equal 75, carried.price
    assert_equal 1500, carried.amount
    assert_equal BigDecimal("62.75"), carried.cost_basis
  end

  test "closes only the currency that is no longer reported" do
    usd = crypto_position
    eur = crypto_position.merge("currency" => "EUR")
    sync_positions([ usd, eur ], on: Date.new(2026, 5, 8))

    sync_positions([ eur.merge("report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_equal [ "EUR" ], @account.current_holdings.map(&:currency)
    assert_equal 0, @account.holdings.find_by!(currency: "USD", date: Date.new(2026, 5, 11)).qty
  end

  test "keeps the live quantity when a closed currency row sits beside it" do
    usd = crypto_position
    eur = crypto_position.merge("currency" => "EUR")
    sync_positions([ usd, eur ], on: Date.new(2026, 5, 8))
    sync_positions([ eur.merge("report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    security_id = @account.holdings.find_by!(currency: "EUR", date: Date.new(2026, 5, 11)).security_id

    assert_equal BigDecimal("0.5"), Holding::PortfolioSnapshot.new(@account).to_h.fetch(security_id)
  end

  test "keeps a position when its row loses the asset category" do
    sync_positions([ crypto_position ], on: Date.new(2026, 5, 8))

    sync_positions([ crypto_position.merge("asset_category" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert DebugLogEntry.exists?(provider_key: "ibkr", message: "IBKR statement has a position row that cannot be identified, so previous positions were kept")

    assert_equal [ "CRYPTO:BTC" ], @account.current_holdings.map(&:ticker)
    assert @account.current_holdings.first.qty.positive?
  end

  test "carries the other positions forward when a row cannot be identified" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))

    sync_positions(
      [ stock_position.merge("report_date" => "2026-05-11"), crypto_position.merge("symbol" => "", "report_date" => "2026-05-11") ],
      on: Date.new(2026, 5, 11)
    )

    assert_equal %w[AAPL CRYPTO:BTC], @account.current_holdings.map(&:ticker).sort
    assert_equal [ Date.new(2026, 5, 11) ], @account.current_holdings.map(&:date).uniq
    assert_equal 0.5, @account.current_holdings.find { |h| h.ticker == "CRYPTO:BTC" }.qty
  end

  test "closes a position that comes back as a kind Sure never imports" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))

    sync_positions([ stock_position.merge("asset_category" => "OPT", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_empty @account.current_holdings
  end

  test "reads a position once on the day it is carried, in both portfolio readers" do
    sync_positions([ stock_position, crypto_position ], on: Date.new(2026, 5, 8))
    sync_positions([ stock_position.merge("mark_price" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_equal [ Date.new(2026, 5, 11) ], @account.current_holdings.map(&:date)
    assert_equal [ [ "AAPL", Date.new(2026, 5, 11) ] ],
                 Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation.includes(:security).map { |h| [ h.security.ticker, h.date ] }
  end

  test "shows nothing in either reader once every position is closed on the same day" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    sync_positions([], on: Date.new(2026, 5, 11))

    assert_empty @account.current_holdings
    assert_empty Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation
  end

  test "keeps a carried cost basis lock on a row whose security is locked" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    previous = @account.current_holdings.first
    @account.current_holdings.first.set_manual_cost_basis!(120)
    calculated = @account.holdings.create!(security: previous.security, date: Date.new(2026, 5, 11), qty: 10, price: 150, amount: 1500, currency: previous.currency)
    calculated.update!(security_locked: true, cost_basis: 130, cost_basis_source: "manual", cost_basis_locked: true, cost_basis_carried: true)

    sync_positions([ stock_position.merge("mark_price" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    calculated.reload
    assert calculated.cost_basis_locked?
    assert calculated.cost_basis_carried?
    assert_equal 130, calculated.cost_basis
  end

  test "keeps a security remap when an incomplete report adopts a row with a manual cost basis" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    previous = @account.current_holdings.first
    original = previous.security
    remapped = Security.create!(ticker: "AAPLB", name: "AAPL B")
    previous.update!(security: remapped, provider_security_id: original.id, security_locked: true)
    calculated = @account.holdings.create!(security: remapped, date: Date.new(2026, 5, 11), qty: 10, price: 150, amount: 1500, currency: previous.currency)
    calculated.set_manual_cost_basis!(120)

    sync_positions([ stock_position.merge("mark_price" => "", "report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))
    assert calculated.reload.security_locked?

    sync_positions([ stock_position.merge("report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11))

    assert_equal [ remapped.id ], @account.holdings.where(date: Date.new(2026, 5, 11)).where.not(qty: 0).pluck(:security_id)
    assert_equal 120, calculated.reload.cost_basis
  end

  # Another link's snapshot is a different provider's statement of the same
  # account, so the newest one decides what the account holds. The three readers
  # of "current" must agree on it whichever link imported last, and none may add
  # the older link's row to the newer one.
  [ [ "SnapTrade imported last", true ], [ "IBKR imported last", false ] ].each do |label, other_last|
    test "two links reporting the same position count it once (#{label})" do
      sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
      security = @account.current_holdings.first.security
      other_link = AccountProvider.create!(account: @account, provider: snaptrade_accounts(:fidelity_401k))
      other = @account.holdings.create!(
        security: security, date: Date.new(2026, 5, 11), qty: 10, price: 150, amount: 1500, currency: "USD",
        account_provider: other_link
      )
      # An empty statement leaves the other provider's same-day row alone
      sync_positions([], on: Date.new(2026, 5, 11))
      assert_equal other.id, other.reload.id
      assert_equal 10, other.qty

      ibkr_imported_at, other_imported_at = other_last ? [ 2.days.ago, 1.day.ago ] : [ 1.day.ago, 2.days.ago ]
      @account.holdings.where(account_provider_id: @ibkr_account.account_provider.id).update_all(updated_at: ibkr_imported_at)
      other.update_columns(updated_at: other_imported_at)

      assert_equal [ 10 ], @account.current_holdings.map(&:qty)
      assert_equal [ 10 ], Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation.pluck(:qty)
      assert_equal [ 10 ], InvestmentStatement.new(@family).current_holdings.map(&:qty)
      assert_equal 10, Holding::PortfolioSnapshot.new(@account).to_h[security.id]
    end
  end

  test "a closure drops the provider cost basis, so the sale that ends the position is priced from the trades" do
    sync_positions([ stock_position.merge("cost_basis_price" => "100") ], on: Date.new(2026, 5, 8))
    security = @account.current_holdings.first.security
    create_trade(security, account: @account, qty: 10, date: Date.new(2026, 5, 1), price: 100)
    create_trade(security, account: @account, qty: 10, date: Date.new(2026, 5, 9), price: 200)
    sale = create_trade(security, account: @account, qty: -20, date: Date.new(2026, 5, 11), price: 180)

    sync_positions([], on: Date.new(2026, 5, 11))

    closing = @account.holdings.find_by!(security: security, date: Date.new(2026, 5, 11))
    assert_nil closing.cost_basis
    assert_nil closing.cost_basis_source
    assert_equal BigDecimal(600), sale.trade.realized_gain_loss.value.amount
  end

  test "a closure after a split does not leave the old per-share basis on the closing row" do
    sync_positions([ stock_position.merge("cost_basis_price" => "100") ], on: Date.new(2026, 5, 8))
    security = @account.current_holdings.first.security
    create_trade(security, account: @account, qty: 10, date: Date.new(2026, 5, 1), price: 100)
    Security::Split.create!(security: security, ex_date: Date.new(2026, 5, 10), numerator: 2, denominator: 1, source: "manual")
    sale = create_trade(security, account: @account, qty: -20, date: Date.new(2026, 5, 11), price: 70)

    sync_positions([], on: Date.new(2026, 5, 11))

    assert_nil @account.holdings.find_by!(security: security, date: Date.new(2026, 5, 11)).cost_basis
    assert_equal BigDecimal(400), sale.trade.realized_gain_loss.value.amount
  end

  test "a closure adopted by a row with a remapped security carries no provider cost basis" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    previous = @account.current_holdings.first
    remapped = Security.create!(ticker: "AAPLB", name: "AAPL B")
    previous.update!(security: remapped, provider_security_id: previous.security_id, security_locked: true)
    @account.holdings.create!(security: remapped, date: Date.new(2026, 5, 11), qty: 10, price: 150, amount: 1500, currency: previous.currency, security_locked: true)

    sync_positions([], on: Date.new(2026, 5, 11))

    closing = @account.holdings.find_by!(security: remapped, date: Date.new(2026, 5, 11))
    assert_equal 0, closing.qty
    assert_nil closing.cost_basis
    assert closing.security_locked?
    assert_empty @account.current_holdings
  end

  test "a closure keeps a cost basis the user locked" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    @account.current_holdings.first.set_manual_cost_basis!(120)

    sync_positions([], on: Date.new(2026, 5, 11))

    closing = @account.holdings.find_by!(date: Date.new(2026, 5, 11))
    assert_equal 120, closing.cost_basis
    assert closing.cost_basis_locked?
    assert closing.cost_basis_carried?
  end

  test "does not raise for an account without an IBKR id" do
    sync_positions([ stock_position ], on: Date.new(2026, 5, 8))
    @ibkr_account.update_columns(ibkr_account_id: nil)

    assert_nothing_raised { sync_positions([ stock_position.merge("report_date" => "2026-05-11") ], on: Date.new(2026, 5, 11)) }
  end

  test "creates a new listed security under a savepoint, so a lost race keeps the import" do
    existing = Security.create!(ticker: "NEWCO", name: "NEWCO")
    # The lookup misses, as it does for the loser of a race, and the insert hits the index
    Security.stubs(:find_by).returns(nil).then.returns(existing)
    Security.any_instance.stubs(:valid?).returns(true)

    resolved = nil
    Account.transaction do
      resolved = IbkrAccount::HoldingsProcessor.new(@ibkr_account).send(:resolve_security, { "symbol" => "NEWCO", "asset_category" => "STK" })
      Security.count
    end

    assert_equal existing, resolved
  end

  private

    def sync_positions(positions, on:)
      @ibkr_account.update!(raw_holdings_payload: positions, report_date: on)
      IbkrAccount::HoldingsProcessor.new(@ibkr_account).process
    end

    def process_and_find(ticker)
      IbkrAccount::HoldingsProcessor.new(@ibkr_account).process
      holdings_by_ticker.fetch(ticker)
    end

    def holdings_by_ticker
      @account.holdings.includes(:security).index_by { |holding| holding.security.ticker }
    end

    def dashboard_tickers
      Holding::CurrentForInvestmentAccounts.new([ @account.id ]).relation.includes(:security).map { |holding| holding.security.ticker }.sort
    end

    def unidentified_position
      stock_position.merge("conid" => "", "report_date" => "2026-05-11")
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
